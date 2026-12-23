#!/bin/sh
# Witness for the draft-by-id publish, re-download, verify and promote path.
#
# It needs no GitHub access: a stub `gh` records every call and answers release,
# asset-list, asset-download, upload, patch and attestation requests from fixture
# files. Every release write is asserted to address the release by numeric id,
# and every case prints one `pass <name>` line; the canonical gate records it.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"

publish=$root/tools/publish-release.sh
scratch=$(mktemp -d "${TMPDIR:-/tmp}/ovadrive-publish-train.XXXXXX")
trap 'rm -rf "$scratch"' EXIT HUP INT TERM

fail() {
    printf 'publish-train-witness: %s\n' "$1" >&2
    exit 1
}

pass() { printf 'pass %s\n' "$1"; }

archive=$(sh tools/archive-name.sh)
sha=0123456789abcdef0123456789abcdef01234567
# The version axis the publish script runs reads the real tree's VERSION,
# RELEASE-NOTES.md and CHANGELOG.md, so the witness tag must track VERSION
# rather than pin the version it happened to be written against.
tag="v$(sed -n '1p' VERSION)"

# A stand-in asset set with a matching checksum and evidence.
assets=$scratch/assets
mkdir -p "$assets"
printf 'authored stand-in archive\n' >"$assets/$archive"
if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum "$assets/$archive" | awk '{ print $1 }')
else
    digest=$(shasum -a 256 "$assets/$archive" | awk '{ print $1 }')
fi
printf '%s  %s\n' "$digest" "$archive" >"$assets/$archive.sha256"
printf 'Source revision: %s\nArchive SHA-256: %s\n' "$sha" "$digest" \
    >"$assets/$archive.evidence.txt"
notes=$scratch/notes.md
printf 'Authored release notes.\n' >"$notes"

# --- stub gh -------------------------------------------------------------
stub=$scratch/gh
cat >"$stub" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$STUB_LOG"
case $1 in
    attestation)
        case ${STUB_ATTEST:-ok} in
            ok) exit 0 ;;
            *) printf 'attestation failed\n' >&2; exit 1 ;;
        esac
        ;;
esac
[ "$1" = api ] || { printf 'stub gh: unexpected command\n' >&2; exit 2; }
shift
method=GET
if [ "${1:-}" = -X ]; then
    method=$2
    shift 2
fi
input=
while [ $# -gt 1 ]; do
    case $1 in
        -H) shift 2 ;;
        --input) input=$2; shift 2 ;;
        *) break ;;
    esac
done
path=${1:-}
case "$method $path" in
    "GET "*"/releases/assets/"*)
        cat "$STUB_DIR/assets/${path##*/}" ;;
    "GET "*"/releases/"*"/assets")
        if [ -f "$STUB_DIR/uploaded" ] && [ -f "$STUB_DIR/assets-after.json" ]; then
            cat "$STUB_DIR/assets-after.json"
        else
            cat "$STUB_DIR/assets.json"
        fi ;;
    "GET "*"/releases/"*)
        cat "$STUB_DIR/release.json" ;;
    "POST "*"/releases/"*"/assets?name="*)
        : >"$STUB_DIR/uploaded"
        printf '%s\n' '{"id":999}' ;;
    "PATCH "*"/releases/"*)
        cp "$input" "$STUB_DIR/patch.json" ;;
    *)
        printf 'stub gh: unexpected %s %s\n' "$method" "$path" >&2
        exit 2 ;;
esac
STUB
chmod +x "$stub"

# scenario NAME: a fresh stub directory with an empty call log.
scenario() {
    stub_dir=$scratch/stub-$1
    rm -rf "$stub_dir"
    mkdir -p "$stub_dir/assets"
    stub_log=$stub_dir/calls
    : >"$stub_log"
}

# populate_assets: the stand-in files under the stub's asset map, plus the
# populated list the stub returns once an upload has happened.
populate_assets() {
    cp "$assets/$archive" "$stub_dir/assets/101"
    cp "$assets/$archive.sha256" "$stub_dir/assets/102"
    cp "$assets/$archive.evidence.txt" "$stub_dir/assets/103"
    printf '%s\n' \
        "[{\"id\":101,\"name\":\"$archive\"},{\"id\":102,\"name\":\"$archive.sha256\"},{\"id\":103,\"name\":\"$archive.evidence.txt\"}]" \
        >"$stub_dir/assets-after.json"
}

write_release() { printf '%s\n' "$1" >"$stub_dir/release.json"; }
write_assets() { printf '%s\n' "$1" >"$stub_dir/assets.json"; }

