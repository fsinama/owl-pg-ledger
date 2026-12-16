import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import type pg from "pg";
import {
  createLedgerDatabase,
  dropRole,
  post,
  seedChart,
  sqlState,
  type TestDatabase,
} from "./helpers.ts";

describe("audit trail and permissions", () => {
  let database: TestDatabase;
  let db: pg.Client;
  let app: pg.Client;

  before(async () => {
    database = await createLedgerDatabase();
    db = await database.connect();
    await seedChart(db);
    // A role name unique to this database, with the grants documented in the README.
    const role = `${database.name}_app`;
    await db.query(`CREATE ROLE ${role} LOGIN PASSWORD '${role}'`);
    await db.query(`GRANT USAGE ON SCHEMA ledger TO ${role}`);
    await db.query(`GRANT SELECT ON ALL TABLES IN SCHEMA ledger TO ${role}`);
    await db.query(`GRANT INSERT ON ledger.transactions, ledger.entries TO ${role}`);
    app = await database.connect(role);
  });
  after(async () => {
    await database.drop();
    await dropRole(`${database.name}_app`);
  });

  it("records every change with its actor, in order", async () => {
    const id = await post(app, "2026-05-04", "Invoice 9", [
      ["1200", 9_900],
      ["4000", -9_900],
    ]);
    await db.query("UPDATE ledger.accounts SET name = 'Main bank' WHERE code = '1000'");
    await db.query("SELECT ledger.reverse($1, '2026-05-06')", [id]);
    await db.query("SELECT ledger.close_period('2026-05-31')");

    const log = await db.query<{ seq: string; actor: string; action: string }>(
      "SELECT seq, actor, action FROM ledger.audit_log ORDER BY seq",
    );
    assert.deepEqual(
      log.rows.map((row) => row.action),
      [
        ...Array.from({ length: 6 }, () => "account.created"),
        "transaction.posted",
        "account.renamed",
        "transaction.reversed",
        "period.closed",
      ],
    );
    assert.deepEqual(
      log.rows.map((row) => Number(row.seq)),
      [1, 2, 3, 4, 5, 6, 7, 8, 9, 10],
    );
    assert.equal((log.rows[6] as { actor: string }).actor, `${database.name}_app`);

    const detail = await db.query<{ detail: { entries: unknown; currency: string } }>(
      "SELECT detail FROM ledger.audit_log WHERE seq = 7",
    );
    assert.deepEqual((detail.rows[0] as { detail: { entries: unknown } }).detail.entries, [
      { line: 1, account: "1200", amount: 9900 },
      { line: 2, account: "4000", amount: -9900 },
    ]);
  });

  it("writes nothing to the log when a transaction is rejected", async () => {
    const before = await db.query("SELECT count(*) FROM ledger.audit_log");
    await sqlState(
      post(app, "2026-06-02", "Unbalanced", [
        ["1000", 5],
        ["4000", -4],
      ]),
    );
    const after = await db.query("SELECT count(*) FROM ledger.audit_log");
    assert.deepEqual(after.rows, before.rows);
  });

  it("verifies an intact hash chain", async () => {
    const result = await db.query<{ broken: string | null }>(
      "SELECT ledger.verify_audit_chain() AS broken",
    );
    assert.equal((result.rows[0] as { broken: string | null }).broken, null);
  });

  it("keeps the application role away from the log, the closures and the accounts", async () => {
    const denied = [
      "INSERT INTO ledger.audit_log VALUES (99, now(), 'me', 'forged', '{}', 'x', 'y')",
      "SELECT ledger.audit('forged', '{}')",
      "SELECT ledger.close_period('2026-06-30')",
      "INSERT INTO ledger.accounts (code, name, type, currency) VALUES ('6000', 'Other', 'expense', 'EUR')",
      "INSERT INTO ledger.periods (ends_on) VALUES ('2026-06-30')",
    ];
    for (const sql of denied) {
      assert.equal(await sqlState(app.query(sql)), "42501", sql);
    }
  });

  it("points at the first altered row of the chain", async () => {
    await db.query("ALTER TABLE ledger.audit_log DISABLE TRIGGER USER");
    await db.query(
      `UPDATE ledger.audit_log SET detail = jsonb_set(detail, '{entries,0,amount}', '1') WHERE seq = 7`,
    );
    await db.query("ALTER TABLE ledger.audit_log ENABLE TRIGGER USER");
    const altered = await db.query<{ broken: string }>(
      "SELECT ledger.verify_audit_chain() AS broken",
    );
    assert.equal(Number((altered.rows[0] as { broken: string }).broken), 7);

    await db.query("ALTER TABLE ledger.audit_log DISABLE TRIGGER USER");
    await db.query("DELETE FROM ledger.audit_log WHERE seq = 3");
    await db.query("ALTER TABLE ledger.audit_log ENABLE TRIGGER USER");
    const removed = await db.query<{ broken: string }>(
      "SELECT ledger.verify_audit_chain() AS broken",
    );
    assert.equal(Number((removed.rows[0] as { broken: string }).broken), 4);
  });
});
