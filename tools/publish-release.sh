#!/bin/sh
# Publish or promote the release-please draft, addressed by its numeric id.
#
# Usage: publish-release.sh
#
# ACTION=publish (the default) validates the local asset set, moves the draft to
# a prerelease with make_latest="false", then re-downloads the published bytes by
# asset id and verifies the checksum, the evidence revision and the attestation.
# ACTION=promote re-verifies the published bytes, clears the prerelease and sets
# make_latest="true" only when the archive digest equals EXPECTED_DIGEST.
#
# Reads ACTION, RELEASE_ID, RELEASE_STATE (publish: draft, published-prerelease or
# published-latest), TAG, GITHUB_SHA, DRY_RUN, EXPECTED_DIGEST (promote), GH
# (default gh), REPO, NOTES_FILE and ASSET_DIR. Every release write is addressed
# by numeric id: there is no release-create path and no clobber flag. No token or
# path is printed.
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

refuse() {
    printf 'publish=%s\n' "$1"
    exit 1
}

action=${ACTION:-publish}
case $action in
    publish | promote) ;;
    *) refuse bad-action ;;
esac

gh=${GH:-gh}
repo=${REPO:-${GITHUB_REPOSITORY:-}}
[ -n "$repo" ] || refuse repo
release_id=${RELEASE_ID:-}
[ -n "$release_id" ] || refuse release-id
tag=${TAG:-}
[ -n "$tag" ] || refuse tag
sha=${GITHUB_SHA:-}
[ -n "$sha" ] || refuse sha
dry_run=${DRY_RUN:-false}
case $dry_run in
    true | false) ;;
    *) refuse bad-dry-run ;;
esac

python=python3
command -v "$python" >/dev/null 2>&1 || python=python

archive=$(sh "$script_dir/archive-name.sh") || refuse archive-name
checksum=$archive.sha256
evidence=$archive.evidence.txt

scratch=$(mktemp -d "${TMPDIR:-/tmp}/ovadrive-publish.XXXXXX")
cleanup() { rm -rf "$scratch"; }
trap cleanup EXIT HUP INT TERM

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{ print $1 }'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{ print $1 }'
    else
        "$python" -I -c \
            'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' \
            "$1"
    fi
}

# read_release: read the release by id and print draft, prerelease, tag and
# target commit as four TSV lines.
read_release() {
    "$gh" api "repos/$repo/releases/$release_id" >"$scratch/release.json" ||
        refuse release-read
    if ! "$python" -I - "$scratch/release.json" >"$scratch/release.tsv" <<'PY'
import json
import sys

try:
    with open(sys.argv[1]) as handle:
        data = json.load(handle)
except (OSError, ValueError):
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
print("true" if data.get("draft") else "false")
print("true" if data.get("prerelease") else "false")
print(data.get("tag_name") or "")
print(data.get("target_commitish") or "")
PY
    then
        refuse release-read
    fi
    live_draft=$(sed -n '1p' "$scratch/release.tsv")
    live_prerelease=$(sed -n '2p' "$scratch/release.tsv")
    live_tag=$(sed -n '3p' "$scratch/release.tsv")
    live_target=$(sed -n '4p' "$scratch/release.tsv")
}

list_assets() {
    "$gh" api "repos/$repo/releases/$release_id/assets" >"$scratch/assets.json" ||
        refuse asset-list
}

# asset_id NAME: the numeric id of the asset with that name, or empty.
asset_id() {
    "$python" -I - "$scratch/assets.json" "$1" <<'PY'
import json
import sys

try:
    with open(sys.argv[1]) as handle:
        data = json.load(handle)
except (OSError, ValueError):
    sys.exit(2)
if not isinstance(data, list):
    sys.exit(2)
for asset in data:
    if isinstance(asset, dict) and asset.get("name") == sys.argv[2]:
        print(asset.get("id", ""))
        break
PY
}

download_asset() {
    "$gh" api -H "Accept: application/octet-stream" \
        "repos/$repo/releases/assets/$1" >"$2" || refuse asset-download
}

upload_asset() {
    # Release assets upload to the uploads host, not api.github.com: the REST
    # assets endpoint there returns 404. gh sends the token for github.com
    # subdomains, so the same credential works.
    "$gh" api -X POST -H "Content-Type: application/octet-stream" \
        --input "$2" \
        "https://uploads.github.com/repos/$repo/releases/$release_id/assets?name=$1" >/dev/null ||
        refuse asset-upload
}

# validate_assets: the local three-file set must name the versioned archive and
# agree on the digest and the source revision before any release write.
validate_assets() {
    [ -n "${ASSET_DIR:-}" ] || refuse missing-asset-dir
    [ -s "$ASSET_DIR/$archive" ] || refuse missing-archive
    [ -s "$ASSET_DIR/$checksum" ] || refuse missing-checksum
    [ -s "$ASSET_DIR/$evidence" ] || refuse missing-evidence
    read -r digest named <"$ASSET_DIR/$checksum" || refuse bad-checksum-file
    [ "$named" = "$archive" ] || refuse checksum-names-other-file
    actual=$(sha256_file "$ASSET_DIR/$archive")
    [ "$actual" = "$digest" ] || refuse digest-mismatch
    grep -qx "Archive SHA-256: $digest" "$ASSET_DIR/$evidence" ||
        refuse evidence-digest-mismatch
    grep -qx "Source revision: $sha" "$ASSET_DIR/$evidence" ||
        refuse evidence-revision-mismatch
    notes=${NOTES_FILE:-RELEASE-NOTES.md}
    [ -f "$notes" ] && [ -s "$notes" ] || refuse missing-notes
    ROOT=$(CDPATH= cd -- "$script_dir/.." && pwd) \
        sh "$script_dir/check-version-axis.sh" --tag "$tag" --require-changelog ||
        exit 1
}