# run_publish ACTION STATE DRY_RUN [ATTEST] [EXPECTED_DIGEST]
run_publish() {
    expected=${5:-$digest}
    run_status=0
    run_output=$(env ACTION="${1:-publish}" RELEASE_ID=11 \
        RELEASE_STATE="$2" TAG="$tag" GITHUB_SHA="$sha" DRY_RUN="$3" \
        GH="$stub" REPO=example.invalid/ovadrive STUB_DIR="$stub_dir" \
        STUB_LOG="$stub_log" STUB_ATTEST="${4:-ok}" \
        ASSET_DIR="$assets" NOTES_FILE="$notes" \
        EXPECTED_DIGEST="$expected" \
        sh "$publish" 2>&1) || run_status=$?
}

# token_sequence: map the recorded calls to action classes, one per line.
token_sequence() {
    while IFS= read -r line; do
        case $line in
            attestation*) printf 'attest\n' ;;
            *"-X POST"*) printf 'upload\n' ;;
            *"-X PATCH"*) printf 'patch\n' ;;
            *"/releases/assets/"*) printf 'download\n' ;;
            *"/releases/"*"/assets") printf 'asset-list\n' ;;
            *"/releases/"*) printf 'release-read\n' ;;
            *) printf 'other\n' ;;
        esac
    done <"$stub_log"
}

expect_sequence() {
    actual=$(token_sequence)
    [ "$actual" = "$1" ] ||
        fail "call order: got '$actual', want '$1' (log: $(cat "$stub_log"))"
}

# --- a draft is published by id, then re-downloaded and verified ----------
scenario draft
populate_assets
write_release "{\"draft\":true,\"prerelease\":false,\"tag_name\":\"$tag\",\"target_commitish\":\"$sha\"}"
write_assets '[]'
run_publish publish draft false
[ "$run_status" -eq 0 ] || fail "draft publish failed: $run_output"
printf '%s\n' "$run_output" | grep -qx "publish=verified digest=$digest" ||
    fail "draft publish did not print the verified digest: $run_output"
expect_sequence 'release-read
asset-list
upload
upload
upload
patch
asset-list
download
download
download
attest'
grep -q '"draft": false' "$stub_dir/patch.json" || fail "patch is not draft=false"
grep -q '"prerelease": true' "$stub_dir/patch.json" ||
    fail "patch is not prerelease=true"
grep -q '"make_latest": "false"' "$stub_dir/patch.json" ||
    fail "patch make_latest is not the string false"
grep -q "\"name\": \"Ovadrive $tag\"" "$stub_dir/patch.json" ||
    fail "patch name is not Ovadrive $tag"
grep -q 'Authored release notes.' "$stub_dir/patch.json" ||
    fail "patch body is not the notes file"
if grep -q -- 'release create\|release upload\|release edit\|--clobber' "$stub_log"; then
    fail "the draft publish used a create/upload/edit/clobber command"
fi
pass publish-train-draft

# --- a published prerelease re-run skips uploads and promotes ------------
scenario prerelease
populate_assets
write_release "{\"draft\":false,\"prerelease\":true,\"tag_name\":\"$tag\",\"target_commitish\":\"$sha\"}"
write_assets "$(cat "$stub_dir/assets-after.json")"
run_publish publish published-prerelease false
[ "$run_status" -eq 0 ] || fail "prerelease publish failed: $run_output"
printf '%s\n' "$run_output" | grep -qx "publish=verified digest=$digest" ||
    fail "prerelease publish did not verify: $run_output"
expect_sequence 'release-read
asset-list
download
download
download
attest'
if grep -q -- '-X POST\|-X PATCH' "$stub_log"; then
    fail "a published-prerelease re-run wrote"
fi
: >"$stub_log"
run_publish promote published-prerelease false
[ "$run_status" -eq 0 ] || fail "prerelease promote failed: $run_output"
printf '%s\n' "$run_output" | grep -qx 'publish=promoted' ||
    fail "prerelease promote did not promote: $run_output"
expect_sequence 'release-read
asset-list
download
download
download
attest
patch'
grep -q '"make_latest": "true"' "$stub_dir/patch.json" ||
    fail "promote make_latest is not the string true"
grep -q '"prerelease": false' "$stub_dir/patch.json" ||
    fail "promote does not clear prerelease"
if grep -q -- '-X POST' "$stub_log"; then
    fail "promote uploaded an asset"
fi
pass publish-train-prerelease

# --- a published latest re-run writes nothing ----------------------------
scenario latest
populate_assets
write_release "{\"draft\":false,\"prerelease\":false,\"tag_name\":\"$tag\",\"target_commitish\":\"$sha\"}"
write_assets "$(cat "$stub_dir/assets-after.json")"
run_publish publish published-latest false
[ "$run_status" -eq 0 ] || fail "latest re-run failed: $run_output"
printf '%s\n' "$run_output" | grep -qx 'publish=unchanged' ||
    fail "latest re-run did not print unchanged: $run_output"
