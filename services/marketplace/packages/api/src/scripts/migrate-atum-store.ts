import fs from "node:fs/promises";
import path from "node:path";
import { Pool } from "pg";
import type { ExecArgs } from "@medusajs/framework/types";

export const STORE_MIGRATIONS = [
  "20261003000000_atum_store.sql",
  "20261003010000_store_pets.sql",
  "20261007000000_store_capabilities.sql",
  "20261007010000_store_grants.sql",
  "20261007020000_store_hub_install.sql",
  "20261124000000_store_audiences.sql",
] as const;

/** Additive, Marketplace-local migration runner. The database owner retains access; PUBLIC has none. */
export default async function migrateAtumStore({ container }: ExecArgs) {
  const dsn = process.env.DATABASE_URL;
  if (!dsn) throw new Error("DATABASE_URL is required");
  const pool = new Pool({ connectionString: dsn });
  const client = await pool.connect();
  try {
    await client.query("BEGIN");
    for (const migration of STORE_MIGRATIONS)
      await client.query(
        await fs.readFile(
          path.join(process.cwd(), "src/modules/atum-store/migrations", migration),
          "utf8",
        ),
      );
    await client.query("COMMIT");
    container.resolve("logger").info("atum-store schema is ready");
  } catch (error) {
    await client.query("ROLLBACK").catch(() => undefined);
    throw error;
  } finally {
    client.release();
    await pool.end();
  }
}
