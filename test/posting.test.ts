import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import type pg from "pg";
import {
  balance,
  createLedgerDatabase,
  post,
  seedChart,
  sqlState,
  type TestDatabase,
} from "./helpers.ts";

describe("posting", () => {
  let database: TestDatabase;
  let db: pg.Client;

  before(async () => {
    database = await createLedgerDatabase();
    db = await database.connect();
    await seedChart(db);
  });
  after(() => database.drop());

  it("posts a balanced transaction and moves both balances", async () => {
    await post(db, "2026-01-05", "Owner funding", [
      ["1000", 500_000],
      ["3000", -500_000],
    ]);
    assert.equal(await balance(db, "1000"), 500_000);
    assert.equal(await balance(db, "3000"), 500_000);
  });

  it("reports balances on the normal side of each account type", async () => {
    await post(db, "2026-01-10", "Invoice 1", [
      ["1200", 120_000],
      ["4000", -120_000],
    ]);
    await post(db, "2026-01-12", "Hosting bill", [
      ["5000", 3_990],
      ["2000", -3_990],
    ]);
    assert.equal(await balance(db, "1200"), 120_000);
    assert.equal(await balance(db, "4000"), 120_000);
    assert.equal(await balance(db, "5000"), 3_990);
    assert.equal(await balance(db, "2000"), 3_990);
  });

  it("answers a balance as of a past date", async () => {
    assert.equal(await balance(db, "1200", "2026-01-09"), 0);
    assert.equal(await balance(db, "1200", "2026-01-10"), 120_000);
  });

  it("rejects an unbalanced transaction and leaves nothing behind", async () => {
    const before = await db.query("SELECT count(*) FROM ledger.transactions");
    const state = await sqlState(
      post(db, "2026-01-15", "Off by one cent", [
        ["1000", 1_000],
        ["4000", -999],
      ]),
    );
    assert.equal(state, "LG001");
    const after = await db.query("SELECT count(*) FROM ledger.transactions");
    assert.deepEqual(after.rows, before.rows);
  });

  it("rejects a transaction with a single entry or a zero amount", async () => {
    assert.equal(await sqlState(post(db, "2026-01-15", "One leg", [["1000", 1_000]])), "LG001");
    assert.equal(
      await sqlState(
        post(db, "2026-01-15", "Zero", [
          ["1000", 0],
          ["4000", 0],
        ]),
      ),
      "23514",
    );
  });

  it("rejects an unknown account", async () => {
    const state = await sqlState(
      post(db, "2026-01-15", "Typo", [
        ["1000", 100],
        ["9999", -100],
      ]),
    );
    assert.equal(state, "LG004");
  });

  it("rejects a transaction that mixes currencies", async () => {
    await db.query(
      "INSERT INTO ledger.accounts (code, name, type, currency) VALUES ('1010', 'Bank USD', 'asset', 'USD')",
    );
    const state = await sqlState(
      post(db, "2026-01-15", "Mixed", [
        ["1010", 100],
        ["4000", -100],
      ]),
    );
    assert.equal(state, "LG005");
  });

  it("checks raw inserts at COMMIT, not only ledger.post()", async () => {
    await db.query("BEGIN");
    const header = await db.query<{ id: string }>(
      "INSERT INTO ledger.transactions (posted_on, description) VALUES ('2026-01-16', 'Raw insert') RETURNING id",
    );
    const id = (header.rows[0] as { id: string }).id;
    await db.query(
      `INSERT INTO ledger.entries (transaction_id, line_no, account_id, amount)
       SELECT $1, 1, id, 700 FROM ledger.accounts WHERE code = '1000'`,
      [id],
    );
    assert.equal(await sqlState(db.query("COMMIT")), "LG001");
    const left = await db.query("SELECT 1 FROM ledger.transactions WHERE id = $1", [id]);
    assert.equal(left.rowCount, 0);
  });

  it("makes a reference idempotent and refuses a different payload", async () => {
    const lines: [string, number][] = [
      ["1000", 120_000],
      ["1200", -120_000],
    ];
    const first = await post(db, "2026-01-20", "Payment of invoice 1", lines, "stripe:evt_test_1");
    const second = await post(db, "2026-01-20", "Payment of invoice 1", lines, "stripe:evt_test_1");
    assert.equal(second, first);
    assert.equal(await balance(db, "1200"), 0);

    const state = await sqlState(
      post(
        db,
        "2026-01-20",
        "Payment of invoice 1",
        [
          ["1000", 130_000],
          ["1200", -130_000],
        ],
        "stripe:evt_test_1",
      ),
    );
    assert.equal(state, "LG006");
  });

  it("keeps the trial balance in equilibrium", async () => {
    const result = await db.query<{ debit: string; credit: string }>(
      "SELECT sum(debit) AS debit, sum(credit) AS credit FROM ledger.trial_balance('2026-12-31') WHERE currency = 'EUR'",
    );
    const row = result.rows[0] as { debit: string; credit: string };
    assert.equal(row.debit, row.credit);
    assert.equal(Number(row.debit), 623_990);
  });

  it("returns a statement with a running balance", async () => {
    const result = await db.query<{ description: string; amount: string; balance: string }>(
      "SELECT description, amount, balance FROM ledger.statement('1000', '2026-01-06', '2026-01-31')",
    );
    assert.deepEqual(
      result.rows.map((row) => [row.description, Number(row.amount), Number(row.balance)]),
      [["Payment of invoice 1", 120_000, 620_000]],
    );
  });
});
