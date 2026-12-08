# shellcheck shell=bash
#
# The checks and helpers the release scripts share. This file is sourced, never run. It only defines functions,
# REGISTRY_* names and the shared values below (three patterns and the AWS CLI timeouts): it sets no shell options
# and no traps, and loading it runs nothing.
#
#   check_target            PUBLIC_REPO is a public.ecr.aws repo and the right one for PRACTICE (no network)
#   check_staging_repo_name a staging repo name is the right one for PRACTICE (no network)
#   check_platforms         an image index lists exactly linux/amd64 and linux/arm64
#   require                 the named variables are set and not empty (stops at the first one that isn't)
#   require_retries         AWS_RETRY_MODE and AWS_MAX_ATTEMPTS are set (the AWS CLI does the retries)
#   require_digest          DIGEST is sha256:<64 lowercase hex>
#   error_is, show_error    the last AWS call's error, read from the caller's $work_dir/err
#   cmd_no_env_credentials  fails if AWS credentials, or a pointer to them, are in the job environment
#   crane_read              one anonymous crane read of a public repo, retried until it works or the deadline
#
# The caller provides ok and fail, which print a ✔ or ✘ line. Every check calls them and returns 1 after a fail, so
# a fail that exits and a fail that only counts a problem both work. Callers of crane_read also provide:
#   REGISTRY_WORK_DIR    a private temp directory that the caller removes
#   REGISTRY_DEADLINE    no crane call starts after this many seconds of the script's run time
# Test-only setting: REGISTRY_RETRY_SCALE (multiplies every retry pause, default 1).
#
# Bash 3.2 compatible. Bash turns off `set -e` inside functions called from `if`, `||` or `&&`, so every command's
# exit status is tested by hand.

# The production public repo. A literal here, not only in GitHub settings, so a wrong variable can't point a
# practice run at it (or a real run away from it).
REGISTRY_PRODUCTION_REPO="public.ecr.aws/aws-secrets-manager/secrets-store-csi-driver-provider-aws"
# A path part, by Docker's rule (the same as resolve-integ-image.sh): lowercase letters and digits, joined by ".",
# "_", "__" or one or more "-".
REGISTRY_PART='[a-z0-9]+((\.|_|__|-+)[a-z0-9]+)*'
REGISTRY_MAX_REPO_LENGTH=255
# The real staging repo's name. A literal for the same reason: a practice run uses its own repo, named in GitHub
# settings, and never this one; a real run uses only this one.
REGISTRY_STAGING_REPO_NAME=ascp
# A private staging repo, <account>.dkr.ecr.<region>.amazonaws.com/<name>. BASH_REMATCH: 1 account, 2 region, 4 name.
# The name is one REGISTRY_PART, which is also ECR's rule for a name without a "/" (names with one are refused).
# release-tags.sh also checks ECR's 2-character minimum and that the whole address is at most
# REGISTRY_MAX_REPO_LENGTH long, so a bad name fails before the build, not inside it.
# shellcheck disable=SC2034 # used by the scripts that source this file
REGISTRY_STAGING_REPO_RE="^([0-9]{12})\\.dkr\\.ecr\\.([a-z]{2}(-[a-z]+)+-[0-9])\\.amazonaws\\.com/($REGISTRY_PART)\$"
# ECR's shortest repo name.
# shellcheck disable=SC2034 # used by the scripts that source this file
REGISTRY_MIN_STAGING_NAME_LENGTH=2

# The values the scripts share: three patterns and the AWS CLI timeouts. Plain assignments, not readonly: a script
# that sets its own `readonly` copy after sourcing this file still loads (a readonly name can't be set again).
# shellcheck disable=SC2034 # used by the scripts that source this file
VERSION_RE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
# shellcheck disable=SC2034
REHEARSAL_RE='^rehearsal-[0-9]+$'
DIGEST_RE='^sha256:[0-9a-f]{64}$'
# shellcheck disable=SC2034
AWS_TIMEOUTS="--cli-read-timeout 30 --cli-connect-timeout 10"

