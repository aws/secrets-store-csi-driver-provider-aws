#!/usr/bin/env bats
#
# Tests for registry-lib.sh (the checks and helpers the release scripts source). Each test sources the library into
# a fresh bash with fatal-free ok/fail printers and calls one function. crane_read runs the fake crane (fake-bin/),
# so no test touches a registry.

load test_helper

LIB="$SCRIPTS_DIR/registry-lib.sh"
PROD=public.ecr.aws/aws-secrets-manager/secrets-store-csi-driver-provider-aws
SANDBOX_PATH=example-sandbox/secrets-store-csi-driver-provider-aws

setup() {
	common_setup
	reads_setup
	# Short, so a test that breaks crane_read fails in seconds instead of retrying for minutes.
	export REGISTRY_DEADLINE=20 REGISTRY_WORK_DIR="$BATS_TEST_TMPDIR/work"
	mkdir -p "$REGISTRY_WORK_DIR"
	unset PUBLIC_REPO
	# The recorded public 3.1.4 index without its 2 attestation entries (as staging-image.bats makes it).
	GOOD_INDEX="$BATS_TEST_TMPDIR/good-index.json"
	jq -c '.manifests |= map(select(.platform.os != "unknown"))' "$FIXTURES/index-public-3.1.4.json" |
		tr -d '\n' >"$GOOD_INDEX"
}

teardown() {
	common_teardown
}

# lib <function> [args]... : sources the library and calls one function, then prints "rc=<status>".
lib() {
	run bash -c '
		set -euo pipefail
		ok() { echo "✔ $*"; }
		fail() { echo "✘ $*"; }
		source "$1"
		shift
		rc=0
		"$@" || rc=$?
		echo "rc=$rc"
	' lib "$LIB" "$@"
}

@test "it is shared: staging-image.sh, publish-image.sh, verify-public-image.sh and release-tags.sh source it" {
	grep -qxF 'source "$(dirname "${BASH_SOURCE[0]}")/registry-lib.sh"' "$SCRIPTS_DIR/release-tags.sh"
	grep -qxF 'source "$(dirname "${BASH_SOURCE[0]}")/registry-lib.sh"' "$SCRIPTS_DIR/staging-image.sh"
	grep -qxF 'source "$(dirname "${BASH_SOURCE[0]}")/registry-lib.sh"' "$SCRIPTS_DIR/publish-image.sh"
	grep -qxF 'source "$(dirname "${BASH_SOURCE[0]}")/registry-lib.sh"' "$SCRIPTS_DIR/verify-public-image.sh"
}

# --- check_target ------------------------------------------------------------------------------------------------

@test "check_target: a real run must target the production repo" {
	PUBLIC_REPO=$PROD PRACTICE=false lib check_target
	has_line "✔ target $PROD (real run, the production repo)"
	has_line "rc=0"

	PUBLIC_REPO=public.ecr.aws/$SANDBOX_PATH PRACTICE=false lib check_target
	has_line "✘ a real run must publish to $PROD, not public.ecr.aws/$SANDBOX_PATH"
	has_line "rc=1"
}

@test "check_target: a practice run must not target the production repo" {
	PUBLIC_REPO=$PROD PRACTICE=true lib check_target
	has_line "✘ a practice run must not publish to the production repo $PROD"
	has_line "rc=1"
	lacks_text "✔"

	PUBLIC_REPO=public.ecr.aws/$SANDBOX_PATH PRACTICE=true lib check_target
	has_line "✔ target public.ecr.aws/$SANDBOX_PATH (practice run, not the production repo)"
	has_line "rc=0"
}

@test "check_target: repo look-alikes are refused in both modes" {
	local repo practice
	for practice in true false; do
		for repo in "$PROD/" "$PROD:3.1.4" "https://$PROD" "public.ecr.aws/Aws-Secrets-Manager/x" \
			"public.ecr.aws/a/b/c" "public.ecr.aws/a" "public.ecr.aws.evil.example/a/b" "ghcr.io/a/b" \
			"public.ecr.aws/a-/b" "public.ecr.aws/a/b
" " $PROD" "public.ecr.aws/a/$(printf 'b%.0s' $(seq 1 260))"; do
			PUBLIC_REPO=$repo PRACTICE=$practice lib check_target
			has_line "rc=1"
			lacks_text "✔"
		done
	done
}

