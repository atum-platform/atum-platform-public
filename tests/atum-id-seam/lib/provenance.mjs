import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, realpathSync, statSync } from "node:fs";
import { isAbsolute, join, resolve } from "node:path";

const SHA40_RE = /^[0-9a-f]{40}$/;
const REQUIRED_SPEC_FILES = ["README.md", "contract.json", "vectors.json", "PINNED-SHA256"];
const REQUIRED_PG_BINS = ["initdb", "pg_ctl", "psql"];

function sha256Buffer(buf) {
  return createHash("sha256").update(buf).digest("hex");
}

function execStrict(bin, args, options = {}) {
  return execFileSync(bin, args, {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
    ...options,
  }).trim();
}

export function discoverPostgres17BinDir() {
  const candidates = [];
  if (process.env.POSTGRES17_BIN) candidates.push(process.env.POSTGRES17_BIN);
  if (process.platform === "darwin") {
    candidates.push("/opt/homebrew/opt/postgresql@17/bin", "/usr/local/opt/postgresql@17/bin");
  }
  candidates.push("/usr/lib/postgresql/17/bin", "/Library/PostgreSQL/17/bin", "");

  for (const dir of candidates) {
    const binPath = (name) => (dir ? join(dir, name) : name);
    try {
      const versionOut = execStrict(binPath("initdb"), ["--version"]);
      if (!/\b17\.\d+/.test(versionOut)) continue;
      for (const tool of REQUIRED_PG_BINS) {
        execStrict(binPath(tool), ["--version"]);
      }
      return {
        binDir: dir || null,
        version: versionOut,
        bin: binPath,
      };
    } catch {
      // Try next candidate
    }
  }
  throw new Error(
    "PROVENANCE_FAILED: PostgreSQL 17.x binaries (initdb, pg_ctl, psql) not found. " +
      "Set POSTGRES17_BIN or install postgresql@17.",
  );
}

export function parseCliArgs(argv) {
  let moonRepo = null;
  let moonSha = null;
  let jsonOut = null;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--") continue;
    if (arg === "--moon-repo") {
      moonRepo = argv[++i] ?? null;
    } else if (arg.startsWith("--moon-repo=")) {
      moonRepo = arg.slice("--moon-repo=".length);
    } else if (arg === "--moon-sha") {
      moonSha = argv[++i] ?? null;
    } else if (arg.startsWith("--moon-sha=")) {
      moonSha = arg.slice("--moon-sha=".length);
    } else if (arg === "--json-out") {
      jsonOut = argv[++i] ?? null;
    } else if (arg.startsWith("--json-out=")) {
      jsonOut = arg.slice("--json-out=".length);
    } else {
      throw new Error(`PROVENANCE_FAILED: Unknown argument '${arg}'`);
    }
  }

  if (!moonRepo || !isAbsolute(moonRepo)) {
    throw new Error(
      "PROVENANCE_FAILED: --moon-repo <absolute-path> is required and must be an absolute path.",
    );
  }
  if (!moonSha || !SHA40_RE.test(moonSha)) {
    throw new Error(
      "PROVENANCE_FAILED: --moon-sha <full-40-char-sha> is required (40 lowercase hex chars).",
    );
  }
  if (jsonOut !== null && !jsonOut.trim()) {
    throw new Error("PROVENANCE_FAILED: --json-out must be a non-empty path when supplied.");
  }

  return {
    moonRepo: resolve(moonRepo),
    moonSha,
    jsonOut: jsonOut ? resolve(jsonOut) : null,
  };
}

