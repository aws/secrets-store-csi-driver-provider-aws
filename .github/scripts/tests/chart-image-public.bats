#!/usr/bin/env bats
#
# Tests for chart-image-public.sh, the chart release's preflight. The fake crane (fake-bin/) answers the anonymous
# `crane digest` read and checks that it runs with an empty Docker config (no logins).

load test_helper

SCRIPT="$SCRIPTS_DIR/chart-image-public.sh"
PROD=public.ecr.aws/aws-secrets-manager/secrets-store-csi-driver-provider-aws

setup() {
	common_setup
	reads_setup
	export REGISTRY_DEADLINE=20
	export TMPDIR="$BATS_TEST_TMPDIR/tmp"
	mkdir -p "$TMPDIR"
	export IMAGE_REPO=$PROD IMAGE_TAG=3.1.4
	printf 'sha256:%064d\n' 0 >"$BATS_TEST_TMPDIR/digest"
	read_reply digest "$BATS_TEST_TMPDIR/digest"
}

teardown() {
	common_teardown
}

check() {
	run bash "$SCRIPT"
}

@test "passes when the tag's digest reads anonymously" {
	read_route digest:3.1.4 digest
	check
	expect_status 0
	has_line "✔ $PROD:3.1.4 is public"
	expect_eq "$(cat "$FAKE_DIR/crane.calls")" "digest $PROD:3.1.4"
}

@test "a throttled read is retried, then passes" {
	read_route digest:3.1.4 throttled,digest
	check
	expect_status 0
	has_line "✔ $PROD:3.1.4 is public"
	expect_eq "$(read_calls digest:3.1.4)" 2
}

@test "a tag that is not found fails at once: not published" {
	read_route digest:3.1.4 unknown
	check
	expect_status 1
	has_line "::error::$PROD:3.1.4 is not published: release the image first, then the chart"
	expect_eq "$(read_calls digest:3.1.4)" 1
	lacks_text "✔"
}

@test "a reply that is not a digest fails" {
	printf 'not-a-digest\n' >"$BATS_TEST_TMPDIR/odd"
	read_reply odd "$BATS_TEST_TMPDIR/odd"
	read_route digest:3.1.4 odd
	check
	expect_status 1
	has_line "::error::could not read $PROD:3.1.4 (unexpected reply)"
	lacks_text "✔"
}

@test "no crane fails at once, before any request" {
	local tool path_dir="$BATS_TEST_TMPDIR/no-crane-bin"
	mkdir -p "$path_dir"
	# Only the tools the script runs before the check, so no crane is found on any machine. The exact error line is
	# checked, so a tool missing from this list can't make the test pass by accident.
	for tool in bash dirname; do
		ln -s "$(command -v "$tool")" "$path_dir/$tool"
	done
	PATH=$path_dir check
	expect_status 1
	has_line "::error::crane is not installed (it reads the image)"
	expect_eq "$(count_lines "$FAKE_DIR/crane.calls")" 0
}

@test "a refused read or a missing repo fails at once: anonymous pulls can't be confirmed" {
	local reply
	for reply in denied unauthorized forbidden no-repo; do
		read_route digest:3.1.4 "$reply"
		: >"$FAKE_DIR/crane.keys"
		check
		expect_status 1
		has_line "::error::could not confirm $PROD:3.1.4 can be pulled anonymously (see the error above)"
		expect_eq "$(read_calls digest:3.1.4)" 1
		lacks_text "✔"
	done
}

@test "an error a retry might fix, lasting past the deadline, fails: out of time" {
	export REGISTRY_RETRY_SCALE=1 REGISTRY_DEADLINE=10
	read_route digest:3.1.4 throttled
	check
	expect_status 1
	has_line "::error::ran out of time reading $PROD:3.1.4 (see the error above)"
	lacks_text "✔"
}

@test "refuses any repo but the production one, before any request" {
	local repo
	for repo in "" public.ecr.aws/example-sandbox/secrets-store-csi-driver-provider-aws "$PROD/" \
		"${PROD}x" "docker.io/aws-secrets-manager/secrets-store-csi-driver-provider-aws"; do
		IMAGE_REPO=$repo check
		expect_status 1
		has_line "::error::values.yaml image.repository is $(printf '%q' "$repo"), not the production repo $PROD"
	done
	expect_eq "$(count_lines "$FAKE_DIR/crane.calls")" 0
}

@test "refuses any tag that is not X.Y.Z, before any request" {
	local tag
	for tag in "" v3.1.4 3.1 03.1.4 latest 3.1.4-rc1 "3.1.4 " ../../other/manifests/x $'3.1.4\nevil'; do
		IMAGE_TAG=$tag check
		expect_status 1
		has_line "::error::values.yaml image.tag $(printf '%q' "$tag") is not a version (X.Y.Z)"
	done
	expect_eq "$(count_lines "$FAKE_DIR/crane.calls")" 0
}
