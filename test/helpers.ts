import { randomBytes } from "node:crypto";
import { readFile } from "node:fs/promises";
import pg from "pg";

export const ADMIN_URL =
  process.env.DATABASE_URL ?? "postgres://postgres:postgres@127.0.0.1:5432/postgres";
const SCHEMA = new URL("../sql/ledger.sql", import.meta.url);

export interface TestDatabase {
  name: string;
  url: string;
  /** Opens one more connection to the same database, optionally as another role. */
  connect(user?: string): Promise<pg.Client>;
  drop(): Promise<void>;
}

/** Creates a throwaway database with the ledger installed. */
export async function createLedgerDatabase(): Promise<TestDatabase> {
  const name = `owl_ledger_${randomBytes(6).toString("hex")}`;
  const admin = new pg.Client({ connectionString: ADMIN_URL });
  await admin.connect();
  await admin.query(`CREATE DATABASE ${name}`);
  await admin.end();

  const target = new URL(ADMIN_URL);
  target.pathname = `/${name}`;
  const clients: pg.Client[] = [];
  const connect = async (user?: string): Promise<pg.Client> => {
    const url = new URL(target);
    if (user) {
      url.username = user;
      url.password = user;
    }
    const client = new pg.Client({ connectionString: url.href });
    await client.connect();
    clients.push(client);
    return client;
  };

  const setup = await connect();
  await setup.query(await readFile(SCHEMA, "utf8"));

  return {
    name,
    url: target.href,
    connect,
    async drop() {
      await Promise.all(clients.map((client) => client.end().catch(() => undefined)));
      const cleaner = new pg.Client({ connectionString: ADMIN_URL });
      await cleaner.connect();
      await cleaner.query(`DROP DATABASE IF EXISTS ${name} WITH (FORCE)`);
      await cleaner.end();
    },
  };
}

export const CHART = [
  ["1000", "Bank", "asset"],
  ["1200", "Receivables", "asset"],
  ["2000", "Payables", "liability"],
  ["3000", "Equity", "equity"],
  ["4000", "Sales", "revenue"],
  ["5000", "Hosting", "expense"],
] as const;

export async function seedChart(db: pg.Client, currency = "EUR"): Promise<void> {
  for (const [code, name, type] of CHART) {
    await db.query(
      "INSERT INTO ledger.accounts (code, name, type, currency) VALUES ($1, $2, $3, $4)",
      [code, name, type, currency],
    );
  }
}

export type Line = [account: string, amount: number];

export async function post(
  db: pg.Client,
  postedOn: string,
  description: string,
  lines: Line[],
  reference: string | null = null,
): Promise<string> {
  const payload = JSON.stringify(lines.map(([account, amount]) => ({ account, amount })));
  const result = await db.query<{ id: string }>("SELECT ledger.post($1, $2, $3::jsonb, $4) AS id", [
    postedOn,
    description,
    payload,
    reference,
  ]);
  return (result.rows[0] as { id: string }).id;
}

export async function balance(db: pg.Client, code: string, asOf = "2999-12-31"): Promise<number> {
  const result = await db.query<{ balance: string }>("SELECT ledger.balance($1, $2) AS balance", [
    code,
    asOf,
  ]);
  return Number((result.rows[0] as { balance: string }).balance);
}

/** Resolves with the SQLSTATE of the rejection, or fails when the query succeeds. */
export async function sqlState(run: Promise<unknown>): Promise<string> {
  try {
    await run;
  } catch (error) {
    return (error as { code?: string }).code ?? "(no code)";
  }
  throw new Error("expected the query to fail");
}

/** Roles are cluster-wide, so they outlive the throwaway database. */
export async function dropRole(role: string): Promise<void> {
  const admin = new pg.Client({ connectionString: ADMIN_URL });
  await admin.connect();
  await admin.query(`DROP ROLE IF EXISTS ${role}`);
  await admin.end();
}
