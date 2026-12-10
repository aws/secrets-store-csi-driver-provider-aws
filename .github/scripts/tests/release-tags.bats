#!/usr/bin/env bats
#
# Tests for release-tags.sh (the Release workflow's tag, build-arg and label step).

load test_helper

SCRIPT="$SCRIPTS_DIR/release-tags.sh"
REGISTRY=123456789012.dkr.ecr.us-west-2.amazonaws.com
SHA=0123456789abcdef0123456789abcdef01234567
MODULE=github.com/aws/secrets-store-csi-driver-provider-aws
LABEL=com.amazonaws.secrets-store-csi-driver-provider-aws.release

setup() {
	export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
	: >"$GITHUB_OUTPUT"
	export VERSION=3.1.5 PRACTICE=true STAGING_REGISTRY=$REGISTRY GITHUB_RUN_ID=987654321 GITHUB_RUN_ATTEMPT=2
	export GITHUB_SHA=$SHA STAGING_REPO_NAME=ascp-practice
}

run_tags() {
	run bash "$SCRIPT"
}

# The script refuses with this message and writes nothing.
refuses() {
	run_tags
	expect_status 1
	has_line "$1"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "practice run: rehearsal tags, labels with mode practice" {
	run_tags
	expect_status 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" "imageRepo=$REGISTRY/ascp-practice
registry=$REGISTRY
region=us-west-2
accountId=123456789012
testingTag=rehearsal-987654321-testing
stageTag=rehearsal-987654321
buildArgs=LDFLAGS=-X '$MODULE/server.Version=3.1.5' -X '$MODULE/server.ProviderVersion=3.1.5' -extldflags '-static'
labels<<RELEASE_TAGS_EOF
org.opencontainers.image.revision=$SHA
$LABEL.run=987654321-2
$LABEL.mode=practice
RELEASE_TAGS_EOF"
	has_line "✔ practice run"
}

@test "real run: version tags, labels with mode real" {
	export PRACTICE=false STAGING_REPO_NAME=ascp
	run_tags
	expect_status 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" "imageRepo=$REGISTRY/ascp
registry=$REGISTRY
region=us-west-2
accountId=123456789012
testingTag=3.1.5-testing
stageTag=3.1.5
buildArgs=LDFLAGS=-X '$MODULE/server.Version=3.1.5' -X '$MODULE/server.ProviderVersion=3.1.5' -extldflags '-static'
labels<<RELEASE_TAGS_EOF
org.opencontainers.image.revision=$SHA
$LABEL.run=987654321-2
$LABEL.mode=real
RELEASE_TAGS_EOF"
	has_line "✔ real run"
}

@test "the build args match the ones go version -m was recorded with" {
	export VERSION=3.1.4
	run_tags
	expect_status 0
	local line recorded
	line=$(grep '^buildArgs=' "$GITHUB_OUTPUT")
	recorded=$(grep $'^\tbuild\t-ldflags=' "$FIXTURES/go-version-m-amd64.txt")
	expect_eq "\"${line#buildArgs=LDFLAGS=}\"" "${recorded#*-ldflags=}"
}

# The Makefile sets the same flags for `make docker-buildx`. make prints them with the shell quotes already removed,
# and xargs removes the single quotes from ours, so both sides become one flag per line. LDFLAGS is unset for make, so
# a value in the shell (common on macOS) can't replace the Makefile's own.
@test "the build args match the Makefile's LDFLAGS" {
	local version flags line
	version=$(make -s -f "$REAL_REPO/Makefile" -f <(printf 'print-version:\n\t@echo $(FULL_REV)\n') print-version)
	flags=$(env -u LDFLAGS make -s -f "$REAL_REPO/Makefile" -f <(printf 'print-ldflags:\n\t@echo $(LDFLAGS)\n') \
		print-ldflags)
	export VERSION=$version
	run_tags
	expect_status 0
	line=$(grep '^buildArgs=' "$GITHUB_OUTPUT")
	expect_eq "$(xargs printf '%s\n' <<<"${line#buildArgs=LDFLAGS=}")" "$(tr ' ' '\n' <<<"$flags")"
}

# The linker ignores a -X for a variable that doesn't exist, so a renamed or moved variable would ship unstamped.
@test "server.Version and server.ProviderVersion still exist where the -X flags point" {
	local file="$REAL_REPO/server/server.go" name
	expect_eq "$(grep -cx 'package server' "$file" || true)" 1
	for name in Version ProviderVersion; do
		expect_eq "$name: $(grep -cE "^var $name( |$)" "$file" || true)" "$name: 1"
	done
}

@test "another region and account are read from the registry" {
	export STAGING_REGISTRY=111122223333.dkr.ecr.ap-southeast-1.amazonaws.com
	run_tags
	expect_status 0
	grep -qx 'registry=111122223333.dkr.ecr.ap-southeast-1.amazonaws.com' "$GITHUB_OUTPUT"
	grep -qx 'region=ap-southeast-1' "$GITHUB_OUTPUT"
	grep -qx 'accountId=111122223333' "$GITHUB_OUTPUT"
}

@test "a bad PRACTICE is refused" {
	local bad
	for bad in True FALSE yes 1 "true "; do
		export PRACTICE=$bad
		: >"$GITHUB_OUTPUT"
		refuses "✘ PRACTICE must be true or false, not $(printf '%q' "$bad")"
	done
}

@test "registry look-alikes are refused" {
	local bad
	for bad in "$REGISTRY/ascp" "$REGISTRY." "x$REGISTRY" 12345678901.dkr.ecr.us-west-2.amazonaws.com \
		123456789012.dkr.ecr.us-west-2.amazonaws.com.evil.example 123456789012.dkr.ecr.us-west.amazonaws.com \
		123456789012.dkr.ecr-fips.us-west-2.amazonaws.com public.ecr.aws "$REGISTRY"$'\n'; do
		export STAGING_REGISTRY=$bad
		refuses "✘ STAGING_REGISTRY $(printf '%q' "$bad") is not <account>.dkr.ecr.<region>.amazonaws.com"
	done
}

@test "a practice run on the real staging repo, or a real run on another repo, is refused" {
	export STAGING_REPO_NAME=ascp
	refuses "✘ a practice run must not use the real staging repo ascp"
	export PRACTICE=false STAGING_REPO_NAME=ascp-practice
	refuses "✘ a real run must use the staging repo ascp, not ascp-practice"
}

@test "a real run refuses names close to ascp" {
	local name
	export PRACTICE=false
	for name in ascp-x xascp ascp2 ascp.x a.scp; do
		export STAGING_REPO_NAME=$name
		refuses "✘ a real run must use the staging repo ascp, not $name"
	done
}

@test "repo name look-alikes are refused" {
	local bad
	for bad in ascp/x Ascp -ascp ascp- "ascp practice" ascp@x ascp:x "ascp"$'\n' ascp.-x ascp___x ascp..x; do
		export STAGING_REPO_NAME=$bad
		refuses "✘ STAGING_REPO_NAME $(printf '%q' "$bad") is not a repo name (lowercase letters, digits, . _ -; no /)"
	done
}

@test "a practice run takes any ECR name without a /, but not a one-letter name" {
	local name
	for name in ascp--practice ascp__practice a.b-c_d ab; do
		: >"$GITHUB_OUTPUT"
		export STAGING_REPO_NAME=$name
		run_tags
		expect_status 0
		has_line "  image repo:  $REGISTRY/$name"
	done
	: >"$GITHUB_OUTPUT"
	export STAGING_REPO_NAME=a
	refuses "✘ STAGING_REPO_NAME must be at least 2 characters"
}

@test "a staging repo address longer than 255 characters is refused" {
	local name
	# A name that makes <registry>/<name> exactly 255 characters passes; one more character is refused.
	name=$(printf 'a%.0s' $(seq $((255 - ${#REGISTRY} - 1))))
	export STAGING_REPO_NAME=$name
	run_tags
	expect_status 0
	has_line "  image repo:  $REGISTRY/$name"
	: >"$GITHUB_OUTPUT"
	export STAGING_REPO_NAME=${name}a
	refuses "✘ the staging repo address is longer than 255 characters"
}

@test "every unset or empty input is refused by name" {
	local name
	for name in VERSION PRACTICE STAGING_REGISTRY STAGING_REPO_NAME GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_SHA; do
		setup
		unset "$name"
		refuses "✘ $name is not set"
		setup
		export "$name="
		refuses "✘ $name is not set"
	done
	setup
	unset GITHUB_OUTPUT
	run_tags
	expect_status 1
	has_line "✘ GITHUB_OUTPUT is not set"
}

@test "a bad version is refused, including one with a newline" {
	local bad
	for bad in v3.1.5 3.1 3.1.5-rc1 03.1.5 "3.1.5 " $'3.1.5\nLDFLAGS=x' 1.1.111111111111111111111111111111; do
		export VERSION=$bad
		refuses "✘ $(printf '%q' "$bad") is not a valid version (X.Y.Z)"
	done
}
