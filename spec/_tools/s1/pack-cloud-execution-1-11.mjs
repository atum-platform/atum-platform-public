// atum.cloud-execution/1.11 — the per-agent daily spending cap's admission refusal.
// 1.10 has no admission refusal at all, and model-choice/1.3 says execution refusal reasons
// belong to cloud-execution. 1.11 therefore ADDS one refusal message and its two fact types
// beside 1.10 (additive: nothing is edited or removed). It changes no admission function, no
// dispatch row, no route and no migration; those land in the platform step that follows.
import { arr, constant, enumOf, int, obj, oneOf, ref, str } from "./lib.mjs";
import { buildCloudExecution110 } from "./pack-cloud-execution-1-10.mjs";

const BASE_DIR = "spec/cloud-execution/v1.10";
const POLICY_DIR = "spec/model-choice/v1.3";
const MAX_SAFE = 9007199254740991;
const ZONE = "Asia/Ho_Chi_Minh";
const COUNTS = "atum_billed_only";

const cap = obj({
  dailyProtons: int(1, MAX_SAFE),
  timeZone: constant(ZONE),
  warningPercent: constant(80),
  counts: constant(COUNTS),
});
const spend = obj({
  day: str(10, 10, "[0-9]{4}-[0-9]{2}-[0-9]{2}"),
  usedProtons: int(0, MAX_SAFE),
});
const refusal = obj({
  state: constant("refused"),
  reason: enumOf(["daily_cap_exhausted"]),
  cap: ref("model_daily_cap"),
  spend: ref("model_daily_spend"),
});
// Cap 0 is uncapped: it can be admitted, and it can never be the cap of a refusal. The
// refusal's own model_daily_cap min of 1 carries that rule on the wire; this decision table
// carries it as an accepted conformance vector.
const admissionVector = oneOf(
  obj({ capProtons: constant(0), usedProtons: int(0, MAX_SAFE), outcome: constant("admitted") }),
  obj({ cap: ref("model_daily_cap"), usedProtons: int(0, MAX_SAFE), outcome: constant("admitted") }),
  obj({ cap: ref("model_daily_cap"), usedProtons: int(0, MAX_SAFE), outcome: constant("daily_cap_exhausted") }),
);

