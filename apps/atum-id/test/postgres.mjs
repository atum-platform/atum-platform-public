// Run explicitly after build. This script never accepts an external database.
import assert from "node:assert/strict";
import { execFileSync, execFile } from "node:child_process";
import { randomBytes } from "node:crypto";
import { chmodSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import postgres from "postgres";
import {
  PostgresAuthority, PostgresVault, assertProvider, providerDatabase, now, sha256, hostedCopy, random,
  completionDigest, ISSUER, MAS_ISSUER, adapter,
} from "../dist/index.js";

const root = resolve(import.meta.dirname, "../../..");
const self = join(import.meta.dirname, "postgres.mjs");
const run = (bin, args, options = {}) => execFileSync(bin, args, {
  encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], ...options,
});
const pg = name => process.env.POSTGRES17_BIN ? join(process.env.POSTGRES17_BIN, name) : name;
const read = path => readFileSync(path, "utf8");

if (process.argv[2] === "consumer") {
  const { url, key, ca, code } = JSON.parse(read(0));
  const v = new PostgresVault(url, Buffer.from(key, "hex"), ca);
  try {
    assert.equal((await v.get("AuthorizationCode",code)).jti,code);
    process.stdout.write(String(await v.consume("AuthorizationCode",code)));
  } finally {
    await v.close();
  }
} else {
  assert.match(run(pg("initdb"),["--version"]),/ 17\./);
  const socket = createServer();
  await new Promise(resolve => socket.listen(0, "127.0.0.1", resolve));
  const port = socket.address().port;
  await new Promise(resolve => socket.close(resolve));
  const dir = mkdtempSync(join(root,".idpg-"));
  const data = join(dir,"db");
  const pw = random();
  let started = false;
  const psql = (...args) => run(pg("psql"),["-XqAt","-h",dir,"-p",String(port),"-U","postgres","-d","postgres",
    "-v","ON_ERROR_STOP=1",...args], {env:{...process.env, PGOPTIONS:"-c client_min_messages=warning"}});
  const sql = statement => psql("-c",statement).trim();
  const up = join(root,"supabase/migrations/0682_atum_id_provider.sql");
  const down = join(root,"supabase/rollbacks/0682_atum_id_provider.down.sql");
  const acl = () => sql(`select oid::regprocedure,proacl from pg_proc where pronamespace in
    ('atum'::regnamespace,'atum_private'::regnamespace) order by oid`);
  try {
    writeFileSync(join(dir,"pw"),random(),{mode:0o600});
    run(pg("initdb"),["-D",data,"-U","postgres","--no-locale","-E","UTF8","--auth-local=trust",
      "--auth-host=scram-sha-256","--pwfile="+join(dir,"pw")]);
    run(process.env.OPENSSL ?? "openssl",["req","-x509","-newkey","rsa:2048","-nodes","-days","1",
      "-subj","/CN=localhost","-addext","subjectAltName=DNS:localhost,IP:127.0.0.1",
      "-keyout",join(data,"server.key"),"-out",join(data,"server.crt")]);
    chmodSync(join(data,"server.key"),0o600);
    run(pg("pg_ctl"),["-D",data,"-l",join(dir,"pg.log"),"-o",
      `-h 127.0.0.1 -k '${dir}' -p ${port} -c ssl=on -c timezone=UTC -c log_parameter_max_length_on_error=0`,"-w","start"]);
    started = true;
    psql("-f",join(root,"scripts/cloud-native-bootstrap.sql"));
    const migrations = join(root,"supabase/migrations");
    const files = readdirSync(migrations).filter(f => /^\d+_.*\.sql$/.test(f) && !f.startsWith("0682_")
      && (f.slice(0,4)<="0681" || f.startsWith("20260813"))).sort();
    for (const file of files) {
      let path = join(migrations,file);
      if (file.startsWith("0013_")) {
        // Same inert cron/net fixtures as scripts/app-bots-native-postgres.mjs.
        const body = read(path).replace(/^create extension if not exists pg_(net|cron).*$/gm,"");
        path = join(dir,file);
        writeFileSync(path,body);
      }
      psql("-1","-f",path);
    }
    const before = acl();
    psql("-f",up);
    psql("-f",up);
    assert.equal(acl(),before);
    psql("-f",down);
    assert.equal(acl(),before);
    assert.equal(sql("select to_regnamespace('atum_id') is null"),"t");
    psql("-f",up);
    console.log("PG17 predecessor migrations",files.length,"upgrade, replay, ACL parity and down/up passed");
    for (const prefix of ["0137","0258","0682"]) {
      const tests = join(root,"supabase/tests");
      const file = readdirSync(tests).find(f => f.startsWith(prefix+"_") && f.endsWith(".test.sql"));
      const tap = psql("-f",join(tests,file));
      const n = tap.match(/^ok \d+/gm)?.length;
      assert.doesNotMatch(tap,/^not ok|# skip|Looks like you/im);
      assert.ok(n && tap.split("\n").includes("1.."+n));
      console.log(file,n,"passed");
    }
    // Credentials exist only in the temporary cluster. Never print them or put them in argv.
    run(pg("psql"),["-Xq","-v","ON_ERROR_STOP=1","-h",dir,"-p",String(port),"-U","postgres","-d","postgres"],
      {stdio:["pipe","pipe","pipe"],input:`alter role atum_id_login password '${pw}';`});
    const ca = read(join(data,"server.crt"));
    const url = `postgres://atum_id_login:${pw}@localhost:${port}/postgres`;
    const superUrl = `postgres://postgres:${read(join(dir,"pw"))}@localhost:${port}/postgres`;
    await proof(url,ca,sql,superUrl);
    assert.throws(() => psql("-f",down),/0682 rollback refused: durable Atum ID facts/);
    assert.equal(sql("select count(*) from atum_id.receipts"),"1");
    await proofPurgeCli(url,ca,dir,sql);
    console.log("TLS login, role denial, reconnect, vault races, all RPCs, provisioning, purge CLI and durable rollback guard passed");
  } finally {
    if (started) run(pg("pg_ctl"),["-D",data,"-m","immediate","-w","stop"]);
    rmSync(dir,{recursive:true,force:true});
  }
}

async function proof(url,ca,sql,superUrl) {
  const key = randomBytes(32);
  const v = new PostgresVault(url,key,ca);
  const a = new PostgresAuthority(url,ca);
  const db = providerDatabase(url,ca);
  const login = postgres(url,{ssl:{ca,rejectUnauthorized:true}});
  const superuser = postgres(superUrl,{ssl:{ca,rejectUnauthorized:true}});
  const denied = { code: "42501" };
  try {
    await assert.rejects(superuser.begin(assertProvider),{code:"temporarily_unavailable"});
    await assert.rejects(login`select atum_id.atum_id_client_states()`,denied);
    await assert.rejects(login`set role atum_id_owner`,denied);
    // Simulate Supavisor stripping startup options: raw atum_id_login assumes atum_id_provider
    // strictly within the transaction via SET LOCAL ROLE and reverts after COMMIT.
    await login.begin(async tx => {
      await assertProvider(tx);
      const [settings] = await tx`select session_user, current_user, current_setting('statement_timeout') as st, current_setting('lock_timeout') as lt`;
      assert.equal(settings.session_user, "atum_id_login");
      assert.equal(settings.current_user, "atum_id_provider");
      assert.equal(settings.st, "5s");
      assert.equal(settings.lt, "2s");
      const [states] = await tx`select atum_id.atum_id_client_states() as result`;
      assert.equal(states.result.outcome, "ok");
    });
    await assert.rejects(login`select atum_id.atum_id_client_states()`,denied);
    await db.begin(assertProvider);
    await assert.rejects(db`set role service_role`,denied);
    await assert.rejects(db`select * from atum.app_subjects`,denied);
    await assert.rejects(db`select * from atum_id.grants`,denied);
    await assert.rejects(db`select atum_private.require_app_owner(null,null)`,denied);
    assert.equal((await a.clientStates())[0].status,"dark");
    await assert.rejects(db`select * from atum_id.consents`,denied);
    const code = random(), uid = random();
    await v.put("AuthorizationCode",code,{ jti:code },now()+60,{uid});
    assert.equal((await v.byUid("AuthorizationCode",uid)).jti,code);
    assert.equal(sql(`select count(*) from atum_id.vault where position(convert_to('${code}','UTF8') in cipher)>0`),"0");
    sql("select pg_terminate_backend(pid,3000) from pg_stat_activity where usename='atum_id_login'");
    // Allow socket close events to reach the pool after the synchronous admin command.
    await delay(100);
    assert.equal((await a.clientStates())[0].status,"dark");
    assert.equal((await v.get("AuthorizationCode",code)).jti,code);
    const consume = () => new Promise((resolve,reject) => {
      const child = execFile(process.execPath,[self,"consumer"],(err,out) => err ? reject(err) : resolve(out));
      child.stdin.end(JSON.stringify({key:key.toString("hex"),code,url,ca}));
    });
    assert.deepEqual((await Promise.all([consume(),consume()])).sort(),["false","true"]);
    const release = await v.acquireCode(sha256(code));
    const second = v.acquireCode(sha256(code));
    await release();
    await (await second)();
    const replay = () => v.put("Assertion","shared",{},now()+60,{unique:true});
    assert.deepEqual((await Promise.all([replay(),replay()])).sort(),[false,true]);
    await v.put("Screen","once",{ok:true},now()+30);
    assert.equal((await Promise.all([v.take("Screen","once"),v.take("Screen","once")])).filter(Boolean).length,1);
    sql("update atum_id.vault set exp=0");
    assert.equal(await v.get("AuthorizationCode",code),undefined);
    const purged = await v.purge();
    assert.ok(purged.deletedVaultRows >= 1);
    assert.equal(sql("select count(*) from atum_id.vault"),"0");
    const client = "moon-web", interaction = random(), verified_sub = "TEST_ONLY_ID_PG";
    const args = {client,interaction,verified_issuer:MAS_ISSUER,verified_sub,ip_bucket:sha256("loopback")};
    await assert.rejects(a.begin({...args,interaction:"short"}),{code:"invalid_request"});
    assert.equal(sql("select sum(hits) from atum_id.ingress"),"2");
    const fixture = read(join(root,"supabase/tests/0682_atum_id_provider.test.sql"));
    const setup = fixture.split("-- BEGIN PG17 FIXTURE")[1]?.split("-- END PG17 FIXTURE")[0];
    assert.ok(setup);
    sql(setup);
    sql("update atum_id.clients set status='live' where client_id='moon-web'");
    const presented = await a.begin(args);
    assert.equal(presented.needs_ack,true);
    assert.equal(presented.link_state,"never_linked");
    const grant = await a.authorize({client,interaction,decision:"approve",versions:presented.versions,
      locale:"en",copy_digest:hostedCopy.en.digest,acknowledged:true});
    assert.equal(grant.atum_link_state,"never_linked");
    const token = random(), secret = random(), attempt_digest = sha256(grant.atum_link_attempt);
    assert.equal(await a.bindToken({grant:grant.grant,token_digest:sha256(token),expires_at:now()+250}),true);
    const claim_id = sql(`select atum.create_bound_app_claim('${presented.app_id}','${presented.app_version_id}',
      repeat('X',43),'0682-integration',600,'https://moon.example/linked','${sha256(secret)}',repeat('a',64),'${attempt_digest}')->>'claim_id'`);
    const q = {client,claim_id,attempt_digest};
    assert.equal((await a.claimStatus(q)).status,"open");
    const complete = () => a.completeLink({client,claim_id,token_digest:sha256(token),claim_token_digest:sha256(secret),
      assertion_jti:random(),request_digest:completionDigest(ISSUER+"link/complete",token,claim_id,secret)});
    // Hold the same identity lock from another session. Both bounded
    // attempts must time out without partially revoking the grant.
    await db.begin(async tx => {
      await tx`select pg_advisory_xact_lock(hashtextextended(
        'atum.identity.p:'||${presented.app_id}::text||':'||${sql("select principal from atum_id.grants limit 1")}::text,0))`;
      await assert.rejects(a.revokeGrant(grant.grant),{code:"temporarily_unavailable"});
    });
    const results = await Promise.all(Array.from({length:20},complete));
    assert.ok(results.every(r => r.link_epoch===1 && r.installation_id===grant.atum_installation_id));
    assert.equal(sql("select count(*) from atum.app_claim_lifecycle_outbox where claim_id='"+claim_id+"'"),"1");
    await v.put("Grant",grant.grant,grant,now()+60,{grantId:grant.grant});
    await adapter({authority:a,vault:v})("Grant").destroy(grant.grant);
    assert.equal(await v.get("Grant",grant.grant),undefined);
    await assert.rejects(complete(),{code:"invalid_token"});
    assert.equal((await a.claimStatus(q)).status,"committed");
    // A linked account with current terms confirms without a box. SQL still records the exact copy.
    const again = random();
    const returning = await a.begin({...args,interaction:again});
    assert.equal(returning.link_state,"linked");
    assert.equal(returning.needs_ack,false);
    assert.equal(returning.connection_confirmed,true);
    const confirmed = await a.authorize({client,interaction:again,decision:"approve",versions:returning.versions,
      locale:"vi",copy_digest:hostedCopy.vi.digest,acknowledged:false});
    assert.equal(confirmed.atum_link_state,"linked");
    assert.equal(confirmed.atum_link_attempt,undefined);
    assert.equal(confirmed.sub,grant.sub);
    assert.equal(sql(`select concat_ws(',',decision,terms,connection,acknowledged,locale,copy_digest) from atum_id.consents
      where interaction=atum_id.digest('${again}')`),"approve,1,1,f,vi,"+hostedCopy.vi.digest);
    console.log("Returning link_state, one-click receipt and copy digest passed");
    // Withdrawal targets one receipt, revokes all client grants and leaves the link alone.
    const withdraw = id => sql(`insert into atum_id.withdrawals(interaction) values(atum_id.digest('${id}'))`);
    withdraw(again);
    assert.equal(sql("select count(*) from atum_id.grants where revoked_at is null"),"0");
    const pending = random();
    const partial = await a.begin({...args,interaction:pending});
    assert.equal(partial.link_state,"linked");
    assert.equal(partial.needs_ack,false); // The original Moon approval still stands.
    assert.equal(partial.connection_confirmed,true);
    // Even a dark second registration makes the global terms inference unsafe.
    sql(`insert into atum_id.clients(client_id,app_id,metadata_sha256)
      values('other-web','00000000-0000-4000-8000-000000000003',repeat('0',64))`);
    const multiple = await a.begin({...args,interaction:random()});
    assert.equal(multiple.needs_ack,false);
    assert.equal(multiple.link_state,"linked");
    assert.equal(multiple.connection_confirmed,false);
    sql("delete from atum_id.clients where client_id='other-web'");
    withdraw(interaction);
    await assert.rejects(a.authorize({client,interaction:pending,decision:"approve",versions:partial.versions,
      locale:"vi",copy_digest:hostedCopy.vi.digest,acknowledged:false}),{code:"consent_stale"});
    const withdrawn = await a.begin({...args,interaction:random()});
    assert.equal(withdrawn.link_state,"linked");
    assert.equal(withdrawn.needs_ack,true);
    assert.equal(withdrawn.connection_confirmed,false);
    console.log("Partial and full withdrawal, outstanding screen and second registration passed");
    for (const [table,column] of [["atum.matrix_agents","owner"],["atum.matrix_executors","owner"],
      ["atum_private.cloud_enrollments","owner"],["ledger.principal_accounts","principal"],["ledger.allowance_claims","principal"],
      ["ledger.allowance_identity_bindings","principal"],["atum_private.app_onboarding_first_value_deliveries","principal"]])
      assert.equal(sql(`select count(*) from ${table} where ${column} in (select principal from atum_id.grants)`),"0",table);
  } finally {
    await Promise.all([v.close(),a.close(),db.end({ timeout: 1 }),login.end({ timeout: 1 }),superuser.end({ timeout: 1 })]);
  }
}

async function proofPurgeCli(url, ca, dir, sql) {
  const key = randomBytes(32);
  const storageKey = key.toString("base64url");
  const caPath = join(dir, "db", "server.crt");
  const configPath = join(dir, "purge-config.json");
  writeFileSync(configPath, JSON.stringify({ storageKey }), { mode: 0o600 });
  chmodSync(configPath, 0o600);
  const v = new PostgresVault(url, key, ca);
  try {
    await v.put("Screen", "expired-item", { ok: true }, now() + 60);
    await v.put("Screen", "live-item", { ok: true }, now() + 600);
    sql("update atum_id.vault set exp = 0 where lookup = '" + sha256(JSON.stringify(["Screen", "expired-item"])) + "'");
    sql("insert into atum_id.ingress(bucket, window_start, hits) values ('" + sha256("old-ip") + "', clock_timestamp() - interval '10 minutes', 5) on conflict(bucket) do update set window_start = excluded.window_start");
    sql("insert into atum_id.ingress(bucket, window_start, hits) values ('" + sha256("fresh-ip") + "', date_trunc('minute', clock_timestamp()), 1) on conflict(bucket) do update set window_start = excluded.window_start");

    const env = {
      ...process.env,
      ATUM_ID_DATABASE_URL: url,
      ATUM_ID_DATABASE_ROLE: "atum_id_provider",
      ATUM_ID_DATABASE_SSL_CA_FILE: caPath,
    };
    const purgeJs = join(root, "apps/atum-id/dist/purge.js");

    const dryRaw = run(process.execPath, [purgeJs, "--config", configPath, "--dry-run"], { env });
    assert.equal(dryRaw.includes(storageKey), false, "purge dry-run leaked storageKey");
    assert.equal(dryRaw.includes(url), false, "purge dry-run leaked database URL");
    const dry = JSON.parse(dryRaw);
    assert.equal(dry.ok, true);
    assert.equal(dry.dryRun, true);
    assert.ok(dry.expiredVaultRows >= 1);
    assert.ok(dry.expiredIngressRows >= 1);
    assert.equal(dry.deletedVaultRows, 0);
    assert.equal(dry.deletedIngressRows, 0);

    // postgres.js prints notices by default. A server message must never reach CLI output.
    sql(`create function public.purge_notice() returns trigger language plpgsql as $$
      begin raise notice 'SYNTHETIC_PRIVATE_NOTICE'; return null; end $$;
      create trigger purge_notice after delete on atum_id.vault for each statement
      execute function public.purge_notice()`);
    const liveRaw = run(process.execPath, [purgeJs, "--config", configPath], { env });
    assert.equal(liveRaw.includes("SYNTHETIC_PRIVATE_NOTICE"), false);
    assert.equal(liveRaw.includes(storageKey), false, "purge live leaked storageKey");
    assert.equal(liveRaw.includes(url), false, "purge live leaked database URL");
    const live = JSON.parse(liveRaw);
    assert.equal(live.ok, true);
    assert.equal(live.dryRun, false);
    assert.equal(live.deletedVaultRows, dry.expiredVaultRows);
    assert.equal(live.deletedIngressRows, dry.expiredIngressRows);

    assert.equal((await v.get("Screen", "live-item")).ok, true, "unexpired vault row must survive purge");
    assert.equal(await v.get("Screen", "expired-item"), undefined);
  } finally {
    await v.close();
  }
}