@test "check_target: a bad or unset PRACTICE is refused for either repo, as is an unset repo" {
	local repo practice
	for repo in "$PROD" "public.ecr.aws/$SANDBOX_PATH"; do
		for practice in True TRUE ""; do
			PUBLIC_REPO=$repo PRACTICE=$practice lib check_target
			has_line "✘ PRACTICE must be true or false, not $(printf '%q' "$practice")"
			has_line "rc=1"
			lacks_text "✔"
		done
		unset PRACTICE
		PUBLIC_REPO=$repo lib check_target
		has_line "✘ PRACTICE must be true or false, not ''"
		has_line "rc=1"
		lacks_text "✔"
	done

	PRACTICE=false lib check_target
	has_line "✘ PUBLIC_REPO is not set"
	has_line "rc=1"
	lacks_text "✔"
}

# --- check_staging_repo_name -------------------------------------------------------------------------------------

@test "check_staging_repo_name: a real run must use ascp, a practice run anything else" {
	PRACTICE=false lib check_staging_repo_name ascp
	expect_eq "$output" "rc=0"
	PRACTICE=true lib check_staging_repo_name ascp-practice
	expect_eq "$output" "rc=0"

	PRACTICE=true lib check_staging_repo_name ascp
	has_line "✘ a practice run must not use the real staging repo ascp"
	has_line "rc=1"
	local name
	for name in ascp-practice ascp-x xascp ascp2; do
		PRACTICE=false lib check_staging_repo_name "$name"
		has_line "✘ a real run must use the staging repo ascp, not $name"
		has_line "rc=1"
	done
}

@test "check_staging_repo_name: an empty name, or a bad or unset PRACTICE, is refused" {
	local practice
	for practice in true false; do
		PRACTICE=$practice lib check_staging_repo_name ""
		has_line "✘ the staging repo name is empty"
		has_line "rc=1"
		PRACTICE=$practice lib check_staging_repo_name
		has_line "✘ the staging repo name is empty"
		has_line "rc=1"
	done
	for practice in True TRUE ""; do
		PRACTICE=$practice lib check_staging_repo_name ascp
		has_line "✘ PRACTICE must be true or false, not $(printf '%q' "$practice")"
		has_line "rc=1"
	done
	unset PRACTICE
	lib check_staging_repo_name ascp
	has_line "✘ PRACTICE must be true or false, not ''"
	has_line "rc=1"
}

# --- check_platforms ---------------------------------------------------------------------------------------------

# platforms <name> <jq filter on the good index> : writes that index and runs check_platforms on it.
platforms() {
	jq -c "$2" "$GOOD_INDEX" >"$BATS_TEST_TMPDIR/$1.json"
	lib check_platforms "$BATS_TEST_TMPDIR/$1.json" the-index
}

@test "check_platforms: amd64 + arm64 passes, as does arm64/v8" {
	platforms good .
	has_line "✔ platforms: linux/amd64 linux/arm64"
	has_line "rc=0"
	platforms v8 '(.manifests[] | select(.platform.architecture == "arm64") | .platform.variant) = "v8"'
	has_line "✔ platforms: linux/amd64 linux/arm64/v8"
	has_line "rc=0"
}

@test "check_platforms: the attestation entries of provenance and the SBOM are skipped" {
	# The recorded public 3.1.4 index: 2 platforms + their 2 attestation entries (unknown/unknown).
	lib check_platforms "$FIXTURES/index-public-3.1.4.json" the-index
	has_line "✔ platforms: linux/amd64 linux/arm64"
	has_line "rc=0"
}

@test "check_platforms: an attestation entry can't stand in for an image, and an unmarked unknown/unknown fails" {
	# Drops the real amd64 image and relabels both attestations as linux/amd64.
	jq -c 'del(.manifests[] | select(.platform.architecture == "amd64")) | (.manifests[] | select(.annotations."vnd.docker.reference.type" == "attestation-manifest")
		| .platform) |= {os: "linux", architecture: "amd64"}' "$FIXTURES/index-public-3.1.4.json" \
		>"$BATS_TEST_TMPDIR/relabelled.json"
	lib check_platforms "$BATS_TEST_TMPDIR/relabelled.json" the-index
	has_line "✘ expected exactly linux/amd64 and linux/arm64, found: attestation:linux/amd64 attestation:linux/amd64 linux/arm64"
	has_line "rc=1"
	platforms unmarked '.manifests += [{platform: {os: "unknown", architecture: "unknown"}}]'
	has_line "✘ expected exactly linux/amd64 and linux/arm64, found: linux/amd64 linux/arm64 unknown/unknown"
	has_line "rc=1"
}

