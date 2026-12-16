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

describe("period closures", () => {
  let database: TestDatabase;
  let db: pg.Client;

  before(async () => {
    database = await createLedgerDatabase();
    db = await database.connect();
    await seedChart(db);
    await post(db, "2026-01-05", "Owner funding", [
      ["1000", 500_000],
      ["3000", -500_000],
    ]);
    await post(db, "2026-01-28", "Hosting bill", [
      ["5000", 3_990],
      ["1000", -3_990],
    ]);
    await post(db, "2026-02-02", "Invoice paid", [
      ["1000", 120_000],
      ["4000", -120_000],
    ]);
  });
  after(() => database.drop());

  it("closes a period and snapshots the balances at its end", async () => {
    await db.query("SELECT ledger.close_period('2026-01-31')");
    const snapshot = await db.query<{ code: string; net_debit: string }>(
      `SELECT a.code, pb.net_debit FROM ledger.period_balances pb
       JOIN ledger.accounts a ON a.id = pb.account_id ORDER BY a.code`,
    );
    assert.deepEqual(
      snapshot.rows.map((row) => [row.code, Number(row.net_debit)]),
      [
        ["1000", 496_010],
        ["3000", -500_000],
        ["5000", 3_990],
      ],
    );
  });

  it("refuses to post or reverse inside a closed period", async () => {
    const state = await sqlState(
      post(db, "2026-01-31", "Late entry", [
        ["5000", 100],
        ["1000", -100],
      ]),
    );
    assert.equal(state, "LG002");
    const first = await db.query<{ id: string }>(
      "SELECT id FROM ledger.transactions WHERE description = 'Hosting bill'",
    );
    const id = (first.rows[0] as { id: string }).id;
    assert.equal(
      await sqlState(db.query("SELECT ledger.reverse($1, '2026-01-30')", [id])),
      "LG002",
    );
  });

  it("still accepts postings after the lock date, and reversals of closed entries", async () => {
    const first = await db.query<{ id: string }>(
      "SELECT id FROM ledger.transactions WHERE description = 'Hosting bill'",
    );
    await db.query("SELECT ledger.reverse($1, '2026-02-05')", [
      (first.rows[0] as { id: string }).id,
    ]);
    assert.equal(await balance(db, "5000", "2026-01-31"), 3_990);
    assert.equal(await balance(db, "5000", "2026-02-05"), 0);
  });

  it("gives the same balance with the snapshot and from the entries alone", async () => {
    const result = await db.query<{ code: string; fast: string; slow: string }>(
      `SELECT a.code, ledger.net_debit(a.id, d::date) AS fast, ledger.net_debit_from_entries(a.id, d::date) AS slow
       FROM ledger.accounts a
       CROSS JOIN generate_series('2026-01-01'::date, '2026-02-10'::date, '1 day') d`,
    );
    assert.equal(result.rowCount, 6 * 41);
    for (const row of result.rows) {
      assert.equal(row.fast, row.slow, row.code);
    }
    assert.equal(await balance(db, "1000"), 620_000);
  });

  it("closes periods in order only, each starting after the previous one", async () => {
    assert.equal(await sqlState(db.query("SELECT ledger.close_period('2026-01-31')")), "LG007");
    assert.equal(await sqlState(db.query("SELECT ledger.close_period('2026-01-15')")), "LG007");
    await db.query("SELECT ledger.close_period('2026-02-28')");
    const periods = await db.query<{ starts_on: string | null; ends_on: string }>(
      "SELECT starts_on::text, ends_on::text FROM ledger.periods ORDER BY ends_on",
    );
    assert.deepEqual(periods.rows, [
      { starts_on: null, ends_on: "2026-01-31" },
      { starts_on: "2026-02-01", ends_on: "2026-02-28" },
    ]);
  });

  it("verifies the closures and refuses to rewrite them", async () => {
    const clean = await db.query("SELECT * FROM ledger.verify_closures()");
    assert.equal(clean.rowCount, 0);
    assert.equal(
      await sqlState(db.query("UPDATE ledger.period_balances SET net_debit = 0")),
      "LG003",
    );
    assert.equal(await sqlState(db.query("DELETE FROM ledger.periods")), "LG003");
  });

  it("detects a snapshot altered behind the triggers", async () => {
    await db.query("ALTER TABLE ledger.period_balances DISABLE TRIGGER USER");
    await db.query(
      `UPDATE ledger.period_balances pb SET net_debit = net_debit + 1
       FROM ledger.accounts a, ledger.periods p
       WHERE a.id = pb.account_id AND p.id = pb.period_id AND a.code = '1000' AND p.ends_on = '2026-01-31'`,
    );
    await db.query("ALTER TABLE ledger.period_balances ENABLE TRIGGER USER");
    const broken = await db.query<{ account: string; recorded: string; recomputed: string }>(
      "SELECT account, recorded, recomputed FROM ledger.verify_closures()",
    );
    assert.deepEqual(broken.rows, [{ account: "1000", recorded: "496011", recomputed: "496010" }]);
  });

  it("waits for a posting in flight before closing", async () => {
    const writer = await database.connect();
    await writer.query("BEGIN");
    await post(writer, "2026-03-15", "In flight", [
      ["1000", 250],
      ["4000", -250],
    ]);
    let closed = false;
    const closing = db.query("SELECT ledger.close_period('2026-03-31')").then(() => {
      closed = true;
    });
    await new Promise((resolve) => setTimeout(resolve, 300));
    assert.equal(closed, false);
    await writer.query("COMMIT");
    await closing;
    const snapshot = await db.query<{ net_debit: string }>(
      `SELECT pb.net_debit FROM ledger.period_balances pb
       JOIN ledger.periods p ON p.id = pb.period_id JOIN ledger.accounts a ON a.id = pb.account_id
       WHERE p.ends_on = '2026-03-31' AND a.code = '4000'`,
    );
    assert.equal(Number((snapshot.rows[0] as { net_debit: string }).net_debit), -120_250);
  });

  it("refuses to post under REPEATABLE READ, where the lock date could be stale", async () => {
    await db.query("BEGIN ISOLATION LEVEL REPEATABLE READ");
    const state = await sqlState(
      post(db, "2026-04-02", "Stale snapshot", [
        ["1000", 1],
        ["4000", -1],
      ]),
    );
    await db.query("ROLLBACK");
    assert.equal(state, "LG008");
  });
});