# The target repo is public.ecr.aws/<namespace>/<name>, and the production repo exactly when PRACTICE is false.
# Reads only PUBLIC_REPO and PRACTICE: no network, no credentials.
check_target() {
	local repo_re="^public\\.ecr\\.aws/$REGISTRY_PART/$REGISTRY_PART\$"
	if [[ "${PRACTICE:-}" != true && "${PRACTICE:-}" != false ]]; then
		fail "PRACTICE must be true or false, not $(printf '%q' "${PRACTICE:-}")"
		return 1
	fi
	if [[ -z "${PUBLIC_REPO:-}" ]]; then
		fail "PUBLIC_REPO is not set"
		return 1
	fi
	if ((${#PUBLIC_REPO} > REGISTRY_MAX_REPO_LENGTH)) || [[ ! "$PUBLIC_REPO" =~ $repo_re ]]; then
		fail "PUBLIC_REPO $(printf '%q' "$PUBLIC_REPO") is not public.ecr.aws/<namespace>/<name>"
		return 1
	fi
	if [[ "$PRACTICE" == true && "$PUBLIC_REPO" == "$REGISTRY_PRODUCTION_REPO" ]]; then
		fail "a practice run must not publish to the production repo $REGISTRY_PRODUCTION_REPO"
		return 1
	fi
	if [[ "$PRACTICE" == false && "$PUBLIC_REPO" != "$REGISTRY_PRODUCTION_REPO" ]]; then
		fail "a real run must publish to $REGISTRY_PRODUCTION_REPO, not $PUBLIC_REPO"
		return 1
	fi
	if [[ "$PRACTICE" == true ]]; then
		ok "target $PUBLIC_REPO (practice run, not the production repo)"
	else
		ok "target $PUBLIC_REPO (real run, the production repo)"
	fi
}

# check_staging_repo_name <name> : the staging repo is the real one exactly when PRACTICE is false. Reads only its
# argument and PRACTICE: no network, no credentials. It checks the name only, not the account: the roles' trust
# (each account's roles trust only its own GitHub environment) is what keeps a run in the right account.
check_staging_repo_name() {
	local name=${1:-}
	if [[ -z "$name" ]]; then
		fail "the staging repo name is empty"
		return 1
	fi
	if [[ "${PRACTICE:-}" != true && "${PRACTICE:-}" != false ]]; then
		fail "PRACTICE must be true or false, not $(printf '%q' "${PRACTICE:-}")"
		return 1
	fi
	if [[ "$PRACTICE" == true && "$name" == "$REGISTRY_STAGING_REPO_NAME" ]]; then
		fail "a practice run must not use the real staging repo $REGISTRY_STAGING_REPO_NAME"
		return 1
	fi
	if [[ "$PRACTICE" == false && "$name" != "$REGISTRY_STAGING_REPO_NAME" ]]; then
		fail "a real run must use the staging repo $REGISTRY_STAGING_REPO_NAME, not $(printf '%q' "$name")"
		return 1
	fi
}

# check_platforms <index file> <name for messages> : the index lists exactly linux/amd64 and linux/arm64 (arm64
# may carry variant v8). Provenance and the SBOM add one attestation entry per platform (unknown/unknown), which
# is skipped. An entry marked as an attestation with any other platform is listed as attestation:<platform>, so it
# fails the check and can't stand in for an image.
check_platforms() {
	local file=$1 what=$2 entries
	# A missing manifests list or platform is an error, as is a platform that isn't an object or a variant that
	# isn't text. A non-string os or architecture prints as JSON. The names are joined with spaces below, so a name
	# with whitespace in it is an error too: it could pass for two platforms.
	if ! entries=$(jq -r '
		.manifests // error("no manifests")
		| map(
			(.platform // error("no platform")
				| if type != "object" then error("platform is not an object") else . end
				| if .variant and (.variant | type) != "string" then error("variant is not text") else . end
				| "\(.os)/\(.architecture)\(if .variant then "/" + .variant else "" end)")
				as $platform
			| if ($platform | test("\\s")) then error("whitespace in a platform name") else . end
			| if .annotations."vnd.docker.reference.type" != "attestation-manifest" then $platform
			elif $platform == "unknown/unknown" then empty
			else "attestation:\($platform)" end)
		| sort | join(" ")
	' "$file" 2>/dev/null); then
		fail "could not read the platforms of $what"
		return 1
	fi
	case "$entries" in
	"linux/amd64 linux/arm64" | "linux/amd64 linux/arm64/v8") ok "platforms: $entries" ;;
	*)
		fail "expected exactly linux/amd64 and linux/arm64, found: ${entries:-nothing}"
		return 1
		;;
	esac
}

# require <name>... : the named variables are set and not empty; fails on the first one that isn't.
require() {
	local name
	for name in "$@"; do
		if [[ -z "${!name:-}" ]]; then
			fail "$name is not set"
			return 1
		fi
	done
}

require_retries() {
	require AWS_RETRY_MODE AWS_MAX_ATTEMPTS
}

require_digest() {
	require DIGEST || return 1
	if [[ ! "$DIGEST" =~ $DIGEST_RE ]]; then
		fail "DIGEST $(printf '%q' "$DIGEST") is not sha256:<64 lowercase hex>"
		return 1
	fi
}

# The last AWS call failed with this AWS error name (not just any failure). The caller's call wrote its errors to
# $work_dir/err.
# shellcheck disable=SC2154 # work_dir is the caller's
error_is() {
	grep -qF "An error occurred ($1)" "$work_dir/err"
}

# Prints the last AWS call's error output (AWS error text; no credentials) to stderr.
# shellcheck disable=SC2154 # work_dir is the caller's
show_error() {
	sed 's/^/  /' "$work_dir/err" >&2 || true
}

# Credentials must reach a step only through step outputs, so none of these may be set in the job environment, not
# even empty: the keys themselves, and every setting that points the AWS CLI or an SDK at other credentials.
cmd_no_env_credentials() {
	local name found=0
	for name in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE \
		AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE AWS_CREDENTIAL_FILE BOTO_CONFIG AWS_WEB_IDENTITY_TOKEN_FILE \
		AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_EC2_METADATA_SERVICE_ENDPOINT; do
		if [[ -n "${!name+set}" ]]; then
			echo "✘ $name is set in the job environment"
			found=1
		fi
	done
	if ((found == 1)); then
		fail "AWS credentials must reach steps only through step outputs (check output-env-credentials)"
		return 1
	fi
	ok "no AWS credentials in the job environment"
}

# --- anonymous crane reads ---------------------------------------------------------------------------------------

REGISTRY_CRANE_MAX_TIME=60 # the longest one crane call may run, where `timeout` is installed (not on macOS)
REGISTRY_TIME_FLOOR=5      # never start a crane call with less than this many seconds left
REGISTRY_OUT_OF_TIME=75    # crane_read's exit status for "the deadline came first"
REGISTRY_ABSENT=3          # crane_read --absent-ok's exit status for "the tag isn't there"
REGISTRY_MAX_PAUSE=30      # retry pauses double from 2 s up to this
# ECR Public's answer for a tag that isn't there (seen with crane v0.22.1, anonymous, 11-30).
REGISTRY_CRANE_ABSENT='^Error: GET https://public\.ecr\.aws/[^ ]*: MANIFEST_UNKNOWN: '
# crane errors that a retry can't fix: ECR Public refused the read (with an error code, or a bare 401 / 403), the
# repo doesn't exist, or what came back doesn't match its digest. Matched only on lines that start with "Error: "
# (crane prints its final error that way): the warnings before it, about steps crane retried itself (a failed HEAD
# before a GET), start with a timestamp. A refusal counts only right after a public.ecr.aws URL, not in a reply's text
# or from another host (a download ECR Public redirects). `crane ls` puts "reading tags for <repo>: " before the URL.
# A size mismatch is left out: a download cut short gives one, and a retry can fix that.
REGISTRY_CRANE_FINAL='^Error: ((reading tags for [^ ]+: )?(GET|HEAD) https://public\.ecr\.aws/[^ ]*: ((UNAUTHORIZED|DENIED|NAME_UNKNOWN): |unexpected status code 40[13] )|.*does not match requested digest|.*error verifying sha256 checksum)'
REGISTRY_WHOLE_NUMBER_RE='^(0|[1-9][0-9]*)$'

seconds_left() { echo $((${REGISTRY_DEADLINE:-0} - SECONDS)); }

# Checks the numeric settings. Returns 1 with a message on stderr if one is not a whole number (no leading zeros:
# bash would read 0600 as octal).
registry_check_settings() {
	if [[ ! "${REGISTRY_RETRY_SCALE:-1}" =~ $REGISTRY_WHOLE_NUMBER_RE ]]; then
		echo "  REGISTRY_RETRY_SCALE must be a whole number" >&2
		return 1
	fi
	if [[ ! "${REGISTRY_DEADLINE:-}" =~ $REGISTRY_WHOLE_NUMBER_RE ]]; then
		echo "  REGISTRY_DEADLINE must be a whole number of seconds" >&2
		return 1
	fi
}

# Prints the path of $REGISTRY_WORK_DIR/anonymous-docker-config, a Docker config with no logins, making it first if
# needed. crane reads its logins from DOCKER_CONFIG, and the empty config.json matters: with none there, crane falls
# back to a Podman login file (REGISTRY_AUTH_FILE or $XDG_RUNTIME_DIR/containers/auth.json; seen with crane
# v0.22.1).
registry_anonymous_config() {
	local dir="${REGISTRY_WORK_DIR:?}/anonymous-docker-config"
	if [[ ! -f "$dir/config.json" ]]; then
		if ! mkdir -p "$dir" || ! echo '{}' >"$dir/config.json"; then
			echo "  could not make an empty Docker config in $REGISTRY_WORK_DIR" >&2
			return 1
		fi
	fi
	echo "$dir"
}

# Prints crane's last error output to stderr, indented.
registry_show_crane_error() {
	sed 's/^/  /' "$REGISTRY_WORK_DIR/crane-err" >&2 || true
}

# crane_read [--absent-ok] <out file> <crane args>... : runs one crane read of a public repo (digest, manifest,
# config, ls) anonymously, with the empty Docker config above whatever DOCKER_CONFIG the caller has; crane's output
# goes to <out file>. crane also reads a login from DOCKER_AUTH_CONFIG (and a Podman one from REGISTRY_AUTH_FILE), so
# both are unset for the call. Retries every failure, pausing 2, 4, 8, 16, 30, 30... s, until crane succeeds or the
# deadline comes, but stops at once on an error in REGISTRY_CRANE_FINAL: a retry gets the same answer. crane exits 1
# for every failure, so the kind of failure is read from its error text.
# With --absent-ok, a tag that isn't there (REGISTRY_CRANE_ABSENT) is an answer, not a failure: crane_read returns
# $REGISTRY_ABSENT at once and prints nothing. Without it, that error is retried like any other, so a caller waiting
# for a new tag to show up keeps reading.
# Returns 0 when crane succeeded, 1 for a REGISTRY_CRANE_FINAL error or a bad setting, $REGISTRY_ABSENT as above, and
# $REGISTRY_OUT_OF_TIME when the deadline came first. Every failure prints crane's last error to stderr.
crane_read() {
	local absent_ok=false
	if [[ "${1:-}" == --absent-ok ]]; then
		absent_ok=true
		shift
	fi
	local out=$1 err="${REGISTRY_WORK_DIR:?}/crane-err" config left max_time rc pause=2
	local scale=${REGISTRY_RETRY_SCALE:-1}
	shift
	if ! registry_check_settings || ! config=$(registry_anonymous_config); then
		return 1
	fi
	rm -f "$err"
	while :; do
		left=$(seconds_left)
		if ((left < REGISTRY_TIME_FLOOR)); then
			echo "  no time left to run crane $*" >&2
			return "$REGISTRY_OUT_OF_TIME"
		fi
		max_time=$REGISTRY_CRANE_MAX_TIME
		if ((left < max_time)); then
			max_time=$left
		fi
		rc=0
		if command -v timeout >/dev/null 2>&1; then
			env -u DOCKER_AUTH_CONFIG -u REGISTRY_AUTH_FILE DOCKER_CONFIG="$config" \
				timeout "$max_time" crane "$@" >"$out" 2>"$err" || rc=$?
		else
			env -u DOCKER_AUTH_CONFIG -u REGISTRY_AUTH_FILE DOCKER_CONFIG="$config" \
				crane "$@" >"$out" 2>"$err" || rc=$?
		fi
		if ((rc == 0)); then
			return 0
		fi
		if ((rc == 124)); then
			echo "crane did not finish within $max_time s" >>"$err"
		fi
		if [[ "$absent_ok" == true ]] && grep -qE "$REGISTRY_CRANE_ABSENT" "$err"; then
			return "$REGISTRY_ABSENT"
		fi
		if grep -qE "$REGISTRY_CRANE_FINAL" "$err"; then
			registry_show_crane_error
			echo "  crane $* failed in a way a retry won't fix; not retrying" >&2
			return 1
		fi
		left=$(seconds_left)
		if ((left < pause * scale + REGISTRY_TIME_FLOOR)); then
			registry_show_crane_error
			echo "  crane $* failed (exit $rc); no time left to retry" >&2
			return "$REGISTRY_OUT_OF_TIME"
		fi
		registry_show_crane_error
		echo "  crane $* failed (exit $rc), retrying in $((pause * scale)) s" >&2
		sleep $((pause * scale))
		pause=$((pause * 2))
		if ((pause > REGISTRY_MAX_PAUSE)); then
			pause=$REGISTRY_MAX_PAUSE
		fi
	done
}
