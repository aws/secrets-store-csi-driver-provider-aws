#!/usr/bin/env bash
#
# The Release workflow's steps that publish the tested image to ECR Public. One command per call:
#
#   no-env-credentials     fails if AWS credentials, or a pointer to them, are in the job environment (they must
#                          only come from step outputs)
#   role-accounts          checks both role ARNs and writes publishAccountId and pullAccountId to $GITHUB_OUTPUT
#   precheck-version-tags  reads all the version tags before anything is written; fails if any is on another digest
#   copy-image             copies DIGEST from the staging repo to the public repo by digest, with no tag. DIGEST
#                          must still carry this run's -testing tag, unless its first version tag is already public
#                          on DIGEST (a re-run finishing what it started; then nothing is copied). Then checks the
#                          public image's platforms
#   write-version-tags     run after the sign step: points the version tags at DIGEST, reading each one back, then
#                          writes publicRepo to $GITHUB_OUTPUT
#   check-fresh            fails if a release higher than VERSION is published; writes previousReleaseDigest, the
#                          digest of the highest release below VERSION (real runs; empty in practice runs). A real
#                          run also fails if VERSION isn't in the production repo's tag list, or if that release
#                          below can't be read
#   copy-alias-tags        points the alias tags at DIGEST in order, latest last, reading each one back and all of
#                          them again at the end; writes previousDigests, the digests they pointed at before this run
#
# Inputs (environment). precheck-version-tags, copy-image and write-version-tags:
#   PUBLIC_REPO            public.ecr.aws/<namespace>/<name>; the production repo exactly when PRACTICE is false
#   PRACTICE               true or false
#   DIGEST                 sha256:<64 hex>, the tested image index
#   VERSION_TAGS           the three version tags from public-tags.sh
#   crane on the PATH
# copy-image and write-version-tags also:
#   AWS_RETRY_MODE, AWS_MAX_ATTEMPTS   must be set; the AWS CLI does the retries
#   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN   the publish role's credentials, on the step's env:
#   RUNNER_TEMP
# copy-image only:
#   IMAGE_REPO             <account>.dkr.ecr.<region>.amazonaws.com/<name>, the staging repo: ascp exactly when
#                          PRACTICE is false
#   STAGING_PULL_ROLE_ARN  the read-only role in the staging account; must be in the staging repo's account
#   STAGING_PULL_ACCESS_KEY_ID, STAGING_PULL_SECRET_ACCESS_KEY, STAGING_PULL_SESSION_TOKEN   that role's credentials,
#                          from its own login, on the step's env:
# write-version-tags only: GITHUB_OUTPUT
# role-accounts: PUBLISH_ROLE_ARN, STAGING_PULL_ROLE_ARN, GITHUB_OUTPUT
# check-fresh: PUBLIC_REPO, PRACTICE, VERSION, GITHUB_OUTPUT, crane on the PATH
# copy-alias-tags: PUBLIC_REPO, PRACTICE, DIGEST, AWS_RETRY_MODE, AWS_MAX_ATTEMPTS, the publish role's credentials;
#   ALIAS_TAGS, PREVIOUS_RELEASE_DIGEST, RUNNER_TEMP, GITHUB_OUTPUT, crane on the PATH
# REGISTRY_DEADLINE (registry-lib.sh): no public read starts after this many seconds of the script's run time
# (default 600). Test-only setting: REGISTRY_RETRY_SCALE multiplies every retry and read-back pause (0 in tests).
#
# Every read of a public tag is an anonymous crane read by its web address (crane_read in registry-lib.sh), the
# same address the writes use, so precheck-version-tags and check-fresh need no AWS credentials. copy-image's one
# manifest read, by digest, runs under the publish login.
#
# Credentials: each role logs in on its own, and neither can assume the other. Both sets of keys come in on the
# step's env:. copy-image moves the pull role's keys into shell variables and unsets them: each aws call that
# needs them gets them on that one command, and no later command inherits them. crane's logins go to a temporary
# DOCKER_CONFIG under RUNNER_TEMP, always removed on exit, never ~/.docker. Passwords reach crane on stdin only.
#
# Every version tag is read before anything is written, re-checked right before it is written and read back right
# after (see read_back). A tag on a digest that this run did not put there stops the run at once.
#
# check_target, no-env-credentials, the input checks and the shared patterns come from registry-lib.sh;
# staging-image.sh uses the same no-env-credentials and input checks.
#
# Bash 3.2 compatible: `set -e` is off inside functions called from `if`, `||` or `&&`, so every command's exit
# status is tested by hand.

