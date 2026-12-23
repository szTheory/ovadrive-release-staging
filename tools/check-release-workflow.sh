#!/bin/sh
# Lint the unattended release train's workflow shape without GitHub access.
#
# Usage: check-release-workflow.sh [ROOT]
#
# ROOT defaults to `.` so a witness can lint a scratch copy. The rules are
# separate and typed: the first violation prints a stable
# `release-workflow=<rule>` on stderr and exits 1. It reads release.yml and the
# two called workflows, and it asserts only the wave-1 surface (the trigger,
# the resolver, the re-gate legs and their SHA verification). The publish and
# promote jobs do not exist yet and are not asserted here.
set -eu

ROOT=${1:-.}
python3 -I - "$ROOT" <<'PY'
import re
import sys

root = sys.argv[1]
workflows = root + "/.github/workflows"
release_path = workflows + "/release.yml"


def fail(rule):
    sys.stderr.write("release-workflow=%s\n" % rule)
    sys.exit(1)


def load(path, rule):
    try:
        with open(path) as handle:
            return handle.read()
    except OSError:
        fail(rule)


def split_jobs(text):
    lines = text.splitlines()
    try:
        start = lines.index("jobs:")
    except ValueError:
        fail("missing-jobs")
    jobs = {}
    name = None
    buf = []
    for line in lines[start + 1:]:
        match = re.match(r"^  ([A-Za-z_][A-Za-z0-9_-]*):\s*$", line)
        if match:
            if name is not None:
                jobs[name] = "\n".join(buf)
            name = match.group(1)
            buf = []
        elif name is not None:
            buf.append(line)
    if name is not None:
        jobs[name] = "\n".join(buf)
    return jobs


def job_outputs(job):
    """The job's `outputs:` lines, joined."""
    lines = job.splitlines()
    out = []
    collecting = False
    for line in lines:
        if re.match(r"^    outputs:\s*$", line):
            collecting = True
            continue
        if collecting:
            if re.match(r"^    [A-Za-z_]", line):
                break
            out.append(line)
    return "\n".join(out)


release = load(release_path, "missing-workflow")

# --- The trigger is a completed `Release please` run on main, or a dispatch.
if not re.search(r"^  workflow_run:\s*$", release, re.M):
    fail("trigger-workflow-run")
if 'workflows: ["Release please"]' not in release:
    fail("trigger-workflow-run")
if "types: [completed]" not in release:
    fail("trigger-workflow-run")
if "branches: [main]" not in release:
    fail("trigger-workflow-run")

dispatch = re.search(
    r"^  workflow_dispatch:\n(.*?)(?=^  [A-Za-z_]+:|\Z)", release, re.M | re.S
)
if not dispatch:
    fail("trigger-dispatch")
inputs = {}
for match in re.finditer(
    r"^      ([A-Za-z_][A-Za-z0-9_-]*):\n((?:        .*\n)*)", dispatch.group(1), re.M
):
    inputs[match.group(1)] = match.group(2)
for name in ("tag", "sha", "release_id"):
    body = inputs.get(name)
    if body is None or "type: string" not in body or "required: true" not in body:
        fail("trigger-dispatch")
dry = inputs.get("dry_run")
if dry is None or "type: boolean" not in dry or "default: true" not in dry:
    fail("trigger-dispatch")

# --- Concurrency serializes runs; a second merge waits, never cancels.
concurrency = re.search(
    r"^concurrency:\n(.*?)(?=^\S|\Z)", release, re.M | re.S
)
if not concurrency:
    fail("concurrency")
if "group: release-${{ github.ref }}" not in concurrency.group(1):
    fail("concurrency")
if "cancel-in-progress: false" not in concurrency.group(1):
    fail("concurrency")

# --- Workflow-level permissions are read-only; only publish/promote (25-03)
# may add contents: write, and those jobs do not exist yet.
permissions = re.search(r"^permissions:\n(.*?)(?=^\S|\Z)", release, re.M | re.S)
if not permissions:
    fail("permissions")
permissions_body = permissions.group(1)
if "contents: read" not in permissions_body:
    fail("permissions")