export function buildCloudExecution111({ base }) {
  const v110 = buildCloudExecution110({ base });
  const basePin = base(BASE_DIR);
  const policy = base(POLICY_DIR);
  const contract = structuredClone(v110.contract);
  contract.version = "1.11";
  contract.base = {
    contract: "atum.cloud-execution/1.10", path: BASE_DIR, sha256: basePin.digest,
    rule: "additive: every 1.10 type, message, invariant and fixture is carried unchanged; 1.11 adds the per-agent daily-cap refusal, its cap and spend facts, and the cap-0 admission vector",
  };
  contract.row = "Reliability-first program item 23 (D25/S18): per-agent daily spending cap refusal";
  contract.dependencies = [
    ...(v110.contract.dependencies ?? []),
    { contract: "atum.model-choice/1.3", path: POLICY_DIR, sha256: policy.digest },
  ];
  contract.amendments = [...contract.amendments,
    {
      id: "A13",
      sections: ["§6.3", "§6.4"],
      change: "a managed admission may be refused with managed.admission.refusal: state refused, reason daily_cap_exhausted, the agent's cap (dailyProtons at least 1, timeZone Asia/Ho_Chi_Minh, warningPercent 80, counts atum_billed_only) and the Asia/Ho_Chi_Minh day's spend (day, usedProtons). usedProtons is held plus settled Atum-billed spend, ceiled once to Protons; it is at least dailyProtons in every refusal. A call admitted before the cap was reached finishes and its full charge is recorded; later calls and later turns are refused. dailyProtons 0 means no cap and never appears in a refusal. The refusal is not stored: every admission re-reads the cap, so a raise admits the next call and a lower cap below spend refuses the next one. It clears at 00:00 Asia/Ho_Chi_Minh of the next day or with a cap raise; no retry duration is carried. A refused occurrence skips with reason daily_cap; no other reason is valid in this message, and a refusal is never couldnt_confirm",
    },
    {
      id: "A14",
      sections: ["§6.4"],
      change: "wire mapping: the platform returns the refusal in its existing controller error envelope as HTTP 403 {error:'matrix_403',details:{reason:'daily_cap_exhausted',cap,spend}}; the Mac owner-managed edge returns {error:'daily_cap_exhausted',retryable:false,details:{reason,cap,spend}}. details is this pack's refusal without state, so consumers that know only {error,details.reason} keep working. The sandbox's provider error code is atum_daily_cap_exhausted. The refusal is terminal for that message and is never an uncertain outcome",
    },
  ];
  contract.types = {
    ...contract.types,
    model_daily_cap: cap,
    model_daily_spend: spend,
    managed_admission_vector: admissionVector,
  };
  contract.messages = {
    ...contract.messages,
    "managed.admission.refusal": { direction: "platform_to_controller", schema: refusal },
    "managed.admission.vectors": {
      direction: "conformance",
      schema: obj({ vectors: arr(ref("managed_admission_vector"), { min: 3, max: 3, unique: true }) }),
    },
  };
  contract.invariants = [...contract.invariants,
    { id: "daily_cap_refusal.at_or_over_cap", message: "managed.admission.refusal", op: "le",
      left: "cap.dailyProtons", right: ["spend.usedProtons"], required: true },
  ];

  const fixtures = { ...v110.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const capOf = (protons) => ({ dailyProtons: protons, timeZone: ZONE, warningPercent: 80, counts: COUNTS });
  const spendOf = (used, day = "2026-10-21") => ({ day, usedProtons: used });
  const M = "managed.admission.refusal";

  add("managed-admission-refusal-daily-cap.response.json", M, {
    state: "refused", reason: "daily_cap_exhausted", cap: capOf(200_000), spend: spendOf(200_123),
  });
  add("managed-admission-refusal-at-cap.response.json", M, {
    state: "refused", reason: "daily_cap_exhausted", cap: capOf(200_000), spend: spendOf(200_000),
  });
  add("managed-admission-vectors-daily-cap.json", "managed.admission.vectors", { vectors: [
    { capProtons: 0, usedProtons: 250_000, outcome: "admitted" },
    { cap: capOf(200_000), usedProtons: 199_999, outcome: "admitted" },
    { cap: capOf(200_000), usedProtons: 200_000, outcome: "daily_cap_exhausted" },
  ] });

  add("managed-admission-refusal-below-cap.response.json", M, {
    state: "refused", reason: "daily_cap_exhausted", cap: capOf(200_000), spend: spendOf(150_000),
  }, "reject", "invariant");
  add("managed-admission-refusal-cap-zero.response.json", M, {
    state: "refused", reason: "daily_cap_exhausted", cap: capOf(0), spend: spendOf(250_000),
  }, "reject", "bound");
  add("managed-admission-refusal-unknown-reason.response.json", M, {
    state: "refused", reason: "budget_exhausted", cap: capOf(200_000), spend: spendOf(200_123),
  }, "reject", "enum");
  add("managed-admission-refusal-timezone.response.json", M, {
    state: "refused", reason: "daily_cap_exhausted",
    cap: { ...capOf(200_000), timeZone: "UTC" }, spend: spendOf(200_123),
  }, "reject", "const");
  add("managed-admission-refusal-day-shape.response.json", M, {
    state: "refused", reason: "daily_cap_exhausted", cap: capOf(200_000), spend: spendOf(200_123, "21-10-2026"),
  }, "reject", "pattern");
  add("managed-admission-refusal-extra-field.response.json", M, {
    state: "refused", reason: "daily_cap_exhausted", cap: capOf(200_000), spend: spendOf(200_123),
    retryAfterMs: 3_600_000,
  }, "reject", "unknown_field");
  add("managed-admission-vectors-cap-zero-refusal.json", "managed.admission.vectors", { vectors: [
    { capProtons: 0, usedProtons: 250_000, outcome: "daily_cap_exhausted" },
    { capProtons: 0, usedProtons: 1, outcome: "admitted" },
    { cap: capOf(200_000), usedProtons: 200_000, outcome: "daily_cap_exhausted" },
  ] }, "reject", "variant");

  return { dir: "spec/cloud-execution/v1.11", carriesBase: BASE_DIR, contract, fixtures, readme: readme(contract) };
}

function readme(c) {
  return `# \`atum.cloud-execution/1.11\`: per-agent daily-cap admission refusal

- **Row:** ${c.row}. Authored on 2026-10-21.
- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every 1.10 type, message, invariant and fixture is carried byte for byte; 1.11 adds one refusal message and two fact types.
- **Policy dependency:** \`atum.model-choice/1.3\`, pinned \`${c.dependencies.at(-1).sha256}\`; default 200,000 Protons, 0 = no cap, 80% warning, \`Asia/Ho_Chi_Minh\` day, Atum-billed spend only.
- **Boundary:** contract and synthetic fixtures only. It changes no admission function, dispatch row, route, migration, controller or flag.
- **Status:** unmerged 1.11 candidate; frozen when merged, and never edited after.
- **Checked by** \`pnpm verify:s1-contracts\`. Authored and re-checked by \`spec/_tools/s1/author-packs.mjs\`.

## Why 1.11

1.10 has no admission refusal: its messages are the three dispatch responses and their vectors. The frozen
model-choice/1.3 pack already records the cap rule and says execution refusal reasons belong to the later
cloud-execution contract. 1.11 is that contract, one additive version later so 1.10 stays byte-identical.

The refusal is data, not a new policy. The platform decides every refusal; the controller maps it. A
controller must not compute the cap itself: it has no authoritative spend view and a local refusal would
be a second source of truth.

## The refusal facts

| Field | Meaning |
| --- | --- |
| \`state\` | always \`refused\` |
| \`reason\` | always \`daily_cap_exhausted\` |
| \`cap.dailyProtons\` | the agent's cap for the day, 1 or more; 0 is uncapped and cannot be a refusal |
| \`cap.timeZone\` | always \`Asia/Ho_Chi_Minh\` |
| \`cap.warningPercent\` | always \`80\` |
| \`cap.counts\` | always \`atum_billed_only\` |
| \`spend.day\` | the \`Asia/Ho_Chi_Minh\` calendar day, \`YYYY-MM-DD\` |
| \`spend.usedProtons\` | held plus settled Atum-billed Protons for that agent and day, ceiled once |

The message is strict: exactly these keys, no retry duration and no provider endpoint or credential.
A refusal whose \`spend.usedProtons\` is below \`cap.dailyProtons\` is invalid; a refusal from a cap of 0
is invalid. The conformance vectors pin that a cap-0 admission is admitted, never refused.

**Pack spelling.** The pack DSL writes a strict object by omitting \`additional\` and spells the
"at or over the cap" rule as the \`le\` invariant \`cap.dailyProtons <= spend.usedProtons\`; the checker has
no \`ge\`/constant comparison. Both are the existing convention's spelling of §C.3's \`additional:false\`
and \`usedProtons >= dailyProtons\`, with the same meaning.

## Semantics

- **The crossing call finishes.** A model call or Mac provider attempt admitted while committed spend was
  below the cap completes and records its full charge. No call is killed mid-stream.
- **Later calls and later turns are refused.** The next call in the same turn is refused, and the next
  turn is refused before its sandbox starts or its Mac reservation is made.
- **Held and settled both count.** \`usedProtons\` includes an admitted call's remaining ceiling and a
  completed call's actual charge. A turn's funding quote is not spend and is not counted.
- **Nothing is stored.** The refusal is re-evaluated on every admission, so raising the cap admits the
  next call and lowering it below spend refuses the next one. This differs from a permanent
  \`budget_exhausted\` denial.
- **The day is the retry boundary.** The refusal clears at 00:00 \`Asia/Ho_Chi_Minh\` of the next day, or
  earlier if the cap is raised. No duration is carried.
- **Routines skip, they do not fail.** A refused occurrence records \`skipReason: daily_cap\`, posts one
  summary line and is never dispatched.
- **Never \`couldnt_confirm\`.** The refusal is terminal for the message; the controller maps it before its
  funding and dispatch branches.

## Wire mapping (A14)

The cloud controller envelope is \`{"error":"matrix_403","details":{"reason":"daily_cap_exhausted","cap":{…},"spend":{…}}}\`.
The Mac owner-managed edge uses \`{"error":"daily_cap_exhausted","retryable":false,"details":{…}}\`.
\`details\` is this message without \`state\`. The sandbox provider error code is
\`atum_daily_cap_exhausted\`. Existing consumers of \`{error,details.reason}\` keep working.

## Relation to model-choice/1.3

model-choice/1.3's \`daily_cap.dailyProtons\` allows 0 because it is the stored setting and 0 means
uncapped. This pack's \`model_daily_cap.dailyProtons\` starts at 1 because a refusal must name an
enforceable cap. The two shapes are deliberately not the same type; a cap-0 snapshot can never become a
refusal fixture. The default, warning percentage, time zone and counted-spend value are quoted from
model-choice/1.3 and change only with a new pack version.

## Conformance

Every \`accept\` fixture is a valid refusal or vector; every \`reject\` fixture names the violation category
its \`contract.json\` entry records. The two pack checkers prove only that the pack is self-consistent; a
provider or consumer proves the wire in its own tests.
`;
}