expect_sequence 'release-read'
if grep -q -- '-X POST\|-X PATCH' "$stub_log"; then
    fail "a published-latest re-run wrote"
fi
pass publish-train-latest

# --- an existing asset with a different digest is refused before a write --
scenario asset-exists
populate_assets
printf 'different bytes\n' >"$stub_dir/assets/101"
write_release "{\"draft\":true,\"prerelease\":false,\"tag_name\":\"$tag\",\"target_commitish\":\"$sha\"}"
write_assets "[{\"id\":101,\"name\":\"$archive\"}]"
run_publish publish draft false
[ "$run_status" -eq 1 ] || fail "asset-exists did not refuse"
printf '%s\n' "$run_output" | grep -qx 'publish=asset-exists' ||
    fail "asset-exists refusal is not typed: $run_output"
expect_sequence 'release-read
asset-list
download'
if grep -q -- '-X POST\|-X PATCH' "$stub_log"; then
    fail "asset-exists wrote before refusing"
fi
pass publish-train-asset-exists

# --- a failed attestation refuses and no promote follows -----------------
scenario attestation-failed
populate_assets
write_release "{\"draft\":false,\"prerelease\":true,\"tag_name\":\"$tag\",\"target_commitish\":\"$sha\"}"
write_assets "$(cat "$stub_dir/assets-after.json")"
run_publish publish published-prerelease false fail
[ "$run_status" -eq 1 ] || fail "attestation failure did not refuse"
printf '%s\n' "$run_output" | grep -qx 'publish=attestation-failed' ||
    fail "attestation failure is not typed: $run_output"
if grep -q -- '-X PATCH' "$stub_log"; then
    fail "a failed attestation reached a promote call"
fi
pass publish-train-attestation-failed

# --- a changed digest at promote refuses and makes no write --------------
scenario digest-changed
populate_assets
write_release "{\"draft\":false,\"prerelease\":true,\"tag_name\":\"$tag\",\"target_commitish\":\"$sha\"}"
write_assets "$(cat "$stub_dir/assets-after.json")"
wrong=ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
run_publish promote published-prerelease false ok "$wrong"
[ "$run_status" -eq 1 ] || fail "digest-changed did not refuse"
printf '%s\n' "$run_output" | grep -qx 'publish=digest-changed' ||
    fail "digest-changed refusal is not typed: $run_output"
if grep -q -- '-X PATCH' "$stub_log"; then
    fail "a changed digest reached a promote write"
fi
pass publish-train-digest-changed

# --- a dry run reads and validates but writes nothing --------------------
scenario dry-run
populate_assets
write_release "{\"draft\":true,\"prerelease\":false,\"tag_name\":\"$tag\",\"target_commitish\":\"$sha\"}"
write_assets '[]'
run_publish publish draft true
[ "$run_status" -eq 0 ] || fail "dry run failed: $run_output"
printf '%s\n' "$run_output" | grep -qx 'publish=dry-run state=draft' ||
    fail "dry run did not print the state: $run_output"
expect_sequence 'release-read'
if grep -q -- '-X POST\|-X PATCH' "$stub_log"; then
    fail "a dry run wrote"
fi
pass publish-train-dry-run

# --- the script has no create or clobber path and addresses by id --------
if grep -Eq 'release[[:space:]]+create|--clobber' "$publish"; then
    fail "the publish script contains a release-create or clobber path"
fi
for needle in ACTION RELEASE_ID make_latest 'sha256sum -c' verify-attestation.sh; do
    grep -Fq "$needle" "$publish" || fail "the publish script lacks $needle"
done
grep -Fq '"false"' "$publish" || fail "the publish script lacks the string false"
grep -Fq '"true"' "$publish" || fail "the publish script lacks the string true"
# Release assets upload to the uploads host; the api.github.com path 404s, and
# the stub below matches any host, so only this assertion catches a regression.
grep -Fq 'https://uploads.github.com/repos/' "$publish" ||
    fail "the publish upload does not target the uploads host"
pass publish-train-upload-host
pass publish-train-no-create

# --- workflow lint planted controls -------------------------------------
# Each publish-chain rule is proven live: a scratch copy plants one defect and
# the lint must report exactly that rule. A rule that silently stopped firing
# would leave the control failing.
PYTHON=${PYTHON:-python3}
command -v "$PYTHON" >/dev/null 2>&1 || PYTHON=python
command -v "$PYTHON" >/dev/null 2>&1 || fail "python3 or python is required"
lint=$root/tools/check-release-workflow.sh