if "actions: read" not in permissions_body:
    fail("permissions")
if ": write" in permissions_body:
    fail("permissions")

# --- continue-on-error never appears on the release path.
if re.search(r"^\s*continue-on-error:\s*true\s*$", release, re.M):
    fail("continue-on-error")

# --- Every job has a measured timeout. A reusable-workflow caller cannot carry
# timeout-minutes, so the called workflow's own jobs are checked instead.
jobs = split_jobs(release)
for name, job in jobs.items():
    if re.search(r"^    uses:", job, re.M):
        continue
    if not re.search(r"^    timeout-minutes:\s*[0-9]+\s*$", job, re.M):
        fail("timeout")

# --- Every action is a local reusable workflow or a reviewed 40-hex pin.
for match in re.finditer(r"^\s*-?\s*uses:\s*(\S+)", release, re.M):
    value = match.group(1)
    if value.startswith("./.github/workflows/"):
        continue
    pinned = value.rsplit("@", 1)[-1]
    if re.match(r"^[0-9a-f]{40}$", pinned):
        continue
    fail("uses-pin")

# --- Every local reusable-workflow call passes an explicit `ref`.
for name, job in jobs.items():
    if not re.search(r"^    uses:\s*\./\.github/workflows/", job, re.M):
        continue
    if not re.search(r"^\s+ref:\s*\S", job, re.M):
        fail("ref-argument")

# --- Every job that checks out the release SHA asserts its HEAD.
def asserts_head(job):
    return "git rev-parse HEAD" in job


for path, rule in (
    (release_path, "sha-assertion"),
    (workflows + "/platforms.yml", "sha-assertion"),
    (workflows + "/retroarch.yml", "sha-assertion"),
):
    text = load(path, rule)
    for name, job in split_jobs(text).items():
        # A reusable-workflow caller checks out nothing itself; the assertion
        # lives in the called workflow, whose own job is checked here too.
        if re.search(r"^    uses:", job, re.M):
            continue
        checks_out_release = re.search(
            r"ref:\s*\$\{\{\s*(needs\.resolve\.outputs\.sha|inputs\.ref)", job
        )
        if checks_out_release and not asserts_head(job):
            fail("sha-assertion")
        # Windows defaults `run:` to PowerShell, where `actual=$(...)` is a parse
        # error. A job that can run on Windows must declare bash on the assertion
        # step itself -- the gate step's own `shell: bash` must not mask it.
        if checks_out_release and "windows" in job.lower():
            assert_steps = [
                s for s in re.split(r"^      - ", job, flags=re.M)
                if "git rev-parse HEAD" in s
            ]
            if not assert_steps or not all("shell: bash" in s for s in assert_steps):
                fail("sha-assertion-shell")

# --- The resolver is the only place that decides `proceed`: every job except
# the resolver itself runs only when it resolved proceed=true. The published
# capture is gated on the publish digest instead, because a dry run publishes
# nothing to capture.
for name, job in jobs.items():
    if name in ("resolve", "verify-published"):
        continue
    if "needs.resolve.outputs.proceed" not in job:
        fail("resolver-proceed")

# --- The archive is attested by one pinned action, and only the linux job may
# hold the two attestation permissions. The publish path's verifier call is
# added to this lint in 25-03, when the publish job exists.
ATTEST_PIN = (
    "actions/attest-build-provenance@"
    "4d101475d8b20a2381f78447822ac1eab6504dd8"
)


def job_permissions(job):
    """The job's `permissions:` entries, stripped, in file order."""
    lines = job.splitlines()
    entries = []
    collecting = False
    for line in lines:
        if re.match(r"^    permissions:\s*$", line):
            collecting = True
            continue
        if collecting:
            if re.match(r"^    [A-Za-z_]", line):
                break
            entries.append(line.strip())
    return entries


linux = jobs.get("linux")
if linux is None:
    fail("attest-job")
if ATTEST_PIN not in linux:
    fail("attest-pin")
if not re.search(
    r"^\s+subject-path:\s*dist/preview-a/\*\.tar\.gz\s*$", linux, re.M
):
    fail("attest-subject")