set -euo pipefail

# shellcheck source-path=SCRIPTDIR source=registry-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/registry-lib.sh"

readonly ROLE_ARN_RE='^arn:aws:iam::([0-9]{12}):role/([A-Za-z0-9+=,.@_-]+/)*[A-Za-z0-9+=,.@_-]{1,64}$'
readonly RELEASE_TAG_RE='^[0-9]+\.[0-9]+\.[0-9]+(-testing)?$'
readonly DIGITS_RE='^[0-9]+$'
readonly WHOLE_NUMBER_RE='^(0|[1-9][0-9]*)$' # no leading zero: bash arithmetic would read one as octal
readonly MODE_LABEL=com.amazonaws.secrets-store-csi-driver-provider-aws.release.mode
readonly PUBLIC_REGISTRY=public.ecr.aws
readonly PUBLIC_REGION=us-east-1 # where ECR Public's auth (aws ecr-public get-login-password) is used here
# The read-back budget is an estimate. read_back logs each read that doesn't match yet, so tune these values from what
# the run logs show.
readonly READ_BACK_ATTEMPTS=6
readonly READ_BACK_PAUSE=5

ok() { echo "✔ $*"; }
fail() {
	echo "✘ $*"
	exit 1
}

work_dir=""
docker_config=""
cleanup() {
	if [[ -n "$work_dir" ]]; then
		rm -rf "$work_dir"
	fi
	if [[ -n "$docker_config" ]]; then
		rm -rf "$docker_config"
	fi
}
trap cleanup EXIT
trap 'cleanup; exit 129' HUP
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# Also sets what crane_read needs: its work directory (inside work_dir, so it is removed with it) and the deadline.
# The deadline counts from the start of the script, writes included, not per read; if it runs out partway, a re-run
# of the job is safe.
make_work_dir() {
	if ! command -v crane >/dev/null 2>&1; then
		fail "crane is not installed (it reads and writes the public tags)"
	fi
	work_dir=$(mktemp -d "${TMPDIR:-/tmp}/publish-image.XXXXXX") || fail "could not create a temp directory"
	REGISTRY_WORK_DIR=$work_dir
	REGISTRY_DEADLINE=${REGISTRY_DEADLINE:-600}
}

# --- inputs ------------------------------------------------------------------------------------------------------

# Sets tag_list (an array) from VERSION_TAGS: <base> <base>-linux-amd64 <base>-linux-arm64, where <base> is
# X.Y.Z in a real run and rehearsal-<run id> in a practice run.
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