make_lint_tree() {
    lint_tree=$scratch/lint-$1
    rm -rf "$lint_tree"
    mkdir -p "$lint_tree/.github/workflows" "$lint_tree/tools"
    cp "$root/.github/workflows/release.yml" \
        "$lint_tree/.github/workflows/release.yml"
    cp "$root/.github/workflows/platforms.yml" \
        "$lint_tree/.github/workflows/platforms.yml"
    cp "$root/.github/workflows/retroarch.yml" \
        "$lint_tree/.github/workflows/retroarch.yml"
    cp "$root/tools/publish-release.sh" \
        "$lint_tree/tools/publish-release.sh"
    printf '%s' "$lint_tree"
}

mutate_publish() {
    "$PYTHON" -I - "$1" "$2" <<'PY'
import sys

tree, mode = sys.argv[1], sys.argv[2]
release = tree + "/.github/workflows/release.yml"
script = tree + "/tools/publish-release.sh"


def read(path):
    with open(path) as handle:
        return handle.read()


def write(path, text):
    with open(path, "w") as handle:
        handle.write(text)


def sub(path, old, new):
    text = read(path)
    if old not in text:
        raise SystemExit("missing: " + old)
    write(path, text.replace(old, new, 1))


if mode == "publish-needs":
    sub(release, "    needs: [resolve, verify-legs]\n", "    needs: [resolve]\n")
elif mode == "verify-published-capture":
    sub(release, "      artifact: published-release\n",
        "      artifact: release-preview\n")
elif mode == "promote-needs":
    sub(release, "    needs: [resolve, publish, verify-published]\n",
        "    needs: [resolve, publish]\n")
elif mode == "publish-environment":
    sub(release, "    environment: release\n", "")
elif mode == "contents-write":
    # Remove every contents: write, so the publish/promote requirement fails.
    # (Removing only the first would now hit resolve, which is allowed to hold
    # it for draft visibility, and the lint would correctly accept that tree.)
    text = read(release)
    if "      contents: write\n" not in text:
        raise SystemExit("missing: contents: write")
    write(release, text.replace("      contents: write\n", ""))
elif mode == "promote-dry-run":
    sub(release,
        "    if: needs.resolve.outputs.proceed == 'true' && "
        "needs.resolve.outputs.dry_run != 'true'\n",
        "    if: needs.resolve.outputs.proceed == 'true'\n")
elif mode == "publish-attestation":
    sub(script, "verify-attestation.sh", "verify_attestation")
elif mode == "publish-no-create":
    text = read(script)
    write(script, text.rstrip("\n") + "\n# release create\n")
elif mode == "publish-missing-digest":
    sub(release,
        '          if [ "$DRY_RUN" != true ] && [ -z "$digest" ]; then\n'
        "            printf 'publish=missing-digest\\n' >&2\n"
        "            exit 1\n"
        "          fi\n",
        "")
elif mode == "publish-missing-digest-exit":
    sub(release,
        '          if [ "$DRY_RUN" != true ] && [ -z "$digest" ]; then\n'
        "            printf 'publish=missing-digest\\n' >&2\n"
        "            exit 1\n"
        "          fi\n",
        '          if [ "$DRY_RUN" != true ] && [ -z "$digest" ]; then\n'
        "            printf 'publish=missing-digest\\n' >&2\n"
        "          fi\n")
elif mode == "publish-attestation-read":
    sub(release, "      attestations: read\n", "")
else:
    raise SystemExit("unknown mutation: " + mode)
PY
}

expect_lint_rule() {
    lint_status=0
    lint_out=$(sh "$lint" "$1" 2>&1) || lint_status=$?
    [ "$lint_status" -eq 1 ] ||
        fail "the lint accepted the $2 mutation"
    printf '%s\n' "$lint_out" | grep -qx "release-workflow=$2" ||
        fail "the lint did not report release-workflow=$2: $lint_out"
}

lint_clean=$(make_lint_tree clean)
if ! sh "$lint" "$lint_clean" >"$scratch/lint-clean.log" 2>&1; then
    cat "$scratch/lint-clean.log" >&2
    fail "the release workflow lint rejected a clean scratch tree"
fi
pass publish-train-lint-clean

for lint_rule in publish-needs verify-published-capture promote-needs \
    publish-environment contents-write promote-dry-run publish-attestation \
    publish-no-create publish-missing-digest publish-missing-digest-exit \
    publish-attestation-read; do
    lint_tree=$(make_lint_tree "$lint_rule")
    mutate_publish "$lint_tree" "$lint_rule"
    expect_lint_rule "$lint_tree" "$lint_rule"
    pass "publish-train-lint-$lint_rule"
done