linux_permissions = job_permissions(linux)
for needed in ("contents: read", "id-token: write", "attestations: write"):
    if needed not in linux_permissions:
        fail("attest-permissions")
if set(linux_permissions) - {
    "contents: read",
    "id-token: write",
    "attestations: write",
}:
    fail("attest-permissions")
for name, job in jobs.items():
    if name == "linux":
        continue
    other = job_permissions(job)
    if "id-token: write" in other or "attestations: write" in other:
        fail("attest-other-job")

# --- The publish chain: the draft is moved only after every re-gate leg
# verified, the published bytes are captured before promotion, and promotion is
# unreachable until the capture passes.
publish = jobs.get("publish")
if publish is None:
    fail("publish-needs")
publish_needs = re.search(r"^    needs:\s*(.+)$", publish, re.M)
if not publish_needs:
    fail("publish-needs")
needs_body = publish_needs.group(1)
if "resolve" not in needs_body or "verify-legs" not in needs_body:
    fail("publish-needs")

verify_published = jobs.get("verify-published")
if verify_published is None:
    fail("verify-published-capture")
if not re.search(
    r"^    uses:\s*\./\.github/workflows/retroarch\.yml\s*$",
    verify_published,
    re.M,
):
    fail("verify-published-capture")
if not re.search(r"^\s+artifact:\s*published-release\s*$", verify_published, re.M):
    fail("verify-published-capture")
if not re.search(
    r"^\s+ref:\s*\$\{\{\s*needs\.resolve\.outputs\.sha\s*\}\}\s*$",
    verify_published,
    re.M,
):
    fail("verify-published-capture")

promote = jobs.get("promote")
if promote is None:
    fail("promote-needs")
promote_needs = re.search(r"^    needs:\s*(.+)$", promote, re.M)
if not promote_needs or "verify-published" not in promote_needs.group(1):
    fail("promote-needs")

# --- The publish and promote jobs adopt the release environment, and only they
# may hold contents: write -- except resolve, which needs push access to read a
# draft release, a scope GitHub does not expose read-only.
for name in ("publish", "promote"):
    job = jobs.get(name)
    if not re.search(r"^    environment:\s*release\s*$", job, re.M):
        fail("publish-environment")
for name, job in jobs.items():
    if "contents: write" in job_permissions(job) and name not in (
        "resolve",
        "publish",
        "promote",
    ):
        fail("contents-write")
for name in ("publish", "promote"):
    if "contents: write" not in job_permissions(jobs.get(name)):
        fail("contents-write")

# --- A dry run cannot promote.
if not re.search(r"^\s+if:.*dry_run\s*!=\s*'true'", promote, re.M):
    fail("promote-dry-run")

# --- The publish path re-downloads and verifies the bytes with the attestation
# before it reports the digest, and it never creates a release or clobbers an
# asset.
script_path = root + "/tools/publish-release.sh"
script = load(script_path, "publish-attestation")
attest_at = script.find("verify-attestation.sh")
verified_at = script.find("publish=verified digest")
if attest_at < 0 or verified_at < 0 or attest_at > verified_at:
    fail("publish-attestation")
if re.search(r"release\s+create", script) or "--clobber" in script:
    fail("publish-no-create")

# --- A non-dry-run publish that reports no verified digest fails closed, so an
# empty archive_digest cannot silently skip the capture and the promotion.
if "publish=missing-digest" not in publish:
    fail("publish-missing-digest")
if not re.search(r'\[ -z "\$digest" \]', publish):
    fail("publish-missing-digest")
# The guard has to STOP the job, not merely report. An empty-digest branch that
# prints the token but omits `exit 1` would pass the two checks above while the
# step carried on green -- the silent-skip failure this guard exists to prevent.
guard_at = publish.find('[ -z "$digest" ]')
if guard_at < 0 or "exit 1" not in publish[guard_at:guard_at + 200]:
    fail("publish-missing-digest-exit")

# --- Both write jobs read the attestation they verify with.
for name in ("publish", "promote"):
    if "attestations: read" not in job_permissions(jobs.get(name)):
        fail("publish-attestation-read")

sys.exit(0)
PY
