-- owl-pg-ledger: double-entry ledger for PostgreSQL 14 and later.
-- Install with: psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f sql/ledger.sql
--
-- Conventions
--   * Amounts are integers in minor units (cents). No floats, no numeric scale.
--   * An entry amount is positive for a debit and negative for a credit.
--   * A transaction is valid when it has at least two entries, they sum to zero
--     and all of its accounts share one currency.
--   * Posted data is append-only. A mistake is corrected by a reversal.

BEGIN;

CREATE SCHEMA ledger;

CREATE TYPE ledger.account_type AS ENUM ('asset', 'liability', 'equity', 'revenue', 'expense');

CREATE TABLE ledger.accounts (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code       text NOT NULL UNIQUE CHECK (code ~ '^[A-Za-z0-9][A-Za-z0-9._:-]*$'),
  name       text NOT NULL CHECK (name <> ''),
  type       ledger.account_type NOT NULL,
  currency   char(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE ledger.transactions (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  posted_on   date NOT NULL,
  description text NOT NULL CHECK (description <> ''),
  reference   text UNIQUE CHECK (reference <> ''),
  reverses    uuid UNIQUE REFERENCES ledger.transactions (id),
  created_at  timestamptz NOT NULL DEFAULT now(),
  created_by  text NOT NULL DEFAULT session_user,
  created_xid xid8 NOT NULL DEFAULT pg_current_xact_id()
);

CREATE INDEX transactions_posted_on_idx ON ledger.transactions (posted_on);

CREATE TABLE ledger.entries (
  transaction_id uuid NOT NULL REFERENCES ledger.transactions (id),
  line_no        integer NOT NULL CHECK (line_no > 0),
  account_id     uuid NOT NULL REFERENCES ledger.accounts (id),
  amount         bigint NOT NULL CHECK (amount <> 0),
  PRIMARY KEY (transaction_id, line_no)
);

CREATE INDEX entries_account_id_idx ON ledger.entries (account_id);

-- One row per closure. Closures are contiguous: each one starts the day after
-- the previous one ends, so the latest ends_on is the lock date of the ledger.
CREATE TABLE ledger.periods (
  id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  starts_on date,
  ends_on   date NOT NULL UNIQUE,
  closed_at timestamptz NOT NULL DEFAULT now(),
  closed_by text NOT NULL DEFAULT session_user,
  CHECK (starts_on IS NULL OR starts_on <= ends_on)
);

-- Cumulative balance of every active account at the end of a closed period,
-- debit-positive. Balances after a closure are computed from this snapshot.
CREATE TABLE ledger.period_balances (
  period_id  bigint NOT NULL REFERENCES ledger.periods (id),
  account_id uuid NOT NULL REFERENCES ledger.accounts (id),
  net_debit  bigint NOT NULL,
  PRIMARY KEY (period_id, account_id)
);

-- Hash-chained journal of every change. Each row commits to the previous one.
CREATE TABLE ledger.audit_log (
  seq       bigint PRIMARY KEY,
  at        timestamptz NOT NULL,
  actor     text NOT NULL,
  action    text NOT NULL,
  detail    jsonb NOT NULL,
  prev_hash text NOT NULL,
  hash      text NOT NULL UNIQUE
);

----------------------------------------------------------------------------
-- Audit trail
----------------------------------------------------------------------------

CREATE FUNCTION ledger.audit_hash(
  p_seq bigint, p_at timestamptz, p_actor text, p_action text, p_detail jsonb, p_prev_hash text
) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog
AS $$
  SELECT encode(sha256(convert_to(
    p_prev_hash || '|' || p_seq || '|'
      || to_char(p_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') || '|'
      || p_actor || '|' || p_action || '|' || p_detail::text,
    'UTF8')), 'hex');
$$;

-- Lock order used everywhere: (7033, 1) guards the lock date, then (7033, 2)
-- serialises the audit chain. Taking them in this order avoids deadlocks.
CREATE FUNCTION ledger.audit(p_action text, p_detail jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, ledger
AS $$
DECLARE
  v_seq  bigint;
  v_prev text;
  v_at   timestamptz := clock_timestamp();
BEGIN
  PERFORM pg_advisory_xact_lock_shared(7033, 1);
  PERFORM pg_advisory_xact_lock(7033, 2);
  SELECT seq, hash INTO v_seq, v_prev FROM audit_log ORDER BY seq DESC LIMIT 1;
  v_seq := coalesce(v_seq, 0) + 1;
  v_prev := coalesce(v_prev, repeat('0', 64));
  INSERT INTO audit_log (seq, at, actor, action, detail, prev_hash, hash)
  VALUES (v_seq, v_at, session_user, p_action, p_detail, v_prev,
          audit_hash(v_seq, v_at, session_user::text, p_action, p_detail, v_prev));
END;
$$;

REVOKE ALL ON FUNCTION ledger.audit(text, jsonb) FROM PUBLIC;

-- Returns the first sequence number whose hash or link is wrong, or NULL when
-- the whole chain is intact.
CREATE FUNCTION ledger.verify_audit_chain() RETURNS bigint
LANGUAGE sql STABLE
SET search_path = pg_catalog, ledger
AS $$
  SELECT min(seq)
  FROM (
    SELECT seq, hash, prev_hash, at, actor, action, detail,
           lag(hash) OVER (ORDER BY seq) AS expected_prev,
           lag(seq) OVER (ORDER BY seq) AS previous_seq
    FROM audit_log
  ) chain
  WHERE seq <> coalesce(previous_seq, 0) + 1
     OR prev_hash <> coalesce(expected_prev, repeat('0', 64))
     OR hash <> audit_hash(seq, at, actor, action, detail, prev_hash);
$$;

----------------------------------------------------------------------------
-- Append-only guards
----------------------------------------------------------------------------

CREATE FUNCTION ledger.tg_append_only() RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'ledger.% is append-only: % is not allowed', TG_TABLE_NAME, TG_OP
    USING ERRCODE = 'LG003', HINT = 'Post a reversal with ledger.reverse() instead.';
END;
$$;

CREATE TRIGGER transactions_append_only BEFORE UPDATE OR DELETE ON ledger.transactions
  FOR EACH ROW EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER transactions_no_truncate BEFORE TRUNCATE ON ledger.transactions
  FOR EACH STATEMENT EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER entries_append_only BEFORE UPDATE OR DELETE ON ledger.entries
  FOR EACH ROW EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER entries_no_truncate BEFORE TRUNCATE ON ledger.entries
  FOR EACH STATEMENT EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER periods_append_only BEFORE UPDATE OR DELETE ON ledger.periods
  FOR EACH ROW EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER periods_no_truncate BEFORE TRUNCATE ON ledger.periods
  FOR EACH STATEMENT EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER period_balances_append_only BEFORE UPDATE OR DELETE ON ledger.period_balances
  FOR EACH ROW EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER period_balances_no_truncate BEFORE TRUNCATE ON ledger.period_balances
  FOR EACH STATEMENT EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER audit_log_append_only BEFORE UPDATE OR DELETE ON ledger.audit_log
  FOR EACH ROW EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER audit_log_no_truncate BEFORE TRUNCATE ON ledger.audit_log
  FOR EACH STATEMENT EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER accounts_no_delete BEFORE DELETE ON ledger.accounts
  FOR EACH ROW EXECUTE FUNCTION ledger.tg_append_only();
CREATE TRIGGER accounts_no_truncate BEFORE TRUNCATE ON ledger.accounts
  FOR EACH STATEMENT EXECUTE FUNCTION ledger.tg_append_only();

----------------------------------------------------------------------------
-- Accounts
----------------------------------------------------------------------------

CREATE FUNCTION ledger.tg_account_audit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, ledger
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF (NEW.id, NEW.code, NEW.type, NEW.currency, NEW.created_at)
       IS DISTINCT FROM (OLD.id, OLD.code, OLD.type, OLD.currency, OLD.created_at) THEN
      RAISE EXCEPTION 'only the name of account % can change', OLD.code USING ERRCODE = 'LG003';
    END IF;
    IF NEW.name <> OLD.name THEN
      PERFORM audit('account.renamed',
        jsonb_build_object('account', NEW.code, 'from', OLD.name, 'to', NEW.name));
    END IF;
  ELSE
    PERFORM audit('account.created', jsonb_build_object(
      'account', NEW.code, 'name', NEW.name, 'type', NEW.type, 'currency', NEW.currency));
  END IF;
  RETURN NULL;
END;
$$;

CREATE TRIGGER accounts_audit AFTER INSERT OR UPDATE ON ledger.accounts
  FOR EACH ROW EXECUTE FUNCTION ledger.tg_account_audit();

----------------------------------------------------------------------------
-- Transactions and entries
----------------------------------------------------------------------------

CREATE FUNCTION ledger.tg_transaction_before_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, ledger
AS $$
DECLARE
  v_lock date;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'post to the ledger at READ COMMITTED isolation, not %',
      current_setting('transaction_isolation') USING ERRCODE = 'LG008';
  END IF;
  -- Shared with other postings, exclusive against a closure in progress.
  PERFORM pg_advisory_xact_lock_shared(7033, 1);
  SELECT max(ends_on) INTO v_lock FROM periods;
  IF NEW.posted_on <= v_lock THEN
    RAISE EXCEPTION 'cannot post on %: the ledger is closed up to %', NEW.posted_on, v_lock
      USING ERRCODE = 'LG002';
  END IF;
  NEW.created_at := clock_timestamp();
  NEW.created_by := session_user;
  NEW.created_xid := pg_current_xact_id();
  RETURN NEW;
END;
$$;

CREATE TRIGGER transactions_before_insert BEFORE INSERT ON ledger.transactions
  FOR EACH ROW EXECUTE FUNCTION ledger.tg_transaction_before_insert();

-- Entries can only be written in the database transaction that created their
-- ledger transaction, so a committed transaction can never gain a line.
CREATE FUNCTION ledger.tg_entry_before_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, ledger
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM transactions t
    WHERE t.id = NEW.transaction_id AND t.created_xid = pg_current_xact_id()
  ) THEN
    RAISE EXCEPTION 'entries must be inserted together with their transaction'
      USING ERRCODE = 'LG003';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER entries_before_insert BEFORE INSERT ON ledger.entries
  FOR EACH ROW EXECUTE FUNCTION ledger.tg_entry_before_insert();

-- Runs at COMMIT, once all the entries are there.
CREATE FUNCTION ledger.tg_transaction_check() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, ledger
AS $$
DECLARE
  v_count      integer;
  v_sum        numeric;
  v_currencies integer;
  v_currency   text;
  v_lines      jsonb;
BEGIN
  SELECT count(*), coalesce(sum(e.amount), 0), count(DISTINCT a.currency), min(a.currency),
         jsonb_agg(jsonb_build_object('line', e.line_no, 'account', a.code, 'amount', e.amount)
                   ORDER BY e.line_no)
    INTO v_count, v_sum, v_currencies, v_currency, v_lines
  FROM entries e
  JOIN accounts a ON a.id = e.account_id
  WHERE e.transaction_id = NEW.id;

  IF v_count < 2 THEN
    RAISE EXCEPTION 'transaction % has % entries, at least 2 are required', NEW.id, v_count
      USING ERRCODE = 'LG001';
  END IF;
  IF v_sum <> 0 THEN
    RAISE EXCEPTION 'transaction % is unbalanced: debits minus credits = %', NEW.id, v_sum
      USING ERRCODE = 'LG001';
  END IF;
  IF v_currencies > 1 THEN
    RAISE EXCEPTION 'transaction % mixes % currencies', NEW.id, v_currencies
      USING ERRCODE = 'LG005';
  END IF;

  PERFORM audit(CASE WHEN NEW.reverses IS NULL THEN 'transaction.posted' ELSE 'transaction.reversed' END,
    jsonb_strip_nulls(jsonb_build_object(
      'transaction', NEW.id, 'posted_on', NEW.posted_on, 'description', NEW.description,
      'reference', NEW.reference, 'reverses', NEW.reverses, 'currency', v_currency,
      'entries', v_lines)));
  RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER transactions_check AFTER INSERT ON ledger.transactions
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION ledger.tg_transaction_check();

-- Posts a transaction. p_lines is a JSON array of {"account": code, "amount": n}
-- with n > 0 for a debit and n < 0 for a credit. A reference makes the call
-- idempotent: posting the same payload again returns the first transaction,
-- posting a different payload under the same reference fails.
CREATE FUNCTION ledger.post(
  p_posted_on date, p_description text, p_lines jsonb, p_reference text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql
SET search_path = pg_catalog, ledger
AS $$
DECLARE
  v_id       uuid;
  v_existing transactions%ROWTYPE;
  v_same     boolean;
  v_unknown  text;
BEGIN
  IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' THEN
    RAISE EXCEPTION 'lines must be a JSON array' USING ERRCODE = 'LG001';
  END IF;

  SELECT l.value ->> 'account' INTO v_unknown
  FROM jsonb_array_elements(p_lines) l
  WHERE NOT EXISTS (SELECT 1 FROM accounts a WHERE a.code = l.value ->> 'account')
  LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'unknown account %', coalesce(v_unknown, '(missing)') USING ERRCODE = 'LG004';
  END IF;

  IF p_reference IS NOT NULL THEN
    -- Serialises concurrent calls that carry the same reference.
    PERFORM pg_advisory_xact_lock_shared(7033, 1);
    PERFORM pg_advisory_xact_lock(hashtextextended('ledger.reference:' || p_reference, 0));
    SELECT * INTO v_existing FROM transactions WHERE reference = p_reference;
    IF FOUND THEN
      SELECT v_existing.posted_on = p_posted_on
         AND v_existing.description = p_description
         AND NOT EXISTS (
           (SELECT e.line_no::bigint, a.code, e.amount
              FROM entries e JOIN accounts a ON a.id = e.account_id
             WHERE e.transaction_id = v_existing.id
            EXCEPT
            SELECT l.ordinality, l.value ->> 'account', (l.value ->> 'amount')::bigint
              FROM jsonb_array_elements(p_lines) WITH ORDINALITY l)
           UNION ALL
           (SELECT l.ordinality, l.value ->> 'account', (l.value ->> 'amount')::bigint
              FROM jsonb_array_elements(p_lines) WITH ORDINALITY l
            EXCEPT
            SELECT e.line_no::bigint, a.code, e.amount
              FROM entries e JOIN accounts a ON a.id = e.account_id
             WHERE e.transaction_id = v_existing.id))
        INTO v_same;
      IF v_same THEN
        RETURN v_existing.id;
      END IF;
      RAISE EXCEPTION 'reference % was already used by a different transaction', p_reference
        USING ERRCODE = 'LG006';
    END IF;
  END IF;

  INSERT INTO transactions (posted_on, description, reference)
  VALUES (p_posted_on, p_description, p_reference)
  RETURNING id INTO v_id;

  INSERT INTO entries (transaction_id, line_no, account_id, amount)
  SELECT v_id, l.ordinality, a.id, (l.value ->> 'amount')::bigint
  FROM jsonb_array_elements(p_lines) WITH ORDINALITY l
  JOIN accounts a ON a.code = l.value ->> 'account';

  -- Report an invalid transaction to the caller now rather than at COMMIT.
  SET CONSTRAINTS ledger.transactions_check IMMEDIATE;
  SET CONSTRAINTS ledger.transactions_check DEFERRED;
  RETURN v_id;
END;
$$;

-- Posts the mirror image of a transaction. A transaction can be reversed once.
CREATE FUNCTION ledger.reverse(
  p_transaction uuid, p_posted_on date DEFAULT current_date, p_description text DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql
SET search_path = pg_catalog, ledger
AS $$
DECLARE
  v_original transactions%ROWTYPE;
  v_id       uuid;
BEGIN
  SELECT * INTO v_original FROM transactions WHERE id = p_transaction;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'unknown transaction %', p_transaction USING ERRCODE = 'LG004';
  END IF;
  IF p_posted_on < v_original.posted_on THEN
    RAISE EXCEPTION 'a reversal cannot be dated before the transaction it reverses (%)',
      v_original.posted_on USING ERRCODE = 'LG001';
  END IF;
  IF EXISTS (SELECT 1 FROM transactions WHERE reverses = p_transaction) THEN
    RAISE EXCEPTION 'transaction % is already reversed', p_transaction USING ERRCODE = 'LG006';
  END IF;

  INSERT INTO transactions (posted_on, description, reverses)
  VALUES (p_posted_on, coalesce(p_description, 'Reversal of: ' || v_original.description), p_transaction)
  RETURNING id INTO v_id;

  INSERT INTO entries (transaction_id, line_no, account_id, amount)
  SELECT v_id, e.line_no, e.account_id, -e.amount
  FROM entries e
  WHERE e.transaction_id = p_transaction;

  SET CONSTRAINTS ledger.transactions_check IMMEDIATE;
  SET CONSTRAINTS ledger.transactions_check DEFERRED;
  RETURN v_id;
END;
$$;

----------------------------------------------------------------------------
-- Balances
----------------------------------------------------------------------------

-- Debit-positive balance from the entries alone, ignoring closure snapshots.
CREATE FUNCTION ledger.net_debit_from_entries(p_account uuid, p_as_of date) RETURNS bigint
LANGUAGE sql STABLE
SET search_path = pg_catalog, ledger
AS $$
  SELECT coalesce(sum(e.amount), 0)::bigint
  FROM entries e
  JOIN transactions t ON t.id = e.transaction_id
  WHERE e.account_id = p_account AND t.posted_on <= p_as_of;
$$;

-- Debit-positive balance: latest closure snapshot at or before the date, plus
-- the entries posted after that closure.
CREATE FUNCTION ledger.net_debit(p_account uuid, p_as_of date) RETURNS bigint
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, ledger
AS $$
DECLARE
  v_period periods%ROWTYPE;
  v_base   bigint := 0;
  v_delta  bigint;
BEGIN
  SELECT * INTO v_period FROM periods WHERE ends_on <= p_as_of ORDER BY ends_on DESC LIMIT 1;
  IF NOT FOUND THEN
    RETURN net_debit_from_entries(p_account, p_as_of);
  END IF;
  SELECT pb.net_debit INTO v_base
  FROM period_balances pb
  WHERE pb.period_id = v_period.id AND pb.account_id = p_account;
  SELECT coalesce(sum(e.amount), 0)::bigint INTO v_delta
  FROM entries e
  JOIN transactions t ON t.id = e.transaction_id
  WHERE e.account_id = p_account AND t.posted_on > v_period.ends_on AND t.posted_on <= p_as_of;
  RETURN coalesce(v_base, 0) + v_delta;
END;
$$;

-- Balance on the normal side of the account: positive for a debit balance on
-- an asset or expense, positive for a credit balance on the other types.
CREATE FUNCTION ledger.balance(p_code text, p_as_of date DEFAULT current_date) RETURNS bigint
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, ledger
AS $$
DECLARE
  v_account accounts%ROWTYPE;
BEGIN
  SELECT * INTO v_account FROM accounts WHERE code = p_code;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'unknown account %', p_code USING ERRCODE = 'LG004';
  END IF;
  RETURN net_debit(v_account.id, p_as_of)
       * CASE WHEN v_account.type IN ('asset', 'expense') THEN 1 ELSE -1 END;
END;
$$;

CREATE FUNCTION ledger.trial_balance(p_as_of date DEFAULT current_date)
RETURNS TABLE (code text, name text, type ledger.account_type, currency text, debit bigint, credit bigint)
LANGUAGE sql STABLE
SET search_path = pg_catalog, ledger
AS $$
  SELECT a.code, a.name, a.type, a.currency::text,
         greatest(b.net, 0), greatest(-b.net, 0)
  FROM accounts a
  CROSS JOIN LATERAL (SELECT net_debit(a.id, p_as_of) AS net) b
  ORDER BY a.currency, a.code;
$$;

-- Lines of one account between two dates, with a running balance on the
-- normal side of the account.
CREATE FUNCTION ledger.statement(p_code text, p_from date, p_to date)
RETURNS TABLE (posted_on date, transaction_id uuid, description text, amount bigint, balance bigint)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, ledger
AS $$
DECLARE
  v_account accounts%ROWTYPE;
  v_sign    integer;
BEGIN
  SELECT * INTO v_account FROM accounts WHERE accounts.code = p_code;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'unknown account %', p_code USING ERRCODE = 'LG004';
  END IF;
  v_sign := CASE WHEN v_account.type IN ('asset', 'expense') THEN 1 ELSE -1 END;
  RETURN QUERY
  SELECT t.posted_on, t.id, t.description, e.amount * v_sign,
         (v_sign * net_debit(v_account.id, p_from - 1)
          + sum(e.amount * v_sign) OVER (ORDER BY t.posted_on, t.created_at, t.id, e.line_no))::bigint
  FROM entries e
  JOIN transactions t ON t.id = e.transaction_id
  WHERE e.account_id = v_account.id AND t.posted_on BETWEEN p_from AND p_to
  ORDER BY t.posted_on, t.created_at, t.id, e.line_no;
END;
$$;

----------------------------------------------------------------------------
-- Period closures
----------------------------------------------------------------------------

-- Closes the ledger up to and including p_ends_on and snapshots every balance.
-- After this, nothing can be posted on or before that date.
CREATE FUNCTION ledger.close_period(p_ends_on date) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, ledger
AS $$
DECLARE
  v_previous date;
  v_id       bigint;
  v_accounts integer;
BEGIN
  IF current_setting('transaction_isolation') <> 'read committed' THEN
    RAISE EXCEPTION 'close a period at READ COMMITTED isolation, not %',
      current_setting('transaction_isolation') USING ERRCODE = 'LG008';
  END IF;
  -- Waits for the postings in flight, and blocks new ones until COMMIT.
  PERFORM pg_advisory_xact_lock(7033, 1);
  SELECT max(ends_on) INTO v_previous FROM periods;
  IF p_ends_on <= v_previous THEN
    RAISE EXCEPTION 'the ledger is already closed up to %', v_previous USING ERRCODE = 'LG007';
  END IF;

  INSERT INTO periods (starts_on, ends_on, closed_at, closed_by)
  VALUES (v_previous + 1, p_ends_on, clock_timestamp(), session_user)
  RETURNING id INTO v_id;

  INSERT INTO period_balances (period_id, account_id, net_debit)
  SELECT v_id, e.account_id, sum(e.amount)::bigint
  FROM entries e
  JOIN transactions t ON t.id = e.transaction_id
  WHERE t.posted_on <= p_ends_on
  GROUP BY e.account_id;
  GET DIAGNOSTICS v_accounts = ROW_COUNT;

  PERFORM audit('period.closed', jsonb_build_object(
    'period', v_id, 'starts_on', v_previous + 1, 'ends_on', p_ends_on, 'accounts', v_accounts,
    'balances', coalesce((
      SELECT jsonb_object_agg(a.code, pb.net_debit)
      FROM period_balances pb JOIN accounts a ON a.id = pb.account_id
      WHERE pb.period_id = v_id), '{}'::jsonb)));
  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION ledger.close_period(date) FROM PUBLIC;

-- Recomputes every closure snapshot from the entries. Returns one row per
-- difference, so an empty result proves the snapshots are still exact.
CREATE FUNCTION ledger.verify_closures()
RETURNS TABLE (period_id bigint, ends_on date, account text, recorded bigint, recomputed bigint)
LANGUAGE sql STABLE
SET search_path = pg_catalog, ledger
AS $$
  SELECT p.id, p.ends_on, a.code, pb.net_debit, r.net
  FROM periods p
  CROSS JOIN accounts a
  LEFT JOIN period_balances pb ON pb.period_id = p.id AND pb.account_id = a.id
  CROSS JOIN LATERAL (SELECT net_debit_from_entries(a.id, p.ends_on) AS net) r
  WHERE coalesce(pb.net_debit, 0) <> r.net
  ORDER BY p.ends_on, a.code;
$$;

COMMIT;
