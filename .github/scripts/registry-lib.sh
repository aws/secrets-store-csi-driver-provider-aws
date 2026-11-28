# shellcheck shell=bash
#
# The checks and helpers the release scripts share. This file is sourced, never run. It only defines functions,
# REGISTRY_* names and the shared values below (three patterns and the AWS CLI timeouts): it sets no shell options
# and no traps, and loading it runs nothing.
#
#   check_target            PUBLIC_REPO is a public.ecr.aws repo and the right one for PRACTICE (no network)
#   check_platforms         an image index lists exactly linux/amd64 and linux/arm64
#   require                 the named variables are set and not empty (stops at the first one that isn't)
#   require_retries         AWS_RETRY_MODE and AWS_MAX_ATTEMPTS are set (the AWS CLI does the retries)
#   require_digest          DIGEST is sha256:<64 lowercase hex>
#   error_is, show_error    the last AWS call's error, read from the caller's $work_dir/err
#   cmd_no_env_credentials  fails if AWS credentials, or a pointer to them, are in the job environment
#
# The caller provides ok and fail, which print a ✔ or ✘ line. Every check calls them and returns 1 after a fail, so
# a fail that exits and a fail that only counts a problem both work.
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

# check_platforms <index file> <name for messages> : the index lists exactly linux/amd64 and linux/arm64 (arm64
# may carry variant v8). Parsed with python3 -I, so a script without jq can use it.
check_platforms() {
	local file=$1 what=$2 entries
	# The same reading as jq's `.manifests | map("\(.os)/\(.architecture)" + "/\(.variant)" if set) | sort`:
	# a missing manifests list or platform is an error; a non-string value prints as JSON, as jq does. A name with
	# whitespace in it is an error too.
	if ! entries=$(python3 -I -c '
import json, sys

def text(value):
    return value if isinstance(value, str) else json.dumps(value, separators=(",", ":"))

try:
    with open(sys.argv[1], "rb") as f:
        index = json.loads(f.read())
    manifests = index.get("manifests") if isinstance(index, dict) else None
    if manifests is None or manifests is False:
        sys.exit(1)
    if isinstance(manifests, dict):
        manifests = list(manifests.values())
    if not isinstance(manifests, list):
        sys.exit(1)
    entries = []
    for entry in manifests:
        platform = entry.get("platform") if isinstance(entry, dict) else None
        if platform is None or platform is False or not isinstance(platform, dict):
            sys.exit(1)
        name = text(platform.get("os")) + "/" + text(platform.get("architecture"))
        variant = platform.get("variant")
        if variant is not None and variant is not False:
            if not isinstance(variant, str):
                sys.exit(1)
            name += "/" + variant
        # The names are joined with spaces below, so a space inside one could fake a second platform.
        if any(ch.isspace() for ch in name):
            sys.exit(1)
        entries.append(name)
except SystemExit:
    raise
except Exception:
    sys.exit(1)
print(" ".join(sorted(entries)))
' "$file"); then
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
