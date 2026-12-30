import fs from "node:fs/promises";
import { createHash } from "node:crypto";
import { Pool } from "pg";
import type { ExecArgs } from "@medusajs/framework/types";

/** Operator-only immutable protected revision publication. Bodies never travel through public routes. */
export default async function publishAtumStoreRevision(_args: ExecArgs) {
  const key = process.env.ATUM_STORE_OPERATOR_KEY,
    dsn = process.env.DATABASE_URL,
    itemId = process.env.ATUM_STORE_ITEM_ID,
    bodyFile = process.env.ATUM_STORE_PROTECTED_BODY_FILE;
  if (!key || Buffer.byteLength(key) < 32 || !dsn || !itemId || !bodyFile)
    throw new Error(
      "operator key, DATABASE_URL, item id, and protected body file are required",
    );
  const body = await fs.readFile(bodyFile, "utf8");
  if (!body || Buffer.byteLength(body) > 524288)
    throw new Error("protected body must be 1..524288 UTF-8 bytes");
  const revision = createHash("sha256").update(body).digest("hex");
  const pool = new Pool({ connectionString: dsn });
  try {
    if (!/^(skill|agent)\/[a-z0-9][a-z0-9-]{0,80}$/.test(itemId))
      throw new Error("protected content requires a skill/agent item");
    await pool.query(
      "insert into atum_store.protected_revision (revision,item_id,body) values ($1,$2,$3) on conflict (revision) do nothing",
      [revision, itemId, body],
    );
    const saved = await pool.query(
      "select item_id,body from atum_store.protected_revision where revision=$1",
      [revision],
    );
    if (saved.rows[0]?.item_id !== itemId || saved.rows[0]?.body !== body)
      throw new Error("immutable revision collision");
    console.log(JSON.stringify({ itemId, revision }));
  } finally {
    await pool.end();
  }
}