@test "check_platforms: anything else fails with the platforms it found" {
	platforms single '.manifests |= map(select(.platform.architecture == "amd64"))'
	has_line "✘ expected exactly linux/amd64 and linux/arm64, found: linux/amd64"
	platforms v7 '(.manifests[] | select(.platform.architecture == "arm64") | .platform.variant) = "v7"'
	has_line "✘ expected exactly linux/amd64 and linux/arm64, found: linux/amd64 linux/arm64/v7"
	platforms amd64v2 '(.manifests[] | select(.platform.architecture == "amd64") | .platform.variant) = "v2"'
	has_line "✘ expected exactly linux/amd64 and linux/arm64, found: linux/amd64/v2 linux/arm64"
	platforms empty '.manifests = []'
	has_line "✘ expected exactly linux/amd64 and linux/arm64, found: nothing"
	platforms twice '.manifests += .manifests'
	has_line "✘ expected exactly linux/amd64 and linux/arm64, found: linux/amd64 linux/amd64 linux/arm64 linux/arm64"
	has_line "rc=1"
}

@test "check_platforms: an index it can't read fails, as does one entry posing as two or an entry with no platform" {
	printf '<html>not json</html>' >"$BATS_TEST_TMPDIR/not-json"
	lib check_platforms "$BATS_TEST_TMPDIR/not-json" the-index
	has_line "✘ could not read the platforms of the-index"
	has_line "rc=1"
	platforms posing '.manifests = [.manifests[0] | .platform.architecture = "amd64 linux/arm64"]'
	has_line "✘ could not read the platforms of the-index"
	has_line "rc=1"
	platforms tab '.manifests[0].platform.os = "linux\tx"'
	has_line "✘ could not read the platforms of the-index"
	platforms platform-text '.manifests[0].platform = "linux/amd64"'
	has_line "✘ could not read the platforms of the-index"
	platforms variant-number '.manifests[1].platform.variant = 8'
	has_line "✘ could not read the platforms of the-index"
	platforms no-manifests 'del(.manifests)'
	has_line "✘ could not read the platforms of the-index"
	has_line "rc=1"
	lacks_text "✔"
	# amd64 and arm64 are both there; only the extra entry has no platform.
	platforms extra-no-platform '.manifests += [.manifests[0] | del(.platform)]'
	has_line "✘ could not read the platforms of the-index"
	has_line "rc=1"
	lacks_text "✔"
}

# --- crane_read --------------------------------------------------------------------------------------------------

READ_DIGEST=sha256:2222222222222222222222222222222222222222222222222222222222222222

# Sets up the reply "good": crane digest printing READ_DIGEST.
good_reply() {
	echo "$READ_DIGEST" >"$BATS_TEST_TMPDIR/digest"
	read_reply good "$BATS_TEST_TMPDIR/digest"
}

# crane_read of the 3.1.5 tag's digest, into $BATS_TEST_TMPDIR/out.
read_digest() { lib crane_read "$BATS_TEST_TMPDIR/out" digest "$PROD:3.1.5"; }

@test "crane_read: a read that works runs crane once, anonymously, within the time limit" {
	good_reply
	read_route digest:3.1.5 good
	# Long enough that the 60 s limit per call, not the time left, bounds the call.
	export REGISTRY_DEADLINE=300
	read_digest
	has_line "rc=0"
	expect_eq "$(cat "$BATS_TEST_TMPDIR/out")" "$READ_DIGEST"
	expect_eq "$(read_calls digest:3.1.5)" 1
	expect_eq "$(cat "$FAKE_DIR/timeout.calls")" "60 crane digest $PROD:3.1.5"
	expect_eq "$(cat "$FAKE_DIR/crane.docker-config")" "$REGISTRY_WORK_DIR/anonymous-docker-config"
}

@test "crane_read: any other failure is retried until crane works" {
	good_reply
	read_route digest:3.1.5 unknown,throttled,head-refused-then-throttled,short-config,other-host-refused,refusal-in-text,good
	read_digest
	has_line "rc=0"
	expect_eq "$(read_calls digest:3.1.5)" 7
	has_line "  Error: GET https://public.ecr.aws/v2/x/y/manifests/z: MANIFEST_UNKNOWN: Requested image not found"
	has_line "  Error: GET https://public.ecr.aws/v2/x/y/manifests/z: TOOMANYREQUESTS: Rate exceeded"
	has_line "  crane digest $PROD:3.1.5 failed (exit 1), retrying in 0 s"
}

