#!/usr/bin/env bash
#
# The Release workflow's anonymous checks of what it published to ECR Public. One command per call:
#
#   version-tags   reads every version tag with no credentials and checks it serves DIGEST: the index (by its
#                  digest and by hashing its manifest), every image in the index (by hashing it) and every image's
#                  config (by hashing it)
#   alias-tags     reads every alias tag with no credentials until it shows DIGEST. Only each alias's digest is read:
#                  the images behind DIGEST are the ones version-tags checked.
#
# Inputs (environment):
#   PUBLIC_REPO       public.ecr.aws/<namespace>/<name>; the production repo exactly when PRACTICE is false
#   PRACTICE          true or false
#   DIGEST            sha256:<64 hex>, the tested image index from the build job; never a digest read from a registry
#   VERSION_TAGS      version-tags only: the three version tags from public-tags.sh
#   ALIAS_TAGS        alias-tags only: the six alias tags from public-tags.sh, latest last
#   PREVIOUS_DIGESTS  alias-tags only: publish-alias-tags' previousDigests output, a JSON list of the digests the
#                     aliases pointed at before this run, with null for an alias that was absent
#   crane on the PATH (the job installs it with install-crane.sh)
# Test-only settings: REGISTRY_RETRY_SCALE (see registry-lib.sh), and REGISTRY_DEADLINE (default 600: the script
# stops after 10 minutes).
#
# Anonymous by construction: the script runs only crane, jq and python3 (no AWS CLI or docker), refuses to start if
# any AWS credential variable is set, and runs every crane call with its own empty Docker config (no logins),
# whatever DOCKER_CONFIG the job has.
#
# Each read is retried until it works, until the registry refuses it, or until the deadline (crane_read in
# registry-lib.sh): a tag that isn't readable yet, throttling and network errors all retry. A tag that shows any
# other digest is on another image, and the check stops at once. Every failure ends in a ✘ line and exit 1.
# For an alias, not there yet or one of PREVIOUS_DIGESTS is read again until the deadline; any other digest stops at
# once. If it ran out of time, re-run this job alone (it needs no approval). If an alias "is on another image",
# don't re-run; check that alias first. One case where it is fine: right after a re-run of publish-alias-tags,
# PREVIOUS_DIGESTS no longer lists the old digest of an alias the first run had already moved, so a public read
# that still shows that old digest stops here too. If that is what the alias showed, wait a few minutes and re-run
# this job alone.
#
# Bash 3.2 compatible: `set -e` is off inside functions called from `if`, `||` or `&&`, so every command's exit
# status is tested by hand.

set -euo pipefail

# shellcheck source-path=SCRIPTDIR source=registry-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/registry-lib.sh"

# The AWS credential, profile and role variables this check refuses to run with.
readonly CREDENTIAL_VARS="AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE
AWS_DEFAULT_PROFILE AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_ARN AWS_SHARED_CREDENTIALS_FILE AWS_CONFIG_FILE
AWS_CREDENTIAL_FILE BOTO_CONFIG AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI
AWS_EC2_METADATA_SERVICE_ENDPOINT"

ok() { echo "✔ $*"; }
fail() {
	echo "✘ $*"
	exit 1
}

REGISTRY_WORK_DIR=""
cleanup() {
	if [[ -n "$REGISTRY_WORK_DIR" ]]; then
		rm -rf "$REGISTRY_WORK_DIR"
	fi
}
trap cleanup EXIT
trap 'cleanup; exit 129' HUP
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# --- inputs ------------------------------------------------------------------------------------------------------

refuse_credentials() {
	local name found=0
	for name in $CREDENTIAL_VARS; do
		if [[ -n "${!name+set}" ]]; then
			echo "✘ $name is set"
			found=1
		fi
	done
	if ((found == 1)); then
		fail "this check must run with no way to get AWS credentials; remove the variables above from the job"
	fi
	ok "no AWS credential variables are set"
}

