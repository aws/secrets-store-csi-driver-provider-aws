#!/usr/bin/env bash
#
# The Release Helm Chart workflow's preflight: refuses to release the chart unless the image its values.yaml names
# is on the production ECR Public repo and anyone can pull it. Reads the image's digest with crane and no login
# (crane_read in registry-lib.sh), the way a customer's cluster pulls: crane gets an anonymous token, then reads the
# manifest with it.
#
# Inputs (environment):
#   IMAGE_REPO   values.yaml image.repository; must be exactly the production repo
#   IMAGE_TAG    values.yaml image.tag; must be X.Y.Z
# Test-only settings: REGISTRY_RETRY_SCALE (see registry-lib.sh), and REGISTRY_DEADLINE (default 300: no crane call
# starts after 5 minutes).
#
# A tag that isn't there fails at once as not published. A refused read (401, 403, DENIED, UNAUTHORIZED) or a repo
# that doesn't exist fails at once: anonymous pulls can't be confirmed. Any other crane error is retried until the
# deadline, then fails. A reply that is not sha256:<64 hex> fails. Every failure is an ::error:: line and exit 1.
#
# Bash 3.2 compatible: `set -e` is off inside functions called from `if`, `||` or `&&`, so every command's exit
# status is tested by hand.

set -euo pipefail

# shellcheck source-path=SCRIPTDIR source=registry-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/registry-lib.sh"

ok() { echo "✔ $*"; }
fail() {
	echo "::error::$*"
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

if [[ "${IMAGE_REPO:-}" != "$REGISTRY_PRODUCTION_REPO" ]]; then
	fail "values.yaml image.repository is $(printf '%q' "${IMAGE_REPO:-}"), not the production repo $REGISTRY_PRODUCTION_REPO"
fi
if [[ ! "${IMAGE_TAG:-}" =~ $VERSION_RE ]]; then
	fail "values.yaml image.tag $(printf '%q' "${IMAGE_TAG:-}") is not a version (X.Y.Z)"
fi
image="$IMAGE_REPO:$IMAGE_TAG"

# --- registry read -----------------------------------------------------------------------------------------------

if ! command -v crane >/dev/null 2>&1; then
	fail "crane is not installed (it reads the image)"
fi
REGISTRY_DEADLINE=${REGISTRY_DEADLINE:-300}
REGISTRY_WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/chart-image-public.XXXXXX") || fail "could not create a temp directory"

rc=0
crane_read --absent-ok "$REGISTRY_WORK_DIR/digest" digest "$image" || rc=$?
case "$rc" in
0) ;;
"$REGISTRY_ABSENT") fail "$image is not published: release the image first, then the chart" ;;
"$REGISTRY_OUT_OF_TIME") fail "ran out of time reading $image (see the error above)" ;;
*) fail "could not confirm $image can be pulled anonymously (see the error above)" ;;
esac
digest=$(<"$REGISTRY_WORK_DIR/digest") || fail "could not read the digest of $image"
if [[ ! "$digest" =~ $DIGEST_RE ]]; then
	fail "could not read $image (unexpected reply)"
fi
ok "$image is public"
