// atum.agent-home/2.2 — browser profiles remain non-portable; retained sessions restore separately.
import { constant, fixture, obj, readme, ref } from "./cloud-computer-common.mjs";

const DIR = "spec/agent-home/v2.2";
const BASE = "spec/agent-home/v2.1";
const CLOUD = "spec/cloud-execution/v2.1";

function carriedFixtures(basePack, baseContract) {
  return Object.fromEntries(baseContract.fixtures.map((entry) => {
    const { file, message, machine, expect, violation } = entry;
    return [file, {
      ...(message ? { message } : { machine }), expect, ...(violation ? { violation } : {}),
      value: JSON.parse(basePack.files.get(file).toString("utf8")),
    }];
  }));
}

export function buildAgentHome22({ base }) {
  const previous = base(BASE);
  const cloud = base(CLOUD);
  const previousContract = previous.contract ?? JSON.parse(previous.files.get("contract.json").toString("utf8"));
  const { pack_files: _files, fixtures: _fixtures, version: _version, ...baseContract } = previousContract;
  const boundary = obj({
    homeId: ref("uuid"),
    browserProfilesInPortableCheckpoints: constant(false),
    retainedSessionStore: constant("separate_encrypted_store"),
    retainedSessionRestoreContract: constant("atum.cloud-execution/2.1"),
    retainedSessionRestoreOutcome: constant("restored_when_current"),
    accountRestoreBrowserMessage: constant("browser.restore.record"),
    cloudRestoreRecordBrowserState: constant("forbidden"),
  });
  const contract = {
    ...baseContract,
    version: "2.2",
    base: {
      contract: "atum.agent-home/2.1", path: BASE, kind: "pack", sha256: previous.digest,
      rule: "additive browser-session boundary amendment; every 2.1 fixture remains byte-identical",
    },
    row: "Portable home checkpoints continue to exclude browser profiles while separate retained sessions follow cloud-execution/2.1",
    dependencies: [
      ...baseContract.dependencies,
      { contract: "atum.cloud-execution/2.1", path: CLOUD, sha256: cloud.digest },
    ],
    browserSessionBoundary: {
      portableCheckpoint: "browser profiles, cookies and browser sessions remain excluded",
      retainedStore: "separate encrypted retained-session store, outside portable checkpoints",
      restore: "atum.cloud-execution/2.1 decides restored versus login_required, filters durable removed-site tombstones and preserves the idle clock",
      message: "account restore emits browser session state only as browser.restore.record; restore.record carries no browser session state",
    },
    types: { ...baseContract.types, browser_session_boundary: boundary },
    messages: {
      ...baseContract.messages,
      "home.browser-session-boundary": { direction: "conformance", schema: ref("browser_session_boundary") },
    },
  };
  const fixtureValue = {
    homeId: "16161616-1616-4616-8616-161616161616",
    browserProfilesInPortableCheckpoints: false,
    retainedSessionStore: "separate_encrypted_store",
    retainedSessionRestoreContract: "atum.cloud-execution/2.1",
    retainedSessionRestoreOutcome: "restored_when_current",
    accountRestoreBrowserMessage: "browser.restore.record",
    cloudRestoreRecordBrowserState: "forbidden",
  };
  const fixtures = {
    ...carriedFixtures(previous, previousContract),
    "fixtures/home.browser-session-boundary.json": fixture("home.browser-session-boundary", fixtureValue),
    "fixtures/reject-home.browser-session-boundary-profile-in-checkpoint.json": fixture(
      "home.browser-session-boundary",
      { ...fixtureValue, browserProfilesInPortableCheckpoints: true },
      "reject",
      "const",
    ),
    "fixtures/reject-home.browser-session-boundary-old-restore-contract.json": fixture(
      "home.browser-session-boundary",
      { ...fixtureValue, retainedSessionRestoreContract: "atum.cloud-execution/2" },
      "reject",
      "const",
    ),
  };
  return {
    dir: DIR, carriesBase: BASE, contract, fixtures,
    readme: readme("atum.agent-home", "2.2", [
      "This minimal additive amendment keeps the portable-home boundary exact: browser profiles, cookies and browser sessions remain excluded from every portable checkpoint.",
      "",
      "Retained browser sessions live in the separate encrypted store. Their restore, expiry, revocation, per-site removal tombstones and erase semantics are governed by atum.cloud-execution/2.1. Restoring that separate store never makes browser profiles part of an agent-home checkpoint.",
      "",
      "Account restore emits browser session state exactly once as browser.restore.record. The cloud restore.record carries no browser session state for 2.1 consumers.",
      "",
      "Every 2.1 fixture remains byte-identical.",
    ].join("\n")),
  };
}