# download_verified: download the published archive, checksum and evidence by
# asset id into a fresh directory, then require the checksum, the evidence
# revision and the attestation before setting verified_digest. DOWNLOAD_DIR, when
# set, keeps the verified bytes so the workflow can upload them as the artifact
# the headless capture judges.
download_verified() {
    verify_dir=${DOWNLOAD_DIR:-$scratch/verify}
    mkdir -p "$verify_dir"
    list_assets
    for name in "$archive" "$checksum" "$evidence"; do
        id=$(asset_id "$name") || refuse asset-list
        [ -n "$id" ] || refuse missing-asset
        download_asset "$id" "$verify_dir/$name"
    done
    if command -v sha256sum >/dev/null 2>&1; then
        (cd "$verify_dir" && sha256sum -c "$checksum") >/dev/null ||
            refuse checksum-failed
    else
        (cd "$verify_dir" && shasum -a 256 -c "$checksum") >/dev/null ||
            refuse checksum-failed
    fi
    verified_digest=$(sha256_file "$verify_dir/$archive")
    grep -qx "Archive SHA-256: $verified_digest" "$verify_dir/$evidence" ||
        refuse evidence-digest-mismatch
    grep -qx "Source revision: $sha" "$verify_dir/$evidence" ||
        refuse evidence-revision-mismatch
    REPO="$repo" GH="$gh" sh "$script_dir/verify-attestation.sh" \
        "$verify_dir/$archive" >/dev/null 2>&1 || refuse attestation-failed
}

# publish_draft: classify every asset before any write, upload the missing ones
# by id, then move the draft to a prerelease that is not latest.
publish_draft() {
    list_assets
    missing=
    for name in "$archive" "$checksum" "$evidence"; do
        id=$(asset_id "$name") || refuse asset-list
        if [ -n "$id" ]; then
            download_asset "$id" "$scratch/existing-$name"
            [ "$(sha256_file "$scratch/existing-$name")" = \
                "$(sha256_file "$ASSET_DIR/$name")" ] || refuse asset-exists
        else
            missing="$missing $name"
        fi
    done
    for name in $missing; do
        upload_asset "$name" "$ASSET_DIR/$name"
    done
    if ! "$python" -I - "$tag" "${NOTES_FILE:-RELEASE-NOTES.md}" \
        >"$scratch/patch.json" <<'PY'
import json
import sys

with open(sys.argv[2], encoding="utf-8") as handle:
    body = handle.read()
print(json.dumps({
    "name": "Ovadrive " + sys.argv[1],
    "body": body,
    "draft": False,
    "prerelease": True,
    "make_latest": "false",
}))
PY
    then
        refuse notes-read
    fi
    "$gh" api -X PATCH --input "$scratch/patch.json" \
        "repos/$repo/releases/$release_id" >/dev/null || refuse publish-write
}

# promote_release: re-verify the published bytes, clear the prerelease and set
# make_latest="true" only when the digest matches EXPECTED_DIGEST. GitHub cannot
# mark a prerelease latest, so the PATCH clears prerelease in the same write. It
# never uploads and never creates.
promote_release() {
    expected=${EXPECTED_DIGEST:-}
    [ -n "$expected" ] || refuse missing-expected-digest
    read_release
    [ "$live_tag" = "$tag" ] || refuse tag-mismatch
    [ "$live_target" = "$sha" ] || refuse sha-mismatch
    if [ "$live_draft" = true ]; then
        refuse still-draft
    fi
    if [ "${RELEASE_STATE:-}" = published-prerelease ] &&
        [ "$live_prerelease" != true ]; then
        refuse not-prerelease
    fi
    if [ "$live_prerelease" = false ]; then
        printf 'publish=unchanged\n'
        exit 0
    fi
    download_verified
    [ "$verified_digest" = "$expected" ] || refuse digest-changed
    if ! "$python" -I - >"$scratch/promote.json" <<'PY'
import json
print(json.dumps({"prerelease": False, "make_latest": "true"}))
PY
    then
        refuse promote-write
    fi
    "$gh" api -X PATCH --input "$scratch/promote.json" \
        "repos/$repo/releases/$release_id" >/dev/null || refuse promote-write
    printf 'publish=promoted\n'
}

if [ "$action" = promote ]; then
    promote_release
    exit 0
fi

case ${RELEASE_STATE:-} in
    draft | published-prerelease | published-latest) ;;
    *) refuse release-state-input ;;
esac

validate_assets
read_release
[ "$live_tag" = "$tag" ] || refuse tag-mismatch
[ "$live_target" = "$sha" ] || refuse sha-mismatch

if [ "$dry_run" = true ]; then
    printf 'publish=dry-run state=%s\n' "$RELEASE_STATE"
    exit 0
fi

case $RELEASE_STATE in
    draft)
        [ "$live_draft" = true ] || refuse release-state
        ;;
    published-prerelease)
        if [ "$live_draft" != false ] || [ "$live_prerelease" != true ]; then
            refuse release-state
        fi
        ;;
    published-latest)
        if [ "$live_draft" != false ] || [ "$live_prerelease" != false ]; then
            refuse release-state
        fi
        ;;
esac

if [ "$RELEASE_STATE" = published-latest ]; then
    printf 'publish=unchanged\n'
    exit 0
fi

if [ "$RELEASE_STATE" = draft ]; then
    publish_draft
fi

download_verified
printf 'publish=verified digest=%s\n' "$verified_digest"
