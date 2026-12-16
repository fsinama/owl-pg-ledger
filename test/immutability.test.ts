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

describe("immutability and reversals", () => {
  let database: TestDatabase;
  let db: pg.Client;
  let invoice: string;

  before(async () => {
    database = await createLedgerDatabase();
    db = await database.connect();
    await seedChart(db);
    invoice = await post(db, "2026-02-01", "Invoice 2", [
      ["1200", 50_000],
      ["4000", -50_000],
    ]);
  });
  after(() => database.drop());

  it("refuses to update, delete or truncate posted rows", async () => {
    const attempts = [
      "UPDATE ledger.entries SET amount = amount * 2",
      "DELETE FROM ledger.entries",
      "UPDATE ledger.transactions SET description = 'edited'",
      "DELETE FROM ledger.transactions",
      "TRUNCATE ledger.entries, ledger.transactions",
      "DELETE FROM ledger.audit_log",
      "UPDATE ledger.audit_log SET actor = 'nobody'",
    ];
    for (const sql of attempts) {
      assert.equal(await sqlState(db.query(sql)), "LG003", sql);
    }
    assert.equal(await balance(db, "1200"), 50_000);
  });

  it("refuses to add a line to a committed transaction", async () => {
    const state = await sqlState(
      db.query(
        `INSERT INTO ledger.entries (transaction_id, line_no, account_id, amount)
         SELECT $1, 3, id, 1 FROM ledger.accounts WHERE code = '1000'`,
        [invoice],
      ),
    );
    assert.equal(state, "LG003");
  });

  it("lets an account be renamed but not retyped or deleted", async () => {
    await db.query("UPDATE ledger.accounts SET name = 'Trade receivables' WHERE code = '1200'");
    assert.equal(
      await sqlState(db.query("UPDATE ledger.accounts SET type = 'expense' WHERE code = '1200'")),
      "LG003",
    );
    assert.equal(
      await sqlState(db.query("UPDATE ledger.accounts SET currency = 'USD' WHERE code = '1200'")),
      "LG003",
    );
    assert.equal(
      await sqlState(db.query("DELETE FROM ledger.accounts WHERE code = '5000'")),
      "LG003",
    );
  });

  it("corrects a mistake with a reversal that nets to zero", async () => {
    const reversal = await db.query<{ id: string }>(
      "SELECT ledger.reverse($1, '2026-02-03') AS id",
      [invoice],
    );
    assert.equal(await balance(db, "1200"), 0);
    assert.equal(await balance(db, "4000"), 0);
    assert.equal(await balance(db, "1200", "2026-02-02"), 50_000);
    const row = await db.query<{ reverses: string; description: string }>(
      "SELECT reverses, description FROM ledger.transactions WHERE id = $1",
      [(reversal.rows[0] as { id: string }).id],
    );
    assert.deepEqual(row.rows, [{ reverses: invoice, description: "Reversal of: Invoice 2" }]);
  });

  it("reverses a transaction only once and never before its date", async () => {
    assert.equal(
      await sqlState(db.query("SELECT ledger.reverse($1, '2026-02-04')", [invoice])),
      "LG006",
    );
    const other = await post(db, "2026-02-10", "Invoice 3", [
      ["1200", 100],
      ["4000", -100],
    ]);
    assert.equal(
      await sqlState(db.query("SELECT ledger.reverse($1, '2026-02-09')", [other])),
      "LG001",
    );
  });
});