# Sets tag_list (an array) from VERSION_TAGS, with the same rules as publish-image.sh.
require_version_tags() {
	local base
	require VERSION_TAGS
	read -r -a tag_list <<<"$VERSION_TAGS"
	base=${tag_list[0]:-}
	if [[ ${#tag_list[@]} -ne 3 || "${tag_list[1]}" != "$base-linux-amd64" ||
		"${tag_list[2]}" != "$base-linux-arm64" || "$VERSION_TAGS" != "${tag_list[*]}" ]]; then
		fail "VERSION_TAGS $(printf '%q' "$VERSION_TAGS") is not '<tag> <tag>-linux-amd64 <tag>-linux-arm64'"
	fi
	if [[ "$PRACTICE" == true && ! "$base" =~ $REHEARSAL_RE ]]; then
		fail "practice run, but the version tags $VERSION_TAGS are not rehearsal-<run id> tags"
	fi
	if [[ "$PRACTICE" == false && ! "$base" =~ $VERSION_RE ]]; then
		fail "real run, but the version tags $VERSION_TAGS are not X.Y.Z tags"
	fi
}

# Sets tag_list (an array) from ALIAS_TAGS, with the same rules as publish-image.sh: latest-amd64 latest-arm64
# latest-linux-amd64 latest-linux-arm64 <major> latest, each prefixed "rehearsal-<run id>-" in a practice run.
require_alias_tags() {
	local prefix="" major expected
	require ALIAS_TAGS
	read -r -a tag_list <<<"$ALIAS_TAGS"
	if [[ "$PRACTICE" == true ]]; then
		prefix=${ALIAS_TAGS%%latest-amd64 *}
		if [[ ! "${prefix%-}" =~ $REHEARSAL_RE || "$prefix" != *- ]]; then
			fail "practice run, but the alias tags $(printf '%q' "$ALIAS_TAGS") are not rehearsal-<run id>- tags"
		fi
	fi
	major=""
	if ((${#tag_list[@]} == 6)); then
		major=${tag_list[4]#"$prefix"}
	fi
	expected="${prefix}latest-amd64 ${prefix}latest-arm64 ${prefix}latest-linux-amd64 ${prefix}latest-linux-arm64"
	expected="$expected $prefix$major ${prefix}latest"
	if [[ ! "$major" =~ ^[0-9]+$ || "$ALIAS_TAGS" != "$expected" ]]; then
		fail "ALIAS_TAGS $(printf '%q' "$ALIAS_TAGS") is not the six alias tags, latest last"
	fi
}

# Sets earlier_digests (one per line) from PREVIOUS_DIGESTS, checked again here with publish-image.sh's rules: one
# JSON list whose entries are null or sha256:<64 hex>, none of them DIGEST. --argjson takes exactly one JSON value.
require_previous_digests() {
	require PREVIOUS_DIGESTS
	if ! earlier_digests=$(jq -nr --argjson list "$PREVIOUS_DIGESTS" --arg tested "$DIGEST" '
		if ($list | type) != "array" then error("not a list") else $list[] end
		| if . == null then empty
		elif type == "string" and test("\\Asha256:[0-9a-f]{64}\\z") and . != $tested then .
		else error("bad entry") end
	' 2>/dev/null); then
		fail "PREVIOUS_DIGESTS $(printf '%q' "$PREVIOUS_DIGESTS") is not a JSON list of null and sha256:<64 hex> digests other than $DIGEST"
	fi
}

# --- registry reads ----------------------------------------------------------------------------------------------

# Prints sha256:<hex> of a file's bytes.
digest_of() {
	python3 -I -c '
import hashlib, sys
with open(sys.argv[1], "rb") as f:
    print("sha256:" + hashlib.sha256(f.read()).hexdigest())
' "$1"
}

# read_or_fail <what> <out file> <crane args>... : one anonymous crane read (crane_read); fails if it doesn't work.
read_or_fail() {
	local what=$1 rc=0
	shift
	crane_read "$@" || rc=$?
	if ((rc == REGISTRY_OUT_OF_TIME)); then
		fail "ran out of time reading $what"
	fi
	if ((rc != 0)); then
		fail "could not read $what (see the error above)"
	fi
}

# check_tag <tag> : the registry gives DIGEST as the tag's digest, and the manifest it serves hashes to DIGEST.
# Leaves the manifest in $REGISTRY_WORK_DIR/index.json.
check_tag() {
	local tag=$1 got
	read_or_fail "the digest of $tag" "$REGISTRY_WORK_DIR/digest" digest "$PUBLIC_REPO:$tag"
	got=$(cat "$REGISTRY_WORK_DIR/digest") || fail "could not read the digest of $tag"
	if [[ ! "$got" =~ $DIGEST_RE ]]; then
		fail "$tag has the digest $(printf '%q' "$got"), not sha256:<64 hex>"
	fi
	if [[ "$got" != "$DIGEST" ]]; then
		fail "$tag points at $got, not the tested $DIGEST: it is on another image; stopping"
	fi
	# crane digest reads the registry's digest header (or, if that request fails, hashes the manifest); the manifest is
	# also read and hashed here, so the tested digest is checked against the bytes the tag serves.
	read_or_fail "the manifest of $tag" "$REGISTRY_WORK_DIR/index.json" manifest "$PUBLIC_REPO:$tag"
	got=$(digest_of "$REGISTRY_WORK_DIR/index.json") || fail "could not hash the manifest of $tag"
	if [[ "$got" != "$DIGEST" ]]; then
		fail "the manifest $tag serves hashes to $got, not the tested $DIGEST: it is on another image; stopping"
	fi
	ok "$tag points at $DIGEST"
}

# check_image <digest> : the image manifest the index lists hashes to its digest, and its config hashes to the
# config digest in that manifest. crane checks both hashes itself; they are checked again here.
check_image() {
	local image=$1 got config
	read_or_fail "image $image" "$REGISTRY_WORK_DIR/image.json" manifest "$PUBLIC_REPO@$image"
	got=$(digest_of "$REGISTRY_WORK_DIR/image.json") || fail "could not hash image $image"
	if [[ "$got" != "$image" ]]; then
		fail "image $image serves a manifest that hashes to $got; stopping"
	fi
	if ! config=$(python3 -I -c '
import json, re, sys
try:
    with open(sys.argv[1], "rb") as f:
        digest = json.loads(f.read())["config"]["digest"]
except Exception:
    sys.exit(1)
if not isinstance(digest, str) or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
    sys.exit(1)
print(digest)
' "$REGISTRY_WORK_DIR/image.json"); then
		fail "could not read the config digest of image $image"
	fi
	read_or_fail "the config of image $image" "$REGISTRY_WORK_DIR/config.json" config "$PUBLIC_REPO@$image"
	got=$(digest_of "$REGISTRY_WORK_DIR/config.json") || fail "could not hash the config of image $image"
	if [[ "$got" != "$config" ]]; then
		fail "the config of image $image hashes to $got, not $config; stopping"
	fi
	ok "image $image and its config $config are public"
}

# check_alias <tag> : reads the alias's digest until it is DIGEST. Not there yet, or a digest in earlier_digests, is
# read again, pausing 2, 4, 8, 16, 30, 30... s, until the deadline; any other digest stops at once.
check_alias() {
	local tag=$1 rc got shown pause=2 scale=${REGISTRY_RETRY_SCALE:-1}
	while :; do
		rc=0
		crane_read --absent-ok "$REGISTRY_WORK_DIR/digest" digest "$PUBLIC_REPO:$tag" || rc=$?
		if ((rc == REGISTRY_OUT_OF_TIME)); then
			fail "ran out of time reading $tag"
		fi
		if ((rc == REGISTRY_ABSENT)); then
			shown="nothing (not there yet)"
		elif ((rc != 0)); then
			fail "could not read $tag (see the error above)"
		else
			got=$(cat "$REGISTRY_WORK_DIR/digest") || fail "could not read the digest of $tag"
			if [[ ! "$got" =~ $DIGEST_RE ]]; then
				fail "$tag has the digest $(printf '%q' "$got"), not sha256:<64 hex>"
			fi
			if [[ "$got" == "$DIGEST" ]]; then
				ok "$tag points at $DIGEST"
				return 0
			fi
			if ! printf '%s\n' "$earlier_digests" | grep -qxF -- "$got"; then
				fail "$tag points at $got, not the tested $DIGEST: it is on another image; stopping"
			fi
			shown="$got, a digest from before this run"
		fi
		if (($(seconds_left) < pause * scale + REGISTRY_TIME_FLOOR)); then
			fail "ran out of time: $tag shows $shown, not the tested $DIGEST"
		fi
		echo "  $tag shows $shown; reading it again in $((pause * scale)) s" >&2
		sleep $((pause * scale))
		pause=$((pause * 2))
		if ((pause > REGISTRY_MAX_PAUSE)); then
			pause=$REGISTRY_MAX_PAUSE
		fi
	done
}

# --- commands ----------------------------------------------------------------------------------------------------

# Run after the input checks: checks crane is there, sets the deadline and makes the work directory.
start_reads() {
	if ! command -v crane >/dev/null 2>&1; then
		fail "crane is not installed (it reads the public tags)"
	fi
	REGISTRY_DEADLINE=${REGISTRY_DEADLINE:-600}
	REGISTRY_WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/verify-public-image.XXXXXX") ||
		fail "could not create a temp directory"
}

cmd_version_tags() {
	local tag images image
	refuse_credentials
	check_target || exit 1
	require_digest
	require_version_tags
	start_reads

	for tag in "${tag_list[@]}"; do
		check_tag "$tag"
	done

	# All three tags serve the same index (checked above), so its images are checked once.
	check_platforms "$REGISTRY_WORK_DIR/index.json" "$PUBLIC_REPO@$DIGEST" || exit 1
	if ! images=$(python3 -I -c '
import json, re, sys
try:
    with open(sys.argv[1], "rb") as f:
        digests = [entry["digest"] for entry in json.loads(f.read())["manifests"]]
except Exception:
    sys.exit(1)
if not digests or not all(isinstance(d, str) and re.fullmatch(r"sha256:[0-9a-f]{64}", d) for d in digests):
    sys.exit(1)
print("\n".join(digests))
' "$REGISTRY_WORK_DIR/index.json"); then
		fail "could not read the images listed in $PUBLIC_REPO@$DIGEST"
	fi
	for image in $images; do
		check_image "$image"
	done

	ok "$PUBLIC_REPO@$DIGEST is public as ${tag_list[*]}, with every image and config it lists"
}

cmd_alias_tags() {
	local tag
	refuse_credentials
	check_target || exit 1
	require_digest
	require_alias_tags
	require_previous_digests
	start_reads

	for tag in "${tag_list[@]}"; do
		check_alias "$tag"
	done
	ok "every alias of $PUBLIC_REPO points at $DIGEST: ${tag_list[*]}"
}

# --- main --------------------------------------------------------------------------------------------------------

case "${1:-}" in
version-tags) cmd_version_tags ;;
alias-tags) cmd_alias_tags ;;
*)
	echo "usage: $0 version-tags | alias-tags" >&2
	exit 2
	;;
esac
