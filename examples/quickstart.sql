-- Run after sql/ledger.sql: psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f examples/quickstart.sql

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
  '[{"account": "1000", "amount": 120000}, {"account": "1200", "amount": -120000}]', 'bank:2026-01-20:0001');
SELECT ledger.post('2026-01-28', 'Hosting bill',
  '[{"account": "5000", "amount": 3990}, {"account": "1000", "amount": -3990}]');

SELECT ledger.close_period('2026-01-31');

SELECT code, name, debit, credit FROM ledger.trial_balance('2026-01-31');
SELECT posted_on, description, amount, balance FROM ledger.statement('1000', '2026-01-01', '2026-01-31');
SELECT seq, action, left(hash, 12) AS hash FROM ledger.audit_log ORDER BY seq;
SELECT ledger.verify_audit_chain() AS first_broken_row, (SELECT count(*) FROM ledger.verify_closures()) AS closure_differences;