# Sets alias_list (an array) from ALIAS_TAGS: latest-amd64 latest-arm64 latest-linux-amd64 latest-linux-arm64
# <major> latest, each prefixed "rehearsal-<run id>-" in a practice run. latest is last.
require_alias_tags() {
	local prefix="" major expected
	require ALIAS_TAGS
	read -r -a alias_list <<<"$ALIAS_TAGS"
	if [[ "$PRACTICE" == true ]]; then
		prefix=${ALIAS_TAGS%%latest-amd64 *}
		if [[ ! "${prefix%-}" =~ $REHEARSAL_RE || "$prefix" != *- ]]; then
			fail "practice run, but the alias tags $(printf '%q' "$ALIAS_TAGS") are not rehearsal-<run id>- tags"
		fi
	fi
	major=""
	if ((${#alias_list[@]} == 6)); then
		major=${alias_list[4]#"$prefix"}
	fi
	expected="${prefix}latest-amd64 ${prefix}latest-arm64 ${prefix}latest-linux-amd64 ${prefix}latest-linux-arm64"
	expected="$expected $prefix$major ${prefix}latest"
	if [[ ! "$major" =~ $DIGITS_RE || "$ALIAS_TAGS" != "$expected" ]]; then
		fail "ALIAS_TAGS $(printf '%q' "$ALIAS_TAGS") is not the six alias tags, latest last"
	fi
}

# Sets staging_account, staging_region, staging_repo_name and staging_registry from IMAGE_REPO, and checks the repo
# is the right one for PRACTICE.
parse_staging_repo() {
	require IMAGE_REPO
	if [[ ! "$IMAGE_REPO" =~ $REGISTRY_STAGING_REPO_RE ]]; then
		fail "IMAGE_REPO $(printf '%q' "$IMAGE_REPO") is not <account>.dkr.ecr.<region>.amazonaws.com/<name>"
	fi
	staging_account=${BASH_REMATCH[1]}
	staging_region=${BASH_REMATCH[2]}
	staging_repo_name=${BASH_REMATCH[4]}
	staging_registry=${IMAGE_REPO%/*}
	check_staging_repo_name "$staging_repo_name" || exit 1
}

# parse_role_arn <variable name> : sets role_account to the account in that role ARN.
parse_role_arn() {
	local name=$1
	require "$name"
	if [[ ! "${!name}" =~ $ROLE_ARN_RE ]]; then
		fail "$name $(printf '%q' "${!name}") is not arn:aws:iam::<account>:role/<name>"
	fi
	role_account=${BASH_REMATCH[1]}
}

# --- AWS calls ---------------------------------------------------------------------------------------------------

# with_pull_credentials <command>... : runs one command with the pull role's credentials, set on that command only.
with_pull_credentials() {
	AWS_ACCESS_KEY_ID=$pull_key_id AWS_SECRET_ACCESS_KEY=$pull_secret AWS_SESSION_TOKEN=$pull_token "$@"
}

# read_public_tag <tag> : sets tag_digest to the digest the tag points at in the public repo, or "" if the tag isn't
# there. Read anonymously with `crane digest`. Any error other than "not found" fails: an error never means the tag
# is free.
read_public_tag() {
	local tag=$1 rc=0
	tag_digest=""
	crane_read --absent-ok "$work_dir/out" digest "$PUBLIC_REPO:$tag" || rc=$?
	if ((rc == REGISTRY_ABSENT)); then
		return 0
	fi
	if ((rc != 0)); then
		fail "could not read $tag in $PUBLIC_REPO (see the error above)"
	fi
	tag_digest=$(<"$work_dir/out")
	if [[ ! "$tag_digest" =~ $DIGEST_RE ]]; then
		fail "could not read $tag in $PUBLIC_REPO (unexpected reply)"
	fi
}

# read_back <tag> <expected> <tolerated>... : after a write, reads the tag until it shows <expected>. A value in
# <tolerated> ("null" means absent) is a read that hasn't caught up yet: retried, up to READ_BACK_ATTEMPTS reads
# READ_BACK_PAUSE seconds apart, then a failure. Any other digest is a failure at once, never retried. Every read is
# printed, so a run's log shows how long the write took to become visible.
read_back() {
	local tag=$1 expected=$2 attempt=1 value known tolerated
	shift 2
	while :; do
		read_public_tag "$tag"
		value=${tag_digest:-null}
		echo "  read back $tag (attempt $attempt): ${tag_digest:-absent}" >&2
		if [[ "$value" == "$expected" ]]; then
			ok "$tag points at $expected"
			return 0
		fi
		known=0
		for tolerated in "$@"; do
			if [[ "$value" == "$tolerated" ]]; then
				known=1
			fi
		done
		if ((known == 0)); then
			fail "after the write, $tag points at $value, not $expected; stopping"
		fi
		if ((attempt >= READ_BACK_ATTEMPTS)); then
			fail "after $attempt reads, $tag still reads as ${tag_digest:-absent}, not $expected"
		fi
		sleep $((READ_BACK_PAUSE * ${REGISTRY_RETRY_SCALE:-1}))
		attempt=$((attempt + 1))
	done
}

# Moves the pull role's credentials from the STAGING_PULL_* variables into pull_key_id, pull_secret and pull_token,
# and removes the variables from the environment, so no later command (crane, the publish aws calls) inherits them.
take_pull_credentials() {
	local name
	require STAGING_PULL_ACCESS_KEY_ID STAGING_PULL_SECRET_ACCESS_KEY STAGING_PULL_SESSION_TOKEN
	for name in STAGING_PULL_ACCESS_KEY_ID STAGING_PULL_SECRET_ACCESS_KEY STAGING_PULL_SESSION_TOKEN; do
		if [[ "${!name}" =~ [[:space:]] ]]; then
			fail "$name has whitespace in it"
		fi
	done
	pull_key_id=$STAGING_PULL_ACCESS_KEY_ID
	pull_secret=$STAGING_PULL_SECRET_ACCESS_KEY
	pull_token=$STAGING_PULL_SESSION_TOKEN
	unset STAGING_PULL_ACCESS_KEY_ID STAGING_PULL_SECRET_ACCESS_KEY STAGING_PULL_SESSION_TOKEN
	ok "using the pull role's own credentials"
}

# crane_login <registry> <role> <command>... : logs crane in to the registry, the password piped straight from the
# command (an aws get-login-password call) to crane's stdin.
crane_login() {
	local registry=$1 role=$2 rc=0
	shift 2
	"$@" 2>"$work_dir/err" | crane auth login "$registry" -u AWS --password-stdin >"$work_dir/crane" 2>&1 || rc=$?
	if ((rc != 0)); then
		show_error
		sed 's/^/  /' "$work_dir/crane" >&2 || true
		fail "could not log in to $registry (exit $rc)"
	fi
	ok "logged in to $registry ($role)"
}

# Points crane at a new, private DOCKER_CONFIG under RUNNER_TEMP.
private_docker_config() {
	docker_config=$(mktemp -d "$RUNNER_TEMP/dc.XXXXXX") || fail "could not create a temp DOCKER_CONFIG"
	# crane reads DOCKER_CONFIG from its own environment; without the export its logins would go to ~/.docker.
	export DOCKER_CONFIG=$docker_config
}

# Logs crane in to public.ecr.aws with the publish role.
public_login() {
	# shellcheck disable=SC2086 # AWS_TIMEOUTS is split into its flags on purpose
	crane_login "$PUBLIC_REGISTRY" 'publish role' aws ecr-public get-login-password --region "$PUBLIC_REGION" $AWS_TIMEOUTS
}

# Points crane at a new, private DOCKER_CONFIG and logs it in to both registries.
crane_logins() {
	private_docker_config
	# shellcheck disable=SC2086 # AWS_TIMEOUTS is split into its flags on purpose
	crane_login "$staging_registry" 'pull role' \
		with_pull_credentials aws ecr get-login-password --region "$staging_region" $AWS_TIMEOUTS
	public_login
}

# run_crane <what> <args>... : runs one crane command, output to $work_dir/crane-out. Fails with its output.
run_crane() {
	local what=$1 rc=0
	shift
	crane "$@" >"$work_dir/crane-out" 2>"$work_dir/crane-err" || rc=$?
	if ((rc != 0)); then
		sed 's/^/  /' "$work_dir/crane-err" >&2 || true
		fail "could not $what (crane exit $rc)"
	fi
}

# The source digest carries this run's mode, by two independent signals: no tag of the other mode in the staging
# repo (as the staging steps check them), and the mode label of both images in the index. A digest with no tags
# passes the first trivially, so only the label checks it; copy-image takes such a digest only once its first
# version tag is already public on it.
# It also looks for this run's -testing tag. Without it, testing_moved=1 rather than a failure here: copy-image
# refuses the digest only if nothing is published yet (see there).
check_source_mode() {
	local rc=0 tag bad="" found=0 arch label expected
	# shellcheck disable=SC2086 # AWS_TIMEOUTS is split into its flags on purpose
	with_pull_credentials aws ecr describe-images --registry-id "$staging_account" --repository-name "$staging_repo_name" \
		--region "$staging_region" --image-ids "imageDigest=$DIGEST" --output json \
		$AWS_TIMEOUTS >"$work_dir/out" 2>"$work_dir/err" || rc=$?
	if ((rc != 0)); then
		show_error
		fail "could not read the tags of $IMAGE_REPO@$DIGEST (exit $rc)"
	fi
	if ! jq -r '
		if (.imageDetails | length) != 1 then error("expected 1 image") else . end
		| .imageDetails[0].imageTags // [] | .[]
	' "$work_dir/out" >"$work_dir/tags"; then
		fail "could not read the tags of $IMAGE_REPO@$DIGEST (unexpected reply)"
	fi
	# Same tag rule as staging-image.sh's check_mode_separation; keep the two in step.
	while IFS= read -r tag; do
		if [[ "$PRACTICE" == true && "$tag" =~ $RELEASE_TAG_RE ]]; then
			bad=$tag
		elif [[ "$PRACTICE" == false && "$tag" == rehearsal-* ]]; then
			bad=$tag
		fi
		# The build tag is the first version tag + -testing, as release-tags.sh names testingTag. Staging tags can be
		# moved, so a later build of the same version takes it away from this digest.
		if [[ "$tag" == "${tag_list[0]}-testing" ]]; then
			found=1
		fi
	done <"$work_dir/tags"
	if [[ -n "$bad" && "$PRACTICE" == true ]]; then
		fail "practice run, but $IMAGE_REPO@$DIGEST has the release tag $bad"
	fi
	if [[ -n "$bad" ]]; then
		fail "real run, but $IMAGE_REPO@$DIGEST has the practice tag $bad"
	fi
	if ((found == 1)); then
		ok "$IMAGE_REPO@$DIGEST carries ${tag_list[0]}-testing and has no tags of the other mode"
	else
		testing_moved=1
		echo "  $IMAGE_REPO@$DIGEST doesn't carry ${tag_list[0]}-testing (tags: $(tr '\n' ' ' <"$work_dir/tags"))"
		ok "$IMAGE_REPO@$DIGEST has no tags of the other mode"
	fi

	expected=real
	if [[ "$PRACTICE" == true ]]; then
		expected=practice
	fi
	for arch in amd64 arm64; do
		run_crane "read the linux/$arch image config of $IMAGE_REPO@$DIGEST" \
			config --platform "linux/$arch" "$IMAGE_REPO@$DIGEST"
		if ! label=$(jq -r --arg key "$MODE_LABEL" '.config.Labels[$key] // "" | strings' "$work_dir/crane-out"); then
			fail "could not read the linux/$arch image config of $IMAGE_REPO@$DIGEST (not JSON)"
		fi
		if [[ "$label" != "$expected" ]]; then
			fail "$expected run, but the linux/$arch image's $MODE_LABEL label is $(printf '%q' "$label")"
		fi
	done
	ok "both images are labelled $MODE_LABEL=$expected"
}

# --- commands ----------------------------------------------------------------------------------------------------

cmd_role_accounts() {
	local publish_account
	require GITHUB_OUTPUT
	parse_role_arn PUBLISH_ROLE_ARN
	publish_account=$role_account
	parse_role_arn STAGING_PULL_ROLE_ARN
	{
		echo "publishAccountId=$publish_account"
		echo "pullAccountId=$role_account"
	} >>"$GITHUB_OUTPUT"
	ok "read the publish and pull role accounts"
}

cmd_precheck_version_tags() {
	local tag foreign=0
	check_target || exit 1
	require_digest
	require_version_tags
	make_work_dir

	# Every tag is read before the verdict, so the log names each one on another digest.
	for tag in "${tag_list[@]}"; do
		read_public_tag "$tag"
		if [[ "$tag_digest" == "$DIGEST" ]]; then
			ok "$tag already points at $DIGEST"
		elif [[ -z "$tag_digest" ]]; then
			ok "$tag is free"
		else
			echo "✘ $tag already points at $tag_digest, not $DIGEST"
			foreign=1
		fi
	done
	if ((foreign == 1)); then
		if [[ "$PRACTICE" == true ]]; then
			fail "nothing was written; public tags can't be moved by this workflow, so start a new practice run"
		fi
		fail "nothing was written; a published version can't be replaced, so release a new version"
	fi
	ok "all version tags are free or already on $DIGEST"
}

# Copies DIGEST from the staging repo to the public repo by digest, with no tag: crane copy writes the index and
# everything it lists under their digests, so no tag points at the image yet. The sign step signs it next, and
# write-version-tags tags it after that. Only the step order in release.yml keeps the tags after the signature
# (release-yaml.bats checks it); write-version-tags does not check the signature itself.
cmd_copy_image() {
	testing_moved=0
	check_target || exit 1
	require_retries
	require_digest
	require_version_tags
	parse_staging_repo
	parse_role_arn STAGING_PULL_ROLE_ARN
	pull_account=$role_account
	if [[ "$pull_account" != "$staging_account" ]]; then
		fail "the pull role and the staging repo are in different accounts"
	fi
	require RUNNER_TEMP
	make_work_dir

	take_pull_credentials
	crane_logins
	# Before the public write, and after the staging login it needs.
	check_source_mode

	# The version tags are written in order, and only after the image is copied and signed, so a run that got that
	# far before has its first tag on DIGEST: the image is already public, and that run may finish after a later
	# build moved -testing. A run with nothing published must still carry it. This rests on one read of the first
	# tag: if an earlier write landed but its read-back gave up, a quick re-run can still read it as absent and stop
	# here. That fails safe; re-run again once the tag shows.
	read_public_tag "${tag_list[0]}"
	if [[ "$tag_digest" == "$DIGEST" ]]; then
		if ((testing_moved == 1)); then
			ok "${tag_list[0]} is already public on $DIGEST, so this run finishes without its -testing tag"
		fi
		ok "${tag_list[0]} already points at $DIGEST, so the image is already in $PUBLIC_REPO"
	elif [[ -n "$tag_digest" ]]; then
		fail "${tag_list[0]} now points at $tag_digest, not $DIGEST; stopping"
	elif ((testing_moved == 1)); then
		fail "$IMAGE_REPO@$DIGEST doesn't carry ${tag_list[0]}-testing and nothing is published yet;" \
			"publish from the run whose build carries it"
	else
		run_crane "copy $IMAGE_REPO@$DIGEST to $PUBLIC_REPO@$DIGEST" copy "$IMAGE_REPO@$DIGEST" "$PUBLIC_REPO@$DIGEST"
		ok "copied $IMAGE_REPO@$DIGEST to $PUBLIC_REPO@$DIGEST, with no tag"
	fi

	# A look at the public image before the sign step signs it (on a re-run too): the label check reads only the
	# amd64 and arm64 images, so only this catches extra entries in the index. It does not retry: a read that
	# doesn't match fails the run before any signature or tag. crane refuses a manifest fetched by digest whose
	# bytes don't hash to that digest. An image that fails here stays in the public repo with no tag and no
	# signature.
	run_crane "read the manifest of $PUBLIC_REPO@$DIGEST" manifest "$PUBLIC_REPO@$DIGEST"
	check_platforms "$work_dir/crane-out" "$PUBLIC_REPO@$DIGEST" || exit 1
}

# Points the version tags at DIGEST, which copy-image put in the public repo and checked, and the sign step signed.
# Only the publish role logs in: the image is already in the public repo, so `crane tag` needs nothing from
# staging.
cmd_write_version_tags() {
	local tag
	check_target || exit 1
	require_retries
	require_digest
	require_version_tags
	require RUNNER_TEMP GITHUB_OUTPUT
	# read_back scales its pause by this, so it must be a whole number.
	if [[ ! "${REGISTRY_RETRY_SCALE:-1}" =~ $WHOLE_NUMBER_RE ]]; then
		fail "REGISTRY_RETRY_SCALE must be a whole number"
	fi
	make_work_dir

	private_docker_config
	public_login

	for tag in "${tag_list[@]}"; do
		# Re-checked right before the write: the pre-check ran in an earlier step.
		read_public_tag "$tag"
		if [[ "$tag_digest" == "$DIGEST" ]]; then
			ok "$tag already points at $DIGEST"
			continue
		fi
		if [[ -n "$tag_digest" ]]; then
			fail "$tag now points at $tag_digest, not $DIGEST; stopping"
		fi
		run_crane "point $tag at $PUBLIC_REPO@$DIGEST" tag "$PUBLIC_REPO@$DIGEST" "$tag"
		# Version tags were absent before this run, so absent is the only other value the read-back accepts.
		read_back "$tag" "$DIGEST" null
	done

	echo "publicRepo=$PUBLIC_REPO" >>"$GITHUB_OUTPUT"
	ok "published $PUBLIC_REPO@$DIGEST as ${tag_list[*]}"
}

# Moving the aliases is wrong only if a higher release is already published, so only that (or a failed read)
# stops the run. Only releases above VERSION matter here.
# Both modes read the production repo's tag list anonymously with crane, which follows the pages and retries
# throttling itself (a practice run's own repo is the practice one). A real run also stops if VERSION itself isn't
# in the list: publish-version-tags put it there, so its absence means the read missed tags (or read the wrong
# repo), and then "nothing higher" can't be trusted either. It then reads the digest of the release before VERSION.
# A practice run skips both: VERSION isn't in the production repo during practice.
cmd_check_fresh() {
	local rc=0 result higher previous found previous_digest=""
	check_target || exit 1
	require VERSION GITHUB_OUTPUT
	if [[ ! "$VERSION" =~ $VERSION_RE ]]; then
		fail "VERSION $(printf '%q' "$VERSION") is not X.Y.Z"
	fi
	make_work_dir
	crane_read "$work_dir/out" ls "$REGISTRY_PRODUCTION_REPO" || rc=$?
	if ((rc != 0)); then
		fail "could not read the tags of $REGISTRY_PRODUCTION_REPO (see the error above)"
	fi
	# Prints "<highest release above VERSION> <highest release below VERSION> <yes if VERSION is listed, else no>",
	# "-" for none.
	if ! result=$(python3 -I -c '
import re, sys
path, version = sys.argv[1:3]
release = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
def key(tag):
    return tuple(int(part) for part in tag.split("."))
try:
    with open(path) as listing:
        releases = {line.rstrip("\n") for line in listing if release.fullmatch(line.rstrip("\n"))}
except Exception:
    sys.exit(1)
higher = [tag for tag in releases if key(tag) > key(version)]
lower = [tag for tag in releases if key(tag) < key(version)]
print(max(higher, key=key) if higher else "-", max(lower, key=key) if lower else "-",
      "yes" if version in releases else "no")
' "$work_dir/out" "$VERSION"); then
		fail "could not read the releases of $REGISTRY_PRODUCTION_REPO (unexpected reply)"
	fi
	read -r higher previous found <<<"$result"
	if [[ "$higher" != - ]]; then
		fail "a newer release ($higher) exists; refusing to move aliases backwards"
	fi
	if [[ "$PRACTICE" == false && "$found" != yes ]]; then
		fail "$VERSION is not in the tag list of $REGISTRY_PRODUCTION_REPO, so the list can't be trusted; no alias was moved"
	fi
	if [[ "$PRACTICE" == false && "$previous" != - ]]; then
		rc=0
		crane_read --absent-ok "$work_dir/out" digest "$REGISTRY_PRODUCTION_REPO:$previous" || rc=$?
		if ((rc == REGISTRY_ABSENT)); then
			fail "$previous is in the tag list of $REGISTRY_PRODUCTION_REPO, but reading it finds no such tag"
		fi
		if ((rc != 0)); then
			fail "could not read $previous in $REGISTRY_PRODUCTION_REPO (see the error above)"
		fi
		previous_digest=$(<"$work_dir/out")
		if [[ ! "$previous_digest" =~ $DIGEST_RE ]]; then
			fail "could not read $previous in $REGISTRY_PRODUCTION_REPO (unexpected reply)"
		fi
	fi
	echo "previousReleaseDigest=$previous_digest" >>"$GITHUB_OUTPUT"
	if [[ "$previous" == - ]]; then
		ok "no release higher than $VERSION is published, and none lower"
	else
		ok "no release higher than $VERSION is published; the one before it is $previous${previous_digest:+ ($previous_digest)}"
	fi
}

# add_tolerated <digest or null> : adds it to the tolerated array, unless it is DIGEST or already there.
add_tolerated() {
	local value
	if [[ "$1" == "$DIGEST" ]]; then
		return 0
	fi
	for value in "${tolerated[@]}"; do
		if [[ "$value" == "$1" ]]; then
			return 0
		fi
	done
	tolerated+=("$1")
}

# Points each alias tag at DIGEST, in ALIAS_TAGS order (latest last), and reads every alias back again at the end.
# Unlike a version tag, an alias is moved whatever it points at now, on purpose: aliases move to each new release.
# check-fresh, the step before, is what stops a move backwards.
cmd_copy_alias_tags() {
	local tag value i json
	local -a before tolerated
	check_target || exit 1
	require_retries
	require_digest
	require_alias_tags
	require RUNNER_TEMP GITHUB_OUTPUT
	if [[ -n "${PREVIOUS_RELEASE_DIGEST:-}" && ! "$PREVIOUS_RELEASE_DIGEST" =~ $DIGEST_RE ]]; then
		fail "PREVIOUS_RELEASE_DIGEST $(printf '%q' "$PREVIOUS_RELEASE_DIGEST") is not sha256:<64 lowercase hex>"
	fi
	# read_back scales its pause by this, so it must be a whole number.
	if [[ ! "${REGISTRY_RETRY_SCALE:-1}" =~ $WHOLE_NUMBER_RE ]]; then
		fail "REGISTRY_RETRY_SCALE must be a whole number"
	fi
	make_work_dir

	# Every alias is read before anything is written. The read-backs accept, besides DIGEST, absent ("null"), every
	# digest an alias points at now, and the previous release.
	tolerated=(null)
	for tag in "${alias_list[@]}"; do
		read_public_tag "$tag"
		echo "  $tag points at ${tag_digest:-nothing (absent)}"
		before+=("${tag_digest:-null}")
		add_tolerated "${tag_digest:-null}"
	done
	add_tolerated "${PREVIOUS_RELEASE_DIGEST:-null}"
	# Every entry is null or a checked digest, so this is valid JSON.
	json=null
	for value in "${tolerated[@]:1}"; do
		json="$json,\"$value\""
	done
	echo "previousDigests=[$json]" >>"$GITHUB_OUTPUT"

	private_docker_config
	public_login
	i=0
	for tag in "${alias_list[@]}"; do
		if [[ "${before[i]}" == "$DIGEST" ]]; then
			ok "$tag already points at $DIGEST"
		else
			run_crane "point $tag at $PUBLIC_REPO@$DIGEST" tag "$PUBLIC_REPO@$DIGEST" "$tag"
			read_back "$tag" "$DIGEST" "${tolerated[@]}"
		fi
		i=$((i + 1))
	done

	# A last read of every alias, after latest moved.
	for tag in "${alias_list[@]}"; do
		read_back "$tag" "$DIGEST" "${tolerated[@]}"
	done
	ok "every alias of $PUBLIC_REPO points at $DIGEST: ${alias_list[*]}"
}

# --- main --------------------------------------------------------------------------------------------------------

case "${1:-}" in
no-env-credentials) cmd_no_env_credentials ;;
role-accounts) cmd_role_accounts ;;
precheck-version-tags) cmd_precheck_version_tags ;;
copy-image) cmd_copy_image ;;
write-version-tags) cmd_write_version_tags ;;
check-fresh) cmd_check_fresh ;;
copy-alias-tags) cmd_copy_alias_tags ;;
*)
	echo "usage: $0 no-env-credentials | role-accounts | precheck-version-tags | copy-image" >&2
	echo "       $0 write-version-tags | check-fresh | copy-alias-tags" >&2
	exit 2
	;;
esac
