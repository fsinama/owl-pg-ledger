<p align="center"><img src="docs/banner.svg" alt="owl-pg-ledger" width="100%"></p>

# owl-pg-ledger

[![CI](https://github.com/fsinama/owl-pg-ledger/actions/workflows/ci.yml/badge.svg)](https://github.com/fsinama/owl-pg-ledger/actions/workflows/ci.yml)

PostgreSQL double-entry accounting starter kit: one SQL file that gives you balanced transactions, deterministic balances, period closures and a hash-chained audit trail, all enforced by the database.

## Problem

Money tables written in application code drift: a retried webhook posts twice, a float rounds a cent away, someone edits last month's row and the balance sheet no longer matches the bank. owl-pg-ledger moves the rules into PostgreSQL, where no code path can skip them. A transaction that does not balance cannot commit, posted rows cannot be edited, a closed month cannot change, and every change is chained by hash to the one before.

## Quick start

Requires PostgreSQL 14 or later. No extension is needed.

```bash
git clone https://github.com/fsinama/owl-pg-ledger.git
cd owl-pg-ledger
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f sql/ledger.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f examples/quickstart.sql
```

Everything lives in the `ledger` schema. `sql/uninstall.sql` drops it with all of its data.

## Example

Amounts are integers in minor units (cents). A positive amount is a debit, a negative amount is a credit.

```sql
INSERT INTO ledger.accounts (code, name, type, currency) VALUES
  ('1000', 'Bank', 'asset', 'EUR'),
  ('1200', 'Receivables', 'asset', 'EUR'),
  ('3000', 'Equity', 'equity', 'EUR'),
  ('4000', 'Sales', 'revenue', 'EUR'),
  ('5000', 'Hosting', 'expense', 'EUR');

SELECT ledger.post('2026-01-05', 'Owner funding',
  '[{"account": "1000", "amount": 500000}, {"account": "3000", "amount": -500000}]');
SELECT ledger.post('2026-01-10', 'Invoice 1',
  '[{"account": "1200", "amount": 120000}, {"account": "4000", "amount": -120000}]');
SELECT ledger.post('2026-01-20', 'Payment of invoice 1',
  '[{"account": "1000", "amount": 120000}, {"account": "1200", "amount": -120000}]',
  'bank:2026-01-20:0001');
SELECT ledger.post('2026-01-28', 'Hosting bill',
  '[{"account": "5000", "amount": 3990}, {"account": "1000", "amount": -3990}]');

SELECT ledger.close_period('2026-01-31');
SELECT code, name, debit, credit FROM ledger.trial_balance('2026-01-31');
```

```text
 code |    name     | debit  | credit
------+-------------+--------+--------
 1000 | Bank        | 616010 |      0
 1200 | Receivables |      0 |      0
 3000 | Equity      |      0 | 500000
 4000 | Sales       |      0 | 120000
 5000 | Hosting     |   3990 |      0
```

What the database now refuses:

```text
SELECT ledger.post('2026-02-01', 'Off by one cent',
  '[{"account": "1000", "amount": 1000}, {"account": "4000", "amount": -999}]');
ERROR:  transaction 3f0c... is unbalanced: debits minus credits = 1

UPDATE ledger.entries SET amount = 1;
ERROR:  ledger.entries is append-only: UPDATE is not allowed
HINT:  Post a reversal with ledger.reverse() instead.

SELECT ledger.post('2026-01-31', 'Late entry',
  '[{"account": "5000", "amount": 100}, {"account": "1000", "amount": -100}]');
ERROR:  cannot post on 2026-01-31: the ledger is closed up to 2026-01-31
```

## Architecture and configuration

### Tables

| Table | Content |
| --- | --- |
| `ledger.accounts` | Chart of accounts: code, name, type (`asset`, `liability`, `equity`, `revenue`, `expense`), currency. Only the name can change. |
| `ledger.transactions` | One row per posting: date, description, optional unique `reference`, optional `reverses`. |
| `ledger.entries` | The lines of a transaction: account and signed integer amount. |
| `ledger.periods` | One row per closure. Closures are contiguous, so the latest `ends_on` is the lock date. |
| `ledger.period_balances` | Balance of every active account at the end of each closed period. |
| `ledger.audit_log` | Hash-chained journal of every account, transaction and closure. |

### Functions

| Function | Purpose |
| --- | --- |
| `ledger.post(date, description, lines, reference)` | Posts a transaction and returns its id. With a `reference`, the same payload posted again returns the first id, and a different payload fails. |
| `ledger.reverse(transaction, date, description)` | Posts the mirror image of a transaction. A transaction can be reversed once. |
| `ledger.balance(code, as_of)` | Balance on the normal side of the account: positive for a debit balance on an asset or expense, positive for a credit balance on the other types. |
| `ledger.trial_balance(as_of)` | Debit and credit column for every account. |
| `ledger.statement(code, from, to)` | Lines of one account with a running balance. |
| `ledger.close_period(ends_on)` | Closes the ledger up to that date and snapshots the balances. |
| `ledger.verify_closures()` | Recomputes every snapshot from the entries; returns one row per difference. |
| `ledger.verify_audit_chain()` | Returns the first altered or missing row of the audit log, or `NULL`. |

### Guarantees

- **Balanced or not committed.** A deferred constraint trigger checks at `COMMIT` that a transaction has at least two entries, sums to zero and uses one currency. It applies to raw `INSERT`s as well as to `ledger.post()`.
- **Append-only.** `UPDATE`, `DELETE` and `TRUNCATE` are rejected on transactions, entries, closures and the audit log. Entries can only be inserted in the database transaction that created their ledger transaction, so a committed transaction never gains a line.
- **Deterministic balances.** A balance is the latest closure snapshot plus the entries posted after it. `ledger.net_debit_from_entries()` computes the same figure from the entries alone, and the test suite compares the two for every account and every day.
- **Closures hold under concurrency.** A closure waits for the postings in flight and blocks new ones until it commits (advisory locks), so a snapshot can never miss an entry. Posting and closing require `READ COMMITTED`, the PostgreSQL default; other isolation levels are refused because they could read a stale lock date.
- **Audit trail.** Each log row stores the SHA-256 of its content and of the previous row's hash. Rows are written by the triggers, never by callers.

### Error codes

| SQLSTATE | Meaning |
| --- | --- |
| `LG001` | Invalid transaction: unbalanced, fewer than two entries, bad lines |
| `LG002` | Date inside a closed period |
| `LG003` | Attempt to change append-only data |
| `LG004` | Unknown account or transaction |
| `LG005` | Mixed currencies in one transaction |
| `LG006` | Reference reused with another payload, or transaction already reversed |
| `LG007` | Closure out of order |
| `LG008` | Unsupported isolation level |

### Permissions

Install the schema as an owner role, then give the application role only what it needs. The trigger functions run with the owner's rights, so the application cannot write to the audit log or to the closures.

```sql
GRANT USAGE ON SCHEMA ledger TO app;
GRANT SELECT ON ALL TABLES IN SCHEMA ledger TO app;
GRANT INSERT ON ledger.transactions, ledger.entries TO app;
-- Only for the role allowed to close the books:
GRANT EXECUTE ON FUNCTION ledger.close_period(date) TO accountant;
```

### Limits

- A superuser, or the owner of the schema, can disable the triggers. The kit does not prevent that; it makes it detectable: `ledger.verify_audit_chain()` and `ledger.verify_closures()` report the first altered row. Run both on a schedule and keep a copy of the latest audit hash outside the database.
- A closure cannot be reopened. Correct a closed period with a reversal dated in the open one.
- One currency per transaction. Currency conversion needs one transaction per currency and clearing accounts.
- Restoring a data-only dump replays the rows through the triggers, which reject them. Restore full dumps, or use `pg_restore --disable-triggers`.
- Every commit takes a short exclusive lock to extend the audit chain. This serialises commits, which suits a ledger of record and not a high-frequency event stream.

### Development

Tests run against a real PostgreSQL server. Each test file creates a throwaway database, installs `sql/ledger.sql` and drops the database at the end.

```bash
docker run -d --name owl-pg -e POSTGRES_PASSWORD=postgres -p 5432:5432 postgres:16
npm ci
npm run lint
npm test    # DATABASE_URL defaults to postgres://postgres:postgres@127.0.0.1:5432/postgres
```

CI runs the suite on PostgreSQL 14, 16 and 18, then installs the schema and runs `examples/quickstart.sql`.

## License

MIT. See [LICENSE](LICENSE).