export function verifyProvenance({ platformRoot, moonRepo, moonSha }) {
  // 1. Validate Node 24+
  const nodeMajor = Number(process.versions.node.split(".")[0]);
  if (!Number.isInteger(nodeMajor) || nodeMajor < 24) {
    throw new Error(`PROVENANCE_FAILED: Node >=24 required, running ${process.version}`);
  }

  // 2. Validate PostgreSQL 17.x binaries
  const pg17 = discoverPostgres17BinDir();

  // 3. Validate Moon repo exists and exact HEAD SHA matches --moon-sha
  if (!existsSync(moonRepo) || !statSync(moonRepo).isDirectory()) {
    throw new Error(`PROVENANCE_FAILED: --moon-repo directory does not exist: ${moonRepo}`);
  }
  const actualMoonSha = execStrict("git", ["-C", moonRepo, "rev-parse", "HEAD"]);
  if (actualMoonSha !== moonSha) {
    throw new Error(
      `PROVENANCE_FAILED: Moon HEAD mismatch. Expected ${moonSha}, actual ${actualMoonSha}`,
    );
  }

  if (realpathSync(moonRepo) !== execStrict("git", ["-C", moonRepo, "rev-parse", "--show-toplevel"]) ||
      execStrict("git", ["--no-optional-locks", "-C", moonRepo, "status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none"])) {
    throw new Error("PROVENANCE_FAILED: expected a clean Moon worktree root");
  }

  // The evidence commit can include harness changes. Bind the exact staged
  // harness tree separately from the unchanged runtime source revision.
  const git = (...args) => execStrict("git", ["-C", platformRoot, ...args]);
  if (git("status", "--porcelain", "--untracked-files=all", "--", "apps/atum-id", "packages/protocol",
      "scripts/cloud-native-bootstrap.sql", "supabase/migrations", "spec/atum-id/v1", "pnpm-lock.yaml", "package.json") ||
      git("diff", "--name-only", "--", "tests/atum-id-seam") ||
      git("ls-files", "--others", "--exclude-standard", "tests/atum-id-seam")) {
    throw new Error("PROVENANCE_FAILED: dirty platform inputs or unstaged harness");
  }
  const harnessTree = git("write-tree", "--prefix=tests/atum-id-seam/");
  // 4. Record Platform SHA
  const platformSha = execStrict("git", ["-C", platformRoot, "rev-parse", "HEAD"]);

  // 6. Verify frozen spec/atum-id/v1 PINNED-SHA256 via `shasum -a 256 -c PINNED-SHA256`
  const platformSpecDir = join(platformRoot, "spec/atum-id/v1");
  const moonFixtureDir = join(moonRepo, "tests/fixtures/atum-id");

  const shasumOut = execStrict("shasum", ["-a", "256", "-c", "PINNED-SHA256"], {
    cwd: platformSpecDir,
  });
  const okLines = shasumOut
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.endsWith(": OK"));
  if (okLines.length !== 3) {
    throw new Error(
      `PROVENANCE_FAILED: Expected 3/3 OK from shasum -a 256 -c PINNED-SHA256, got:\n${shasumOut}`,
    );
  }

  // 7. Verify byte-for-byte parity between spec/atum-id/v1/* and <moon-repo>/tests/fixtures/atum-id/*
  const specFileDigests = {};
  for (const filename of REQUIRED_SPEC_FILES) {
    const platPath = join(platformSpecDir, filename);
    const moonPath = join(moonFixtureDir, filename);
    if (!existsSync(platPath)) {
      throw new Error(`PROVENANCE_FAILED: Missing platform spec file: ${platPath}`);
    }
    if (!existsSync(moonPath)) {
      throw new Error(`PROVENANCE_FAILED: Missing Moon fixture file: ${moonPath}`);
    }
    const platBytes = readFileSync(platPath);
    const moonBytes = readFileSync(moonPath);
    if (!platBytes.equals(moonBytes)) {
      throw new Error(
        `PROVENANCE_FAILED: Byte mismatch between ${platPath} and ${moonPath}`,
      );
    }
    specFileDigests[filename] = sha256Buffer(platBytes);
  }

  // Also verify shasum inside Moon fixture directory (read-only)
  const moonShasumOut = execStrict("shasum", ["-a", "256", "-c", "PINNED-SHA256"], {
    cwd: moonFixtureDir,
  });
  const moonOkLines = moonShasumOut
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.endsWith(": OK"));
  if (moonOkLines.length !== 3) {
    throw new Error(
      `PROVENANCE_FAILED: Moon fixture PINNED-SHA256 check failed:\n${moonShasumOut}`,
    );
  }

  return {
    platformSha,
    harnessTree,
    moonSha: actualMoonSha,
    nodeVersion: process.version,
    pg17Version: pg17.version,
    pg17,
    specManifestSha256: specFileDigests["PINNED-SHA256"],
    specFileDigests,
    shasumCheckedCount: okLines.length,
  };
}
