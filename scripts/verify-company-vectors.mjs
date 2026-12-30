import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const require = (condition, message) => { if (!condition) throw new Error(message); };

const SUITES = {
  board: {
    banner: "COMPANY_BOARD_VECTORS_OK",
    vectors: [
      ["spec/company-board/v1/fixtures/mutation-done.event.json", "3ad5d240c8bd0a53fe5ba0eb3b4c7824cf32fc61c25191bba0124c995e12fbd3"],
      ["spec/company-board/v1/fixtures/reminder-eligibility.vectors.json", "f0ddd2acb07f80bf44bd7117739717e6f0b7a4bfac6b92948faf03fceca02091"],
    ],
    verify([done, eligibility]) {
      require(done.origin === "cos" && done.completionAuthority?.signal?.kind === "matrix_event",
        "Done must retain an exact human completion signal even when CoS applies it");
      const eligible = ({ accepted, status, archived, hasDue }) => accepted && status !== "done" && !archived && hasDue;
      for (const vector of eligibility.vectors) require(eligible(vector) === vector.eligible, vector.name);
    },
  },
  "board-v11": {
    banner: "COMPANY_BOARD_V11_VECTORS_OK",
    vectors: [
      ["spec/company-board/v1.1/fixtures/reminder-work.response.json", "760a9f57cf05be860c1ef22006bc3b5c812af7432dcbf9400f65f07e0739e94f"],
      ["spec/company-board/v1.1/fixtures/reminder-commit.request.json", "6ddc9e7edbcc965416e4436215c06e03465a7d2a043ff79055da31470c555138"],
    ],
    verify([page, commit]) {
      for (const item of page.items) {
        require(item.claim.holderId && /^[A-Za-z0-9_-]{32,512}$/.test(item.claim.leaseToken), "claim shape");
        require(item.recipients.length === item.recipientMemberRefs.length, "one fact per recipient");
        require(item.recipients.every(fact => item.recipientMemberRefs.includes(fact.memberRef)), "recipient identity");
        require(item.recipients.every(fact => fact.preferenceSource === "company_default"), "default facts are labelled");
        require(typeof item.timeZone === "string" && item.timeZone.length >= 3, "card time zone");
      }
      require(Number.isFinite(Date.parse(page.items[0].claim.leaseExpiresAt)), "claim expiry is a timestamp");
      require(commit.claimToken === page.items[0].claim.leaseToken, "commit presents the work claim");
      require(commit.claimGeneration >= 1, "commit presents a claim generation");
    },
  },
  "project-brain-v4": {
    banner: "COMPANY_PROJECT_BRAIN_V4_VECTORS_OK",
    vectors: [
      ["spec/company-project-brain/v4/fixtures/brain-live.response.json", "0748f1a60bfe15100a7a45d359db3a683aa5a3c18ffee6ec47c0e875006f312a"],
      ["spec/company-project-brain/v4/fixtures/summary-commit.request.json", "48765631de6778f402edfe1e7c43d0f3360859ed047deeb124c9126d86e6cdff"],
    ],
    verify([brain, commit]) {
      const brief = brain.brief;
      require(!Object.hasOwn(brief, "commitments"), "v4 cannot contain a second commitment ledger");
      require(brief.tasks.accepted.every(task => task.accepted && task.status !== "suggested"), "accepted task projection drift");
      require(brief.tasks.suggested.every(task => !task.accepted && task.status === "suggested"), "Suggested projection drift");
      require(commit.boardRevision === brief.freshness.boardRevision, "board revision mismatch");
    },
  },
  "project-brain-v41": {
    banner: "COMPANY_PROJECT_BRAIN_V41_VECTORS_OK",
    vectors: [
      ["spec/company-project-brain/v4.1/fixtures/snapshot.response.json", "504cdde14824f4756b621782359b6337a8afcfd640ab36b33af23c4cbcd681c9"],
      ["spec/company-project-brain/v4.1/fixtures/checkpoint.response.json", "b926ec090cc8a4145e4fd12dfba73b29b83e640ad00d14b6330b8d0c40e41207"],
    ],
    verify([snapshot, checkpoint]) {
      require(snapshot.displayName.length >= 1 && snapshot.displayName.length <= 120, "display name bound");
      require(snapshot.acceptedTasks.every(task => task.accepted && task.status !== "suggested"), "accepted drift");
      require(snapshot.suggestedTasks.every(task => !task.accepted && task.status === "suggested"), "Suggested drift");
      require(/^[0-9a-f]{64}$/.test(snapshot.cardRevisionDigest), "card digest shape");
      require(checkpoint.state === "caught_up", "checkpoint state");
      require(checkpoint.factsStreamPosition >= checkpoint.observedStreamPosition, "checkpoint caught up");
      require(Date.parse(checkpoint.checkpointValidUntil) > Date.parse(checkpoint.observedAt), "checkpoint validity");
      require(Date.parse(checkpoint.checkpointValidUntil) - Date.parse(checkpoint.observedAt) <= 5 * 60_000,
        "checkpoint is at most five minutes ahead");
    },
  },
  "ai-release-b": {
    banner: "COMPANY_AI_VECTORS_OK",
    vectors: [
      ["spec/company-ai/v1/fixtures/assignment-work.response.json", "e1495bfbe6c551d2fbe27a900323a557bc41e07a1823ac783afa49ae81723ab1"],
      ["spec/company-funding/v2/fixtures/gateway-grant.response.json", "2800188722f5fb07c7d364e8fd831a5fe90cf305152123d934849c3ec7a80593"],
    ],
    verify([assignment, grant]) {
      const binding = assignment.items[0];
      require(binding.owner?.kind === "company" && typeof binding.owner.companyId === "string",
        "assignment: explicit company owner branch required");
      require(!Object.hasOwn(binding, "ownerUserId") && !Object.hasOwn(binding.owner, "ownerUserId"),
        "assignment: personal owner fields forbidden");
      require(grant.grantProfile === "atum.company-ai/1" && grant.funding === "company_wallet",
        "grant: Company AI profile and funding discriminator required");
      require(grant.owner?.kind === "company" && grant.payer?.kind === "company_wallet"
        && grant.owner.companyId === grant.payer.companyId && grant.owner.companyId === grant.scope?.companyId,
      "grant: company owner, payer and scope must match");
      require(Array.isArray(grant.tools) && grant.tools.length === 0,
        "grant: Company AI answer profile has no model tools");
      require(!Object.hasOwn(grant, "ownerUserId") && !Object.hasOwn(grant, "trial"),
        "grant: personal authority fields forbidden");
    },
  },
};

const requested = process.argv.slice(2);
const names = requested.length > 0 ? requested : Object.keys(SUITES);
for (const name of names) {
  const suite = SUITES[name];
  require(Boolean(suite), `unknown company vector suite: ${name} (expected one of: ${Object.keys(SUITES).join(", ")})`);
  const loaded = suite.vectors.map(([relative, expected]) => {
    const raw = readFileSync(path.join(root, relative));
    require(createHash("sha256").update(raw).digest("hex") === expected, `${relative}: byte digest drift`);
    const text = raw.toString("utf8");
    const value = JSON.parse(text);
    require(`${JSON.stringify(value)}\n` === text, `${relative}: not compact exact JSON`);
    return value;
  });
  suite.verify(loaded);
  process.stdout.write(`${suite.banner} vectors=${suite.vectors.length}\n`);
}
