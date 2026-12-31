import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type postgres from "postgres";
import { Refusal, assertProvider, providerDatabase } from "../dist/index.js";

describe("Supavisor IPv4 session-pooler compatibility", () => {
  it("accepts direct atum_id_login and Supavisor session-pooler port 5432 DSNs", async () => {
    const accepted = [
      "postgresql://atum_id_login:pw@localhost:5432/postgres",
      "postgres://atum_id_login:pw@localhost:55432/postgres",
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@aws-0-ap-southeast-1.pooler.supabase.com:5432/postgres",
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@aws-0-ap-southeast-1.pooler.supabase.com/postgres",
    ];
    for (const url of accepted) {
      const db = providerDatabase(url);
      try {
        assert.ok(db, `expected providerDatabase to accept ${url}`);
      } finally {
        await db.end({ timeout: 0 });
      }
    }
  });

  it("rejects transaction-pooler port 6543, spoofed hosts, non-pooler tenant usernames, and wrong roles", () => {
    const rejected = [
      // Transaction pooler port 6543 must be refused (pg_advisory_xact_lock + session semantics require 5432)
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@aws-0-ap-southeast-1.pooler.supabase.com:6543/postgres",
      "postgresql://atum_id_login:pw@aws-0-ap-southeast-1.pooler.supabase.com:6543/postgres",
      "postgresql://atum_id_login:pw@AWS-0-AP-SOUTHEAST-1.POOLER.SUPABASE.COM:6543/postgres",
      // Spoofed pooler hostnames
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@evil-pooler.supabase.com:5432/postgres",
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@evilpooler.supabase.com:5432/postgres",
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@.pooler.supabase.com:5432/postgres",
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@aws-0..pooler.supabase.com:5432/postgres",
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@aws-0-ap-southeast-1.pooler.supabase.com.evil.com:5432/postgres",
      // Dotted tenant username on a non-pooler host
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@db.example.com:5432/postgres",
      // Wrong base roles
      "postgresql://postgres.xsmknyzrlfphocagqdpl:pw@aws-0-ap-southeast-1.pooler.supabase.com:5432/postgres",
      "postgresql://service_role.xsmknyzrlfphocagqdpl:pw@aws-0-ap-southeast-1.pooler.supabase.com:5432/postgres",
      "postgresql://postgres:pw@localhost:5432/postgres",
      // Invalid tenant ref format / query / fragment
      "postgresql://atum_id_login.short:pw@aws-0-ap-southeast-1.pooler.supabase.com:5432/postgres",
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@aws-0-ap-southeast-1.pooler.supabase.com:5432/postgres?sslmode=disable",
      "postgresql://atum_id_login.xsmknyzrlfphocagqdpl:pw@aws-0-ap-southeast-1.pooler.supabase.com:5432/postgres#frag",
    ];
    for (const url of rejected) {
      assert.throws(
        () => providerDatabase(url),
        (err: unknown) => err instanceof Refusal && err.status === 400 && err.code === "invalid_request",
        `expected providerDatabase to reject ${url}`,
      );
    }
  });

  it("assertProvider sets local role and timeouts before verifying session_user and current_user", async () => {
    const queries: string[] = [];
    const okTx = (async (strings: TemplateStringsArray) => {
      const q = strings.join("?").trim();
      queries.push(q);
      if (q === "select session_user, current_user") {
        return [{ session_user: "atum_id_login", current_user: "atum_id_provider" }];
      }
      return [];
    }) as unknown as postgres.TransactionSql;

    await assertProvider(okTx);
    assert.deepEqual(queries, [
      "set local role atum_id_provider",
      "set local statement_timeout = '5000ms'",
      "set local lock_timeout = '2000ms'",
      "select session_user, current_user",
    ]);

    // Superuser can SET LOCAL ROLE atum_id_provider, but session_user stays 'postgres' -> fail closed 503
    const wrongSessionTx = (async (strings: TemplateStringsArray) => {
      const q = strings.join("?").trim();
      if (q === "select session_user, current_user") {
        return [{ session_user: "postgres", current_user: "atum_id_provider" }];
      }
      return [];
    }) as unknown as postgres.TransactionSql;
    await assert.rejects(
      assertProvider(wrongSessionTx),
      (err: unknown) => err instanceof Refusal && err.status === 503 && err.code === "temporarily_unavailable",
    );

    // Role lacking atum_id_provider membership fails SET LOCAL ROLE -> fail closed 503
    const deniedRoleTx = (async (strings: TemplateStringsArray) => {
      const q = strings.join("?").trim();
      if (q === "set local role atum_id_provider") {
        throw Object.assign(new Error("permission denied to set role"), { code: "42501" });
      }
      return [];
    }) as unknown as postgres.TransactionSql;
    await assert.rejects(
      assertProvider(deniedRoleTx),
      (err: unknown) => err instanceof Refusal && err.status === 503 && err.code === "temporarily_unavailable",
    );
  });
});
