// Author (or --check) the S1 contract packs, and the amendments this harness owns, from the builders in this directory.
//   node --experimental-strip-types spec/_tools/s1/author-packs.mjs          # write
//   node --experimental-strip-types spec/_tools/s1/author-packs.mjs --check  # rebuild in memory, diff on disk
//
// Each pack is data only: README.md, contract.json, its fixtures and PINNED-SHA256. The two
// contract_pack checkers then prove the pack is self-consistent.
import { existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { cacheState, json, packDigest, signatureCache } from "./lib.mjs";
import { buildCloudAnswering } from "./pack-cloud-answering.mjs";
import { buildDeviceService } from "./pack-device-service.mjs";
import { buildAgentHome } from "./pack-agent-home.mjs";
import { buildWorkspaceTransactions } from "./pack-workspace-transactions.mjs";
import { buildDeviceService11 } from "./pack-device-service-1-1.mjs";
import { buildAgentHome11 } from "./pack-agent-home-1-1.mjs";
import { buildCloudExecution11 } from "./pack-cloud-execution-1-1.mjs";
import { buildCloudExecution12 } from "./pack-cloud-execution-1-2.mjs";
import { buildCloudExecution13 } from "./pack-cloud-execution-1-3.mjs";
import { buildCloudExecution14 } from "./pack-cloud-execution-1-4.mjs";
import { buildCloudExecution15 } from "./pack-cloud-execution-1-5.mjs";
import { buildCloudExecution16 } from "./pack-cloud-execution-1-6.mjs";
import { buildCloudExecution17 } from "./pack-cloud-execution-1-7.mjs";
import { buildCloudExecution18 } from "./pack-cloud-execution-1-8.mjs";
import { buildOwnerTimeZone } from "./pack-owner-time-zone.mjs";
import { buildOwnerLanguage } from "./pack-owner-language.mjs";
import { buildAgentChats } from "./pack-agent-chats.mjs";
import { buildDeviceService3 } from "./pack-device-service-3.mjs";
import { buildCloudExecution2 } from "./pack-cloud-execution-2.mjs";
import { buildCloudExecution21 } from "./pack-cloud-execution-2-1.mjs";
import { buildOwnerLocation } from "./pack-owner-location.mjs";
import { buildCloudExecution23 } from "./pack-cloud-execution-2-3.mjs";
import { buildCloudExecution22 } from "./pack-cloud-execution-2-2.mjs";
import { buildAgentHome2 } from "./pack-agent-home-2.mjs";
import { buildAgentHome21 } from "./pack-agent-home-2-1.mjs";
import { buildAgentHome22 } from "./pack-agent-home-2-2.mjs";
import { buildAgentHome23 } from "./pack-agent-home-2-3.mjs";
import { buildAgentHome24 } from "./pack-agent-home-2-4.mjs";
import { buildAgentHome25 } from "./pack-agent-home-2-5.mjs";
import { buildCloudExecution19 } from "./pack-cloud-execution-1-9.mjs";
import { buildCloudExecution110 } from "./pack-cloud-execution-1-10.mjs";
import { buildCloudExecution111 } from "./pack-cloud-execution-1-11.mjs";
import { buildCloudExecution112 } from "./pack-cloud-execution-1-12.mjs";
import { buildGoogleConnection } from "./pack-google-connection.mjs";
import { buildGoogleConnection2 } from "./pack-google-connection-2.mjs";
import { buildAgentTurns11 } from "./pack-agent-turns-1-1.mjs";
import { buildAgentTurns12 } from "./pack-agent-turns-1-2.mjs";
import { buildAgentTurns13 } from "./pack-agent-turns-1-3.mjs";
import { buildAgentTurns14 } from "./pack-agent-turns-1-4.mjs";
import { buildAgentTurns16 } from "./pack-agent-turns-1-6.mjs";
import { buildAgentTurns17 } from "./pack-agent-turns-1-7.mjs";
import { buildAgentTurns15 } from "./pack-agent-turns-1-5.mjs";
import { buildAgentHome13 } from "./pack-agent-home-1-3.mjs";
import { buildCloudAnswering11 } from "./pack-cloud-answering-1-1.mjs";
import { buildAgentConversation11 } from "./pack-agent-conversation-1-1.mjs";
import { buildAgentHome12 } from "./pack-agent-home-1-2.mjs";
import { buildAgentHome14 } from "./pack-agent-home-1-4.mjs";
import { buildAgentHome15 } from "./pack-agent-home-1-5.mjs";
import { buildAgentHome16 } from "./pack-agent-home-1-6.mjs";
import { buildAgentHome17 } from "./pack-agent-home-1-7.mjs";
import { buildAgentHome18 } from "./pack-agent-home-1-8.mjs";
import { buildCloudFirstUse11 } from "./pack-cloud-first-use-1-1.mjs";
import { buildMobileNativeApi12 } from "./pack-mobile-native-api-1-2.mjs";
import { buildAgentLifecycle11 } from "./pack-agent-lifecycle-1-1.mjs";
import { buildCloudGroup } from "./pack-cloud-group.mjs";
import { buildProviderConnections } from "./pack-provider-connections.mjs";
import { buildModelChoice14 } from "./pack-model-choice-1-4.mjs";
import { buildCloudExecution113 } from "./pack-cloud-execution-1-13.mjs";
import { buildChatGptRelay } from "./pack-chatgpt-relay.mjs";
import { buildModelChoice15 } from "./pack-model-choice-1-5.mjs";
import { buildCloudExecution114 } from "./pack-cloud-execution-1-14.mjs";
import { additiveProblems } from "./additivity.mjs";
import { renderReadme } from "./readme.mjs";

const root = join(dirname(fileURLToPath(import.meta.url)), "..", "..", "..");
const check = process.argv.includes("--check");
// Order matters: a later version names its base's digest, so the base is built first.
const builders = [buildCloudAnswering, buildDeviceService, buildAgentHome, buildWorkspaceTransactions,
  buildDeviceService11, buildAgentHome11, buildCloudExecution11, buildAgentTurns11, buildCloudAnswering11, buildAgentConversation11, buildCloudExecution12,
  buildCloudExecution13, buildAgentHome12, buildAgentHome13, buildCloudExecution14,
  buildCloudExecution15, buildAgentTurns12, buildAgentTurns13, buildAgentTurns14, buildAgentTurns15, buildAgentTurns16, buildAgentTurns17,
  buildCloudExecution16, buildCloudExecution17,
  buildGoogleConnection, buildGoogleConnection2, buildCloudExecution18, buildAgentHome14, buildAgentHome15, buildAgentHome16, buildOwnerTimeZone, buildOwnerLanguage, buildCloudExecution19, buildCloudExecution110,
  buildCloudExecution111, buildCloudExecution112, buildAgentHome17, buildAgentHome18, buildCloudFirstUse11, buildMobileNativeApi12, buildAgentLifecycle11, buildAgentChats,
  buildDeviceService3, buildCloudExecution2, buildAgentHome2, buildAgentHome21,
  buildOwnerLocation, buildCloudExecution21, buildCloudExecution22, buildCloudExecution23, buildAgentHome22, buildAgentHome23, buildAgentHome24, buildAgentHome25, buildCloudGroup,
  buildProviderConnections, buildModelChoice14, buildCloudExecution113, buildChatGptRelay,
  buildModelChoice15, buildCloudExecution114];

let failed = false;
const note = (message) => { console.log(message); };
const problem = (message) => { console.error(message); failed = true; };

// Every pack built in this run, by directory: its files and digest. A later version reads its
// base from here, or, for a pack this harness does not author (a merged, hand-written pack),
// from disk after re-checking that pack's own pin.
const built = new Map();
const baseOf = (dir) => built.get(dir) ?? diskPack(dir);

// A builder that throws, a base that has drifted from its pin, or a file that cannot be read is a
// FAIL line for that pack, and the run goes on to the next one and exits 1.
for (const build of builders) {
  try {
    authorPack(build);
  } catch (error) {
    problem(`FAIL    ${build.name}: ${error.message}`);
  }
}

function authorPack(build) {
  const pack = build({ base: baseOf });
  let packFailed = false;
  const packProblem = (message) => { packFailed = true; problem(message); };
  const files = new Map();
  files.set("README.md", Buffer.from(pack.readme ?? renderReadme(pack), "utf8"));
  files.set("contract.json", Buffer.from(json(withPackFiles(pack)), "utf8"));
  for (const [path, fixture] of Object.entries(pack.fixtures)) {
    // A carried base fixture keeps its exact bytes; a builder's own fixture is canonical JSON.
    files.set(path, fixture.raw ? Buffer.from(fixture.raw) : Buffer.from(json(fixture.value), "utf8"));
  }
  // The pin covers every declared file, sorted by path bytes.
  const sorted = [...files.keys()].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
  const digest = packDigest(sorted.map((path) => [path, files.get(path)]));
  files.set("PINNED-SHA256", Buffer.from(`${digest}\n`, "utf8"));
  built.set(pack.dir, { digest, files });
  // An additive version keeps or widens every shape of its base and carries every fixture of
  // its base byte for byte.
  if (pack.carriesBase) {
    const base = baseOf(pack.carriesBase);
    for (const message of additiveProblems(JSON.parse(base.files.get("contract.json").toString("utf8")), pack.contract)) {
      packProblem(`NARROWS ${pack.dir}: ${message}`);
    }
    for (const [path, body] of base.files) {
      if (!path.startsWith("fixtures/")) continue;
      if (!files.has(path)) packProblem(`DROPPED ${pack.dir}/${path} (carried from ${pack.carriesBase})`);
      else if (!files.get(path).equals(body)) packProblem(`CHANGED ${pack.dir}/${path} (carried from ${pack.carriesBase})`);
    }
  }

  const dir = join(root, pack.dir);
  if (check) {
    for (const [path, body] of files) {
      const full = join(dir, path);
      if (!existsSync(full)) { packProblem(`MISSING ${pack.dir}/${path}`); continue; }
      if (!readFileSync(full).equals(body)) packProblem(`DRIFT   ${pack.dir}/${path}`);
    }
    for (const path of listFiles(dir)) if (!files.has(path)) packProblem(`EXTRA   ${pack.dir}/${path}`);
    if (!packFailed) note(`OK      ${pack.dir} (${files.size} files, sha256=${digest})`);
  } else {
    if (existsSync(dir)) rmSync(dir, { recursive: true });
    for (const [path, body] of files) {
      const full = join(dir, path);
      mkdirSync(dirname(full), { recursive: true });
      writeFileSync(full, body);
    }
    note(`WROTE   ${pack.dir} (${files.size} files, sha256=${digest})`);
  }
}

// Fill contract.pack_files from the declared fixtures plus README/contract, sorted and unique.
function withPackFiles(pack) {
  const fixtureFiles = Object.keys(pack.fixtures);
  const packFiles = ["README.md", "contract.json", ...fixtureFiles]
    .sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
  const fixtures = Object.entries(pack.fixtures).map(([file, entry]) => ({
    file, ...(entry.message ? { message: entry.message } : { machine: machineName(entry) }),
    expect: entry.expect, ...(entry.violation ? { violation: entry.violation } : {}),
  }));
  const { dir: _dir, fixtures: _fx, contract } = pack;
  // pack_files must be the 3rd key (after id/version/status) per existing packs; rebuild ordered.
  const ordered = { contract_id: contract.contract_id, version: contract.version, status: contract.status,
    pack_files: packFiles, ...rest(contract), fixtures };
  return ordered;
}
function rest(contract) {
  const { contract_id: _a, version: _b, status: _c, ...rest } = contract;
  return rest;
}
function machineName(entry) { return entry.machine; }

// A pack on disk that this harness does not author: its declared files, re-pinned and compared.
function diskPack(dir) {
  const full = join(root, dir);
  const contract = JSON.parse(readFileSync(join(full, "contract.json"), "utf8"));
  const files = new Map(contract.pack_files.map((path) => [path, readFileSync(join(full, path))]));
  const digest = packDigest(contract.pack_files.map((path) => [path, files.get(path)]));
  const pinned = readFileSync(join(full, "PINNED-SHA256"), "utf8").trim();
  if (digest !== pinned) throw new Error(`${dir}: its files hash to ${digest}, not its pin ${pinned}`);
  return { digest, files, contract };
}

function listFiles(dir, base = dir) {
  if (!existsSync(dir)) return [];
  const out = [];
  for (const name of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, name.name);
    if (name.isDirectory()) out.push(...listFiles(full, base));
    else out.push(full.slice(base.length + 1));
  }
  return out;
}

if (cacheState.dirty && !check) {
  writeFileSync(join(dirname(fileURLToPath(import.meta.url)), "signature-cache.json"), json(sortKeys(signatureCache())));
  note("WROTE   signature-cache.json");
} else if (cacheState.dirty && check) {
  problem("the signature cache would change; run author-packs.mjs without --check with S1_TEST_PRIVATE_KEYS set");
}
function sortKeys(object) {
  return Object.fromEntries(Object.keys(object).sort().map((key) => [key, object[key]]));
}

process.exit(failed ? 1 : 0);
