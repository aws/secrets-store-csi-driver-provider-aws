#!/usr/bin/env bash
#
# Works out the image names, build args and labels for one Release run and writes them to $GITHUB_OUTPUT:
#   imageRepo   <registry>/<repo name>: the real staging repo in a real run, the practice one in a practice run
#   registry    the registry host, checked (publish-version-tags allows only it through harden-runner)
#   region      the registry's region
#   accountId   the registry's account
#   testingTag  the tag the build pushes: <version>-testing, or rehearsal-<run id>-testing in a practice run
#   stageTag    the version tag name: <version>, or rehearsal-<run id> in a practice run
#   buildArgs   the LDFLAGS build arg that stamps the version into the binary
#   labels      image labels with the commit, the run id + attempt and the mode, so no two runs (and no practice
#               run and real run) can build the same image digest
#
# The version is checked again here, so a bad value can't reach the build even if this job is re-run on its own.
#
# Inputs (environment): VERSION, PRACTICE (true or false), STAGING_REGISTRY, STAGING_REPO_NAME, GITHUB_RUN_ID,
# GITHUB_RUN_ATTEMPT, GITHUB_SHA, GITHUB_OUTPUT. Bash 3.2 compatible.

set -euo pipefail

# shellcheck source-path=SCRIPTDIR source=registry-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/registry-lib.sh"

readonly VERSION_RE='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
readonly MAX_VERSION_LENGTH=32
readonly REGISTRY_RE='^([0-9]{12})\.dkr\.ecr\.([a-z]{2}(-[a-z]+)+-[0-9])\.amazonaws\.com$'
readonly MODULE=github.com/aws/secrets-store-csi-driver-provider-aws
readonly LABEL_PREFIX=com.amazonaws.secrets-store-csi-driver-provider-aws.release

fail() {
	echo "✘ $*"
	exit 1
}

for name in VERSION PRACTICE STAGING_REGISTRY STAGING_REPO_NAME GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_SHA \
	GITHUB_OUTPUT; do
	if [[ -z "${!name:-}" ]]; then
		fail "$name is not set"
	fi
done

if ((${#VERSION} > MAX_VERSION_LENGTH)) || [[ ! "$VERSION" =~ $VERSION_RE ]]; then
	fail "$(printf '%q' "$VERSION") is not a valid version (X.Y.Z)"
fi
case "$PRACTICE" in
true) mode=practice ;;
false) mode=real ;;
*) fail "PRACTICE must be true or false, not $(printf '%q' "$PRACTICE")" ;;
esac
if [[ ! "$STAGING_REGISTRY" =~ $REGISTRY_RE ]]; then
	fail "STAGING_REGISTRY $(printf '%q' "$STAGING_REGISTRY") is not <account>.dkr.ecr.<region>.amazonaws.com"
fi
account_id=${BASH_REMATCH[1]}
region=${BASH_REMATCH[2]}
image_repo=$STAGING_REGISTRY/$STAGING_REPO_NAME
if [[ ! "$image_repo" =~ $REGISTRY_STAGING_REPO_RE ]]; then
	fail "STAGING_REPO_NAME $(printf '%q' "$STAGING_REPO_NAME") is not a repo name (lowercase letters, digits, . _ -; no /)"
fi
if ((${#STAGING_REPO_NAME} < REGISTRY_MIN_STAGING_NAME_LENGTH)); then
	fail "STAGING_REPO_NAME must be at least $REGISTRY_MIN_STAGING_NAME_LENGTH characters"
fi
# The integ job refuses a longer address, so stop before building an image it won't test.
if ((${#image_repo} > REGISTRY_MAX_REPO_LENGTH)); then
	fail "the staging repo address is longer than $REGISTRY_MAX_REPO_LENGTH characters"
fi
check_staging_repo_name "$STAGING_REPO_NAME" || exit 1

if [[ "$mode" == practice ]]; then
	stage_tag="rehearsal-$GITHUB_RUN_ID"
else
	stage_tag=$VERSION
fi
testing_tag="$stage_tag-testing"
build_args="LDFLAGS=-X '$MODULE/server.Version=$VERSION' -X '$MODULE/server.ProviderVersion=$VERSION' -extldflags '-static'"
labels="org.opencontainers.image.revision=$GITHUB_SHA
$LABEL_PREFIX.run=$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT
$LABEL_PREFIX.mode=$mode"

# Every value was checked above or comes from the runner, so none can contain a newline or the delimiter.
{
	echo "imageRepo=$image_repo"
	echo "registry=$STAGING_REGISTRY"
	echo "region=$region"
	echo "accountId=$account_id"
	echo "testingTag=$testing_tag"
	echo "stageTag=$stage_tag"
	echo "buildArgs=$build_args"
	echo "labels<<RELEASE_TAGS_EOF"
	echo "$labels"
	echo "RELEASE_TAGS_EOF"
} >>"$GITHUB_OUTPUT"

echo "✔ $mode run"
echo "  image repo:  $image_repo"
echo "  build tag:   $testing_tag"
echo "  version tag: $stage_tag"
echo "  build args:  $build_args"
echo "  labels:"
printf '%s\n' "$labels" | sed 's/^/    /'