@test "crane_read: with --absent-ok, a missing tag is answered at once with status 3, other failures as before" {
	good_reply
	read_route digest:3.1.5 unknown,good
	lib crane_read --absent-ok "$BATS_TEST_TMPDIR/out" digest "$PROD:3.1.5"
	has_line "rc=3"
	expect_eq "$(read_calls digest:3.1.5)" 1
	expect_eq "$(cat "$BATS_TEST_TMPDIR/out")" ""
	lacks_text "MANIFEST_UNKNOWN"

	# Anything else is still retried, or final.
	read_route digest:3.1.5 throttled,good
	: >"$FAKE_DIR/crane.keys"
	lib crane_read --absent-ok "$BATS_TEST_TMPDIR/out" digest "$PROD:3.1.5"
	has_line "rc=0"
	expect_eq "$(read_calls digest:3.1.5)" 2
	expect_eq "$(cat "$BATS_TEST_TMPDIR/out")" "$READ_DIGEST"
	read_route digest:3.1.5 denied
	: >"$FAKE_DIR/crane.keys"
	lib crane_read --absent-ok "$BATS_TEST_TMPDIR/out" digest "$PROD:3.1.5"
	has_line "rc=1"
	expect_eq "$(read_calls digest:3.1.5)" 1
}

@test "crane_read: a lasting failure stops at the deadline and shows crane's last error" {
	read_route digest:3.1.5 unknown
	# Real pauses: the first (2 s, plus the 5 s floor) fits in the 10 s with time to spare, the second (4 s) doesn't.
	export REGISTRY_RETRY_SCALE=1 REGISTRY_DEADLINE=10
	read_digest
	has_line "rc=75"
	expect_eq "$(read_calls digest:3.1.5)" 2
	has_line "  crane digest $PROD:3.1.5 failed (exit 1), retrying in 2 s"
	has_line "  crane digest $PROD:3.1.5 failed (exit 1); no time left to retry"
	has_line "  Error: GET https://public.ecr.aws/v2/x/y/manifests/z: MANIFEST_UNKNOWN: Requested image not found"
}

@test "crane_read: a refusal, a missing repo or a digest mismatch is not retried" {
	local reply
	good_reply
	for reply in denied ls-denied unauthorized forbidden no-repo other-manifest other-config; do
		read_route digest:3.1.5 "$reply,good"
		: >"$FAKE_DIR/crane.keys"
		read_digest
		has_line "rc=1"
		expect_eq "$(read_calls digest:3.1.5)" 1
		has_line "  $(cat "$FAKE_DIR/crane/$reply.err")"
		has_line "  crane digest $PROD:3.1.5 failed in a way a retry won't fix; not retrying"
	done
}

@test "crane_read: a deadline or retry scale that is not a whole number is refused" {
	local value
	for value in x 1.5 -1 08 0600; do
		export REGISTRY_DEADLINE=$value
		read_digest
		has_line "rc=1"
		has_line "  REGISTRY_DEADLINE must be a whole number of seconds"
		export REGISTRY_DEADLINE=20 REGISTRY_RETRY_SCALE=$value
		read_digest
		has_line "rc=1"
		has_line "  REGISTRY_RETRY_SCALE must be a whole number"
		export REGISTRY_RETRY_SCALE=0
	done
	export REGISTRY_DEADLINE=""
	read_digest
	has_line "rc=1"
	expect_eq "$(read_calls digest:3.1.5)" 0
}

@test "crane_read: with no time left, crane is not run" {
	export REGISTRY_DEADLINE=0
	read_digest
	has_line "rc=75"
	has_line "  no time left to run crane digest $PROD:3.1.5"
	expect_eq "$(read_calls digest:3.1.5)" 0
}

@test "crane_read: uses its own empty Docker config, not a saved login the caller has" {
	local saved="$BATS_TEST_TMPDIR/saved-login" login='{"auths":{"public.ecr.aws":{"auth":"bWFkZS11cDptYWRlLXVw"}}}'
	mkdir -p "$saved"
	echo "$login" >"$saved/config.json"
	# The fake fails the test if crane runs with DOCKER_AUTH_CONFIG or REGISTRY_AUTH_FILE set.
	export DOCKER_CONFIG=$saved REGISTRY_AUTH_FILE="$saved/config.json" DOCKER_AUTH_CONFIG=$login
	good_reply
	read_route digest:3.1.5 good
	read_digest
	has_line "rc=0"
	# The fake checks that this directory holds only a config.json of {}.
	expect_eq "$(cat "$FAKE_DIR/crane.docker-config")" "$REGISTRY_WORK_DIR/anonymous-docker-config"
}
