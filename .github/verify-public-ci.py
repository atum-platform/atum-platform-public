"""Regression checks for the public workflow. Run from the repository root with PyYAML."""
import json
import re
import sys
from pathlib import Path

import yaml


def require(condition, message):
    if not condition:
        raise SystemExit(f"Invalid public CI: {message}")


workflows = Path(".github/workflows")
require({p.name for p in workflows.iterdir()} == {"ci.yml"}, "unexpected workflow")
source = (workflows / "ci.yml").read_text()
# Keep Actions keys like 'on' as strings.
ci = yaml.load(source, Loader=yaml.BaseLoader)
require(ci["on"] == {
    "pull_request": {"types": ["opened", "synchronize", "reopened", "ready_for_review", "converted_to_draft"]},
    "push": {"branches": ["main", "release/**"]},
    "workflow_dispatch": "",
}, "event coverage")
require(ci["permissions"] == {"contents": "read"}, "token permissions")
require(ci["concurrency"] == {
    "group": "${{ github.workflow }}-${{ github.event_name == 'push' && format('{0}-{1}', github.ref, github.sha) || github.event.pull_request.number || github.ref }}",
    "cancel-in-progress": "${{ github.event_name == 'pull_request' }}",
}, "PR cancellation or push identity")

jobs = ci["jobs"]
require(set(jobs) == {"changes", "quality", "commerce", "gateway", "gateway-arm64", "integration"}, "job inventory")
public = "github.event.repository.visibility == 'public'"
ready = public + " && (github.event_name != 'pull_request' || !github.event.pull_request.draft)"
sdk_steps = []
for name, job in jobs.items():
    condition = public if name == "quality" else ready
    if name not in ("quality", "changes"):
        require(job["needs"] == ["changes"], f"{name} dependencies")
        condition = "!cancelled() && " + ready
        if name != "integration":
            output = "commerce" if name == "commerce" else "gateway"
            condition += f" && (needs.changes.result != 'success' || needs.changes.outputs.{output} != 'false')"
    require(job["if"] == condition, f"{name} event coverage")
    require(job["runs-on"] == ("ubuntu-24.04-arm" if name == "gateway-arm64" else "ubuntu-24.04"), f"{name} runner")
    require(not {"permissions", "environment", "continue-on-error"} & job.keys(), f"{name} overrides")
    for step in job["steps"]:
        require("continue-on-error" not in step, f"{name} failure handling")
        action = step.get("uses")
        if not action or action == "./.github/actions/isolate-docker":
            continue
        require(re.fullmatch(r"(actions/checkout|actions/setup-node|actions/setup-python|oven-sh/setup-bun)@[0-9a-f]{40}", action),
                f"{name} unapproved action or floating revision")
        options = step["with"]
        if "repository" in options:
            require(name == "quality" and action == "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"
                    and set(options) == {"repository", "ref", "path", "persist-credentials",
                                         "sparse-checkout-cone-mode", "sparse-checkout"}
                    and options["repository"] == "atum-platform/atum-desktop"
                    and options["ref"] == "9214d3dbaf500fc5cf0a7f1fd8ade55a76fafae7"
                    and options["path"] == ".matrix-sdk" and options["persist-credentials"] == "false"
                    and options["sparse-checkout-cone-mode"] == "false"
                    and options["sparse-checkout"].splitlines() == [
                        "/apps/desktop/src/matrix/", "/apps/desktop/shared/", "/packages/atum-kit/pet/pet.ts",
                        "/packages/device-protocol/", "/packages/app-bot-audience.ts",
                        "/packages/model-client/src/google-path.ts",
                    ], "unexpected secondary checkout")
            sdk_steps.append(step)
            continue
        require(not {"cache", "token", "repository", "ref"} & options.keys(), f"{name} action inputs")
        if action.startswith("actions/checkout@"):
            require(options["persist-credentials"] == "false", f"{name} checkout credentials")
        elif action.startswith("actions/setup-node@"):
            require(options["package-manager-cache"] == "false", f"{name} package cache")
        elif action.startswith("oven-sh/setup-bun@"):
            require(options["no-cache"] == "true", f"{name} Bun cache")

require(len(sdk_steps) == 1 and "if" not in sdk_steps[0], "missing pinned Desktop SDK")
require(any(step.get("working-directory") == "packages/matrix-bridge" and "if" not in step
            and "node --test test/assembly.test.mjs" in step.get("run", "")
            and "test ! -e dist/engine-host.mjs" in step.get("run", "")
            and "test ! -e dist/owner-proof.mjs" in step.get("run", "")
            for step in jobs["quality"]["steps"]), "missing Matrix assembly checks")
for job, check in (("quality", "portable"), ("integration", "integration")):
    require(jobs[job]["name"] == "${{ github.event_name == 'pull_request' && !github.event.pull_request.draft && "
            + f"'verify / {check}' || 'advisory / {check}'" + " }}", f"{job} check name")
require("python3 .github/verify-public-ci.py" in source and "sha256sum --check .github/reviewed-files.sha256" in source,
        "workflow or reviewed file verification missing")
require(not re.search(r"\b(?:secrets|vars)\s*[.\[]|github\.token\b", source, re.I), "unexpected credential or variable")

# Recursive --if-present commands and the pgTAP glob can succeed on a partial export.
workspace = yaml.safe_load(Path("pnpm-workspace.yaml").read_text())
require({"apps/*", "packages/*"} <= set(workspace["packages"]), "workspace discovery")
for path in (
    "apps/execution-request-authority", "apps/shell", "packages/app-protocol", "packages/drive-brain",
    "packages/local-brain", "packages/matrix-bridge", "packages/protocol", "packages/specialist-protocol", "packages/store-contract",
    "packages/troly-lite",
):
    scripts = json.loads((Path(path) / "package.json").read_text())["scripts"]
    checks = {"test"} if path.endswith("-brain") else {"test", "build", "typecheck"}
    if path == "packages/matrix-bridge":
        checks = {"test", "assemble", "typecheck"}
    require(checks <= scripts.keys(), f"{path} scripts")
require(len(list(Path("supabase/tests").glob("*.sql"))) >= 577, "incomplete database test suite")
require(len(list(Path("catalog/store").glob("hub-*.yaml"))) >= 37, "incomplete free Hub catalogue")
require("catalog/store" in jobs["changes"]["steps"][-1]["run"], "catalogue changes must run commerce")

# Advance alongside the reviewed migration ceiling in the release controls.
versions = [p.name[:4] for p in Path("supabase/migrations").glob("[0-9][0-9][0-9][0-9]_*.sql")]
require(max(versions, default=None) == "0688", "migration ceiling needs review")

# The original full-pack pins stay immutable. Check the bytes available here
# independently, including each pin itself, without regenerating any pack.
sys.path.insert(0, str(Path("spec/_tools").resolve()))
from contract_pack import pack_digest

for name, expected in {
    "agent-conversation": "f14771d6c38a81fd03517ee16f5b463a697d74d85b07394b057d34053d69b04b",
    "agent-turns": "630a22883b2c0472611010bfd733bbbec427a7abd6606e8bcd6b12dab8727b95",
    "mobile-purchases": "f991880402304040e312edc0aea3215669a18707dadacbbe86322a15758c916a",
}.items():
    root = Path("spec", name, "v1")
    files = ["PINNED-SHA256", "contract.json"]
    files.extend(p.relative_to(root).as_posix() for p in (root / "fixtures").rglob("*") if p.is_file())
    require(pack_digest(root, sorted(files)) == expected, f"{root} public files changed")
    print(f"{root}: verified {len(files)} public files. Full-pack verification is separate.")
print("Public CI policy OK")
