#!/usr/bin/env bats
#
# Tests for publish-image.sh (the Release workflow's steps that publish the tested image to ECR Public). Fake aws,
# crane and curl (fake-bin/) answer from per-test replies, so no test touches AWS or a registry. The account IDs
# are the AWS documentation's example accounts.

load test_helper

SCRIPT="$SCRIPTS_DIR/publish-image.sh"
STAGING_ACCOUNT=111122223333
PUBLISH_ACCOUNT=444455556666
STAGING_REGISTRY=$STAGING_ACCOUNT.dkr.ecr.us-west-2.amazonaws.com
STAGING_REPO=$STAGING_REGISTRY/ascp
PROD=public.ecr.aws/aws-secrets-manager/secrets-store-csi-driver-provider-aws
SANDBOX=public.ecr.aws/example-sandbox/secrets-store-csi-driver-provider-aws
PULL_ARN=arn:aws:iam::$STAGING_ACCOUNT:role/ExamplePullRole
PUBLISH_ARN=arn:aws:iam::$PUBLISH_ACCOUNT:role/ExamplePublishRole
OTHER_DIGEST=sha256:1111111111111111111111111111111111111111111111111111111111111111
TIMEOUTS="--output json --cli-read-timeout 30 --cli-connect-timeout 10"
PUBLIC_ARGS="--registry-id $PUBLISH_ACCOUNT --repository-name secrets-store-csi-driver-provider-aws --region us-east-1"
LABEL=com.amazonaws.secrets-store-csi-driver-provider-aws.release.mode
CRANE_X86_64_URL=https://github.com/google/go-containerregistry/releases/download/v0.22.1/go-containerregistry_Linux_x86_64.tar.gz
CRANE_ARM64_URL=https://github.com/google/go-containerregistry/releases/download/v0.22.1/go-containerregistry_Linux_arm64.tar.gz

setup() {
	common_setup
	mkdir -p "$FAKE_DIR/aws" "$FAKE_DIR/crane" "$FAKE_DIR/fixtures"
	local file
	for file in aws.routes aws.calls aws.keys aws-public.calls order.log crane.routes crane.calls crane.keys \
		crane.docker-config routes curl.calls; do
		: >"$FAKE_DIR/$file"
	done
	export RUNNER_TEMP="$BATS_TEST_TMPDIR/runner-temp" HOME="$BATS_TEST_TMPDIR/home" TMPDIR="$BATS_TEST_TMPDIR/tmp"
	mkdir -p "$RUNNER_TEMP" "$HOME" "$TMPDIR"
	unset DOCKER_CONFIG

	# The recorded public 3.1.4 index without its 2 attestation entries: the 2-platform index the build pushes.
	GOOD_INDEX="$BATS_TEST_TMPDIR/good-index.json"
	jq -c '.manifests |= map(select(.platform.os != "unknown"))' "$FIXTURES/index-public-3.1.4.json" |
		tr -d '\n' >"$GOOD_INDEX"
	export DIGEST="sha256:$(digest_of "$GOOD_INDEX")"

	export PRACTICE=true PUBLIC_REPO=$SANDBOX VERSION_TAGS="rehearsal-7 rehearsal-7-linux-amd64 rehearsal-7-linux-arm64"
	export IMAGE_REPO=$STAGING_REPO STAGING_PULL_ROLE_ARN=$PULL_ARN PUBLISH_ROLE_ARN=$PUBLISH_ARN
	export PUBLISH_ACCOUNT_ID=$PUBLISH_ACCOUNT AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=5 REGISTRY_RETRY_SCALE=0
	unset $CREDENTIAL_VARS
	export AWS_ACCESS_KEY_ID=AKIAPUBLISHMARKER AWS_SECRET_ACCESS_KEY=SECRETPUBLISHMARKER
	export AWS_SESSION_TOKEN=TOKENPUBLISHMARKER
	export STAGING_PULL_ACCESS_KEY_ID=AKIAPULLMARKER STAGING_PULL_SECRET_ACCESS_KEY=SECRETPULLMARKER
	export STAGING_PULL_SESSION_TOKEN=TOKENPULLMARKER
	export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output" GITHUB_PATH="$BATS_TEST_TMPDIR/github_path"
	export RUNNER_ARCH=X64
	: >"$GITHUB_OUTPUT"
	: >"$GITHUB_PATH"
}

teardown() {
	common_teardown
}

publish() {
	run bash "$SCRIPT" "$@"
}

digest_of() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{ print $1 }'
	else
		shasum -a 256 "$1" | awk '{ print $1 }'
	fi
}

has_text() {
	if [[ "$output" != *"$1"* ]]; then
		printf 'missing text: %s\noutput:\n%s\n' "$1" "$output"
		return 1
	fi
}

# The three version tags, in order.
tags() { echo "$VERSION_TAGS"; }

real_run() {
	export PRACTICE=false PUBLIC_REPO=$PROD VERSION_TAGS="3.1.5 3.1.5-linux-amd64 3.1.5-linux-arm64"
	export STAGING_PULL_ROLE_ARN=arn:aws:iam::$STAGING_ACCOUNT:role/ExampleProdPullRole
}

# --- fake aws replies --------------------------------------------------------------------------------------------

# set_route <aws|crane> <key> <reply>[,<reply>...] : replaces any earlier route for the key in that fake's routes.
set_route() {
	local routes="$FAKE_DIR/$1.routes"
	awk -v key="$2" '$1 != key' "$routes" >"$routes.new"
	echo "$2 $3" >>"$routes.new"
	mv "$routes.new" "$routes"
}

aws_route() { set_route aws "$@"; }

aws_reply() { printf '%s\n' "$2" >"$FAKE_DIR/aws/$1.out"; }

# aws_error <name> <ErrorName> <Operation> <message> : a service error in the recorded CLI v2 format, exit 254.
aws_error() {
	printf '\naws: [ERROR]: An error occurred (%s) when calling the %s operation: %s\n' "$2" "$3" "$4" \
		>"$FAKE_DIR/aws/$1.err"
	echo 254 >"$FAKE_DIR/aws/$1.exit"
}

# public_found <name> <digest> : ecr-public describe-images finds one image with that digest.
public_found() {
	aws_reply "$1" "$(jq -n --arg d "$2" --arg a "$PUBLISH_ACCOUNT" '
		{imageDetails: [{registryId: $a, repositoryName: "secrets-store-csi-driver-provider-aws", imageDigest: $d,
			imageTags: ["some-tag"], imageSizeInBytes: 1607,
			imageManifestMediaType: "application/vnd.oci.image.index.v1+json"}]}')"
}

# The replies every test can name: absent, ours (DIGEST) and foreign (OTHER_DIGEST).
public_replies() {
	aws_error absent ImageNotFoundException DescribeImages \
		"The image with imageId {imageDigest:'null', imageTag:'x'} does not exist within the repository"
	public_found ours "$DIGEST"
	public_found foreign "$OTHER_DIGEST"
}

# tag_route <tag> <reply>[,<reply>...] : the replies to describe-images for one public tag, in call order.
tag_route() { aws_route "public:describe-images:imageTag=$1" "$2"; }

# staging_tags <tag>... : the staging repo's describe-images by DIGEST finds these tags on it.
staging_tags() {
	aws_reply staging-digest "$(jq -n --arg d "$DIGEST" --arg a "$STAGING_ACCOUNT" '
		{imageDetails: [{registryId: $a, repositoryName: "ascp", imageDigest: $d, imageTags: $ARGS.positional,
			imageManifestMediaType: "application/vnd.oci.image.index.v1+json"}]}' --args "$@")"
	aws_route "describe-images:imageDigest=$DIGEST" staging-digest
}

# --- fake crane replies ------------------------------------------------------------------------------------------

crane_route() { set_route crane "$@"; }

# route <url> <fixture>[,<fixture>...] : a reply for the fake curl (the crane download).
route() { echo "$1 $2" >>"$FAKE_DIR/routes"; }

# crane_config <mode label value> [<arm64 value>] : both platforms' image configs carry this mode label ("" for
# none), or the arm64 one carries the second value if given.
crane_config() {
	local arch value
	for arch in amd64 arm64; do
		value=$1
		if [[ "$arch" == arm64 && $# -ge 2 ]]; then
			value=$2
		fi
		if [[ -n "$value" ]]; then
			jq -n --arg a "$arch" --arg k "$LABEL" --arg v "$value" \
				'{architecture: $a, os: "linux", config: {Labels: {($k): $v}}}' >"$FAKE_DIR/crane/config-$arch.out"
		else
			jq -n --arg a "$arch" '{architecture: $a, os: "linux", config: {}}' >"$FAKE_DIR/crane/config-$arch.out"
		fi
		crane_route "config:linux/$arch" "config-$arch"
	done
}

# Routes for a run that passes: both logins, the mode check, crane writes that succeed, and the
# published manifest that is the good index. Every version tag is absent, then reads back as ours.
good_routes() {
	local tag mode=practice stage_tag
	stage_tag=${VERSION_TAGS%% *}
	if [[ "$PRACTICE" == false ]]; then
		mode=real
	fi
	public_replies
	aws_reply pull-password PULLPASSWORDMARKER
	aws_route get-login-password pull-password
	aws_reply public-password PUBLICPASSWORDMARKER
	aws_route public:get-login-password public-password
	staging_tags "$stage_tag-testing" "$stage_tag"
	crane_config "$mode"
	: >"$FAKE_DIR/crane/ok.out"
	for tag in $(tags); do
		tag_route "$tag" absent,ours
		crane_route "copy:$tag" ok
	done
	cp "$GOOD_INDEX" "$FAKE_DIR/crane/manifest.out"
	crane_route manifest manifest
}

# --- call logs ---------------------------------------------------------------------------------------------------

# The crane writes (copies), as "copy <tag>".
crane_writes() {
	awk '$1 == "copy" { n = split($3, a, ":"); print "copy " a[n] }' "$FAKE_DIR/crane.calls"
}

public_describes() { grep -c "^ecr-public describe-images " "$FAKE_DIR/aws-public.calls" || true; }

# Nothing in the public repo was read: no tag lookup and no manifest read (the logins are allowed).
expect_no_public_reads() {
	expect_eq "$(public_describes)" 0
	expect_eq "$(grep -c '^manifest ' "$FAKE_DIR/crane.calls" || true)" 0
}
describes_of() { grep -c "^ecr-public describe-images .* imageTag=$1 " "$FAKE_DIR/aws-public.calls" || true; }

# order.log, one short line per call: "aws <service> <operation> [image id] key=<key>" or "crane <sub> <last arg>".
order_summary() {
	awk '
		$1 == "aws" {
			id = ""
			for (i = 4; i <= NF; i++) if ($i ~ /^image(Tag|Digest)=/) id = " " $i
			print "aws " $2 " " $3 id " " $NF
			next
		}
		$1 == "crane" && $2 == "auth" { print "crane login " $4; next }
		$1 == "crane" { print "crane " $2 " " $NF }
	' "$FAKE_DIR/order.log"
}

# No temporary DOCKER_CONFIG left, nothing in ~/.docker, and no temp directory left.
expect_clean() {
	expect_eq "$(find "$RUNNER_TEMP" -mindepth 1 -maxdepth 1 -name 'dc.*' | wc -l | tr -d ' ')" 0
	expect_eq "$(find "$TMPDIR" -mindepth 1 | wc -l | tr -d ' ')" 0
	if [[ -e "$HOME/.docker" ]]; then
		echo "~/.docker was written"
		return 1
	fi
}

# --- no-env-credentials ------------------------------------------------------------------------------------------

@test "no-env-credentials: passes with no AWS credentials in the environment" {
	unset $CREDENTIAL_VARS
	publish no-env-credentials
	expect_status 0
	has_line "✔ no AWS credentials in the job environment"
}

@test "no-env-credentials: each AWS credential setting, even empty, fails" {
	local name
	for name in $CREDENTIAL_VARS; do
		unset $CREDENTIAL_VARS
		export "$name="
		publish no-env-credentials
		expect_status 1
		has_line "✘ $name is set in the job environment"
		has_line "✘ AWS credentials must reach steps only through step outputs (check output-env-credentials)"
	done
}

# --- role-accounts -----------------------------------------------------------------------------------------------

@test "role-accounts: writes both accounts" {
	publish role-accounts
	expect_status 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" "publishAccountId=$PUBLISH_ACCOUNT
pullAccountId=$STAGING_ACCOUNT"
	has_line "✔ publish role in account $PUBLISH_ACCOUNT, pull role in account $STAGING_ACCOUNT"
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
}

@test "role-accounts: anything but a role ARN is refused and nothing is written" {
	local arn name
	for name in PUBLISH_ROLE_ARN STAGING_PULL_ROLE_ARN; do
		for arn in "" "arn:aws:iam::$PUBLISH_ACCOUNT:user/someone" "arn:aws-cn:iam::$PUBLISH_ACCOUNT:role/x" \
			"arn:aws:iam::12345:role/x" "arn:aws:sts::$PUBLISH_ACCOUNT:assumed-role/x/y" \
			"arn:aws:iam::$PUBLISH_ACCOUNT:role/" "arn:aws:iam::$PUBLISH_ACCOUNT:role/x
y" " arn:aws:iam::$PUBLISH_ACCOUNT:role/x"; do
			setup
			export "$name=$arn"
			publish role-accounts
			expect_status 1
			lacks_text "✔"
			expect_eq "$(cat "$GITHUB_OUTPUT")" ""
		done
	done
}

# --- install-crane -----------------------------------------------------------------------------------------------

@test "install-crane: a download that doesn't match the pinned sha256 is refused and nothing is installed" {
	local arch url
	for arch in X64:$CRANE_X86_64_URL ARM64:$CRANE_ARM64_URL; do
		setup
		export RUNNER_ARCH=${arch%%:*}
		url=${arch#*:}
		printf 'not the crane release' >"$FAKE_DIR/fixtures/tampered.download"
		route "$url" tampered
		publish install-crane
		expect_status 1
		has_text "✘ the crane v0.22.1 download hashes to $(digest_of "$FAKE_DIR/fixtures/tampered.download"), not the pinned "
		expect_eq "$(cat "$FAKE_DIR/curl.calls")" "120 $url"
		expect_eq "$(cat "$GITHUB_PATH")" ""
		if [[ -e "$RUNNER_TEMP/bin/crane" ]]; then
			echo "crane was installed"
			return 1
		fi
		expect_clean
	done
}

@test "install-crane: a failed download fails" {
	local reply
	for reply in neterror http404; do
		setup
		route "$CRANE_X86_64_URL" "$reply"
		publish install-crane
		expect_status 1
		has_line "✘ could not download $CRANE_X86_64_URL (curl exit $([[ $reply == neterror ]] && echo 6 || echo 22))"
		expect_eq "$(cat "$GITHUB_PATH")" ""
		if [[ -e "$RUNNER_TEMP/bin/crane" ]]; then
			echo "crane was installed"
			return 1
		fi
		expect_clean
	done
}

@test "install-crane: an unknown runner arch fails before any download" {
	local arch
	for arch in X86 ARM x64; do
		setup
		export RUNNER_ARCH=$arch
		publish install-crane
		expect_status 1
		has_line "✘ no pinned crane for RUNNER_ARCH $arch (only X64 and ARM64)"
		expect_eq "$(count_lines "$FAKE_DIR/curl.calls")" 0
		expect_clean
	done
	setup
	export RUNNER_ARCH=""
	publish install-crane
	expect_status 1
	has_line "✘ RUNNER_ARCH is not set"
	expect_eq "$(count_lines "$FAKE_DIR/curl.calls")" 0
}

# pinned_copy <tarball> : a copy of the scripts whose x86_64 pin is <tarball>'s sha256, so the install path can run on
# a made-up release. Only the copy changes; the real pin has no override.
pinned_copy() {
	local copy="$BATS_TEST_TMPDIR/pinned-scripts"
	mkdir -p "$copy"
	cp "$SCRIPTS_DIR/publish-image.sh" "$SCRIPTS_DIR/registry-lib.sh" "$copy/"
	edit_file "$copy/publish-image.sh" "s/^readonly CRANE_SHA256_X86_64=.*/readonly CRANE_SHA256_X86_64=$(digest_of "$1")/"
	grep -qxF "readonly CRANE_SHA256_X86_64=$(digest_of "$1")" "$copy/publish-image.sh"
	SCRIPT="$copy/publish-image.sh"
}

@test "install-crane: a release that matches the pin is extracted into RUNNER_TEMP/bin and put on the PATH" {
	mkdir -p "$BATS_TEST_TMPDIR/release"
	printf '#!/bin/sh\necho fake crane\n' >"$BATS_TEST_TMPDIR/release/crane"
	tar -czf "$FAKE_DIR/fixtures/release.download" -C "$BATS_TEST_TMPDIR/release" crane
	pinned_copy "$FAKE_DIR/fixtures/release.download"
	route "$CRANE_X86_64_URL" release
	publish install-crane
	expect_status 0
	has_line "✔ installed crane v0.22.1 (Linux_x86_64, sha256 $(digest_of "$FAKE_DIR/fixtures/release.download")) into $RUNNER_TEMP/bin"
	expect_eq "$(cat "$GITHUB_PATH")" "$RUNNER_TEMP/bin"
	expect_eq "$("$RUNNER_TEMP/bin/crane")" "fake crane"
	expect_clean
}

@test "install-crane: a release with no crane file is refused" {
	mkdir -p "$BATS_TEST_TMPDIR/release"
	printf 'not crane\n' >"$BATS_TEST_TMPDIR/release/README"
	tar -czf "$FAKE_DIR/fixtures/release.download" -C "$BATS_TEST_TMPDIR/release" README
	pinned_copy "$FAKE_DIR/fixtures/release.download"
	route "$CRANE_X86_64_URL" release
	publish install-crane
	expect_status 1
	has_line "✘ could not extract crane from the v0.22.1 download"
	expect_eq "$(cat "$GITHUB_PATH")" ""
	expect_clean
}

# By hand only: LIVE=1 bats .github/scripts/tests
@test "live: install-crane downloads the pinned release for both arches and installs it" {
	if [[ "${LIVE:-0}" != 1 ]]; then
		skip "set LIVE=1 to download the real crane release"
	fi
	local arch
	for arch in X64 ARM64; do
		setup
		export PATH="${PATH#"$BATS_TEST_DIRNAME/fake-bin:"}" RUNNER_ARCH=$arch
		publish install-crane
		expect_status 0
		has_text "✔ installed crane v0.22.1 "
		expect_eq "$(cat "$GITHUB_PATH")" "$RUNNER_TEMP/bin"
		if [[ ! -f "$RUNNER_TEMP/bin/crane" || ! -x "$RUNNER_TEMP/bin/crane" ]]; then
			echo "crane is not installed as an executable file"
			return 1
		fi
		expect_clean
	done
}

# --- precheck-version-tags ---------------------------------------------------------------------------------------

@test "precheck: every tag free passes, after reading all three, with the publish credentials" {
	local tag
	public_replies
	for tag in $(tags); do
		tag_route "$tag" absent
	done
	publish precheck-version-tags
	expect_status 0
	has_line "✔ target $SANDBOX (practice run, not the production repo)"
	has_line "✔ rehearsal-7 is free"
	has_line "✔ rehearsal-7-linux-amd64 is free"
	has_line "✔ rehearsal-7-linux-arm64 is free"
	has_line "✔ all version tags are free or already on $DIGEST"
	expect_eq "$(cat "$FAKE_DIR/aws-public.calls")" "ecr-public describe-images $PUBLIC_ARGS --image-ids imageTag=rehearsal-7 $TIMEOUTS | retry=standard,5
ecr-public describe-images $PUBLIC_ARGS --image-ids imageTag=rehearsal-7-linux-amd64 $TIMEOUTS | retry=standard,5
ecr-public describe-images $PUBLIC_ARGS --image-ids imageTag=rehearsal-7-linux-arm64 $TIMEOUTS | retry=standard,5"
	expect_eq "$(order_summary | awk '{ print $NF }' | sort -u)" "key=AKIAPUBLISHMARKER"
	expect_eq "$(count_lines "$FAKE_DIR/crane.calls")" 0
	expect_clean
}

@test "precheck: tags already on the build digest pass (a re-run)" {
	public_replies
	tag_route rehearsal-7 ours
	tag_route rehearsal-7-linux-amd64 absent
	tag_route rehearsal-7-linux-arm64 ours
	publish precheck-version-tags
	expect_status 0
	has_line "✔ rehearsal-7 already points at $DIGEST"
	has_line "✔ rehearsal-7-linux-amd64 is free"
	has_line "✔ rehearsal-7-linux-arm64 already points at $DIGEST"
}

@test "precheck: a tag on another digest fails, whichever tag it is, after reading all three" {
	local foreign tag i
	for foreign in 1 2 3; do
		setup
		public_replies
		i=0
		for tag in $(tags); do
			i=$((i + 1))
			if ((i == foreign)); then
				tag_route "$tag" foreign
			else
				tag_route "$tag" absent
			fi
		done
		publish precheck-version-tags
		expect_status 1
		tag=$(tags | cut -d' ' -f"$foreign")
		has_line "✘ $tag already points at $OTHER_DIGEST, not $DIGEST"
		has_line "✘ nothing was written; public tags can't be moved by this workflow, so start a new practice run"
		lacks_text "✔ all version tags"
		expect_eq "$(public_describes)" 3
	done
}

@test "precheck: a real run with every X.Y.Z tag free passes" {
	local tag
	real_run
	public_replies
	for tag in $(tags); do
		tag_route "$tag" absent
	done
	publish precheck-version-tags
	expect_status 0
	has_line "✔ target $PROD (real run, the production repo)"
	has_line "✔ 3.1.5 is free"
	has_line "✔ 3.1.5-linux-amd64 is free"
	has_line "✔ 3.1.5-linux-arm64 is free"
	has_line "✔ all version tags are free or already on $DIGEST"
	expect_eq "$(public_describes)" 3
}

@test "precheck: a real run's tag on another digest says to release a new version" {
	real_run
	public_replies
	tag_route 3.1.5 foreign
	tag_route 3.1.5-linux-amd64 foreign
	tag_route 3.1.5-linux-arm64 absent
	publish precheck-version-tags
	expect_status 1
	has_line "✘ 3.1.5 already points at $OTHER_DIGEST, not $DIGEST"
	has_line "✘ 3.1.5-linux-amd64 already points at $OTHER_DIGEST, not $DIGEST"
	has_line "✘ nothing was written; a published version can't be replaced, so release a new version"
	lacks_text "start a new practice run"
}

@test "precheck: a reply without exactly one image with a digest fails" {
	local reply
	for reply in '{"imageDetails": []}' \
		'{"imageDetails": [{"imageDigest": "'"$DIGEST"'"}, {"imageDigest": "'"$OTHER_DIGEST"'"}]}' \
		'{"imageDetails": [{"imageDigest": 5}]}' '{"imageDetails": [{"imageDigest": "sha256:1"}]}'; do
		setup
		aws_reply odd "$reply"
		tag_route rehearsal-7 odd
		publish precheck-version-tags
		expect_status 1
		has_line "✘ could not read rehearsal-7 in $SANDBOX (unexpected reply)"
		lacks_text "free"
	done
}

@test "precheck: any other error fails, never 'free'" {
	aws_error denied AccessDeniedException DescribeImages "User is not authorized to perform ecr-public:DescribeImages"
	tag_route rehearsal-7 denied
	publish precheck-version-tags
	expect_status 1
	has_line "✘ could not read rehearsal-7 in $SANDBOX (exit 254)"
	lacks_text "free"
	expect_eq "$(public_describes)" 1
}

@test "precheck: a target of the wrong mode is refused before any AWS call" {
	export PUBLIC_REPO=$PROD
	publish precheck-version-tags
	expect_status 1
	has_line "✘ a practice run must not publish to the production repo $PROD"
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0

	setup
	real_run
	export PUBLIC_REPO=$SANDBOX
	publish precheck-version-tags
	expect_status 1
	has_line "✘ a real run must publish to $PROD, not $SANDBOX"
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
}

@test "precheck: version tags of the wrong shape or mode are refused before any AWS call" {
	local value
	for value in "rehearsal-7 rehearsal-7-linux-amd64" "rehearsal-7 rehearsal-7-linux-arm64 rehearsal-7-linux-amd64" \
		"rehearsal-7  rehearsal-7-linux-amd64 rehearsal-7-linux-arm64" \
		"rehearsal-7 rehearsal-7-linux-amd64 rehearsal-7-linux-arm64 latest" \
		"rehearsal-7-latest rehearsal-7-latest-linux-amd64 rehearsal-7-latest-linux-arm64"; do
		setup
		export VERSION_TAGS=$value
		publish precheck-version-tags
		expect_status 1
		expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
	done

	setup
	export VERSION_TAGS="3.1.5 3.1.5-linux-amd64 3.1.5-linux-arm64"
	publish precheck-version-tags
	expect_status 1
	has_line "✘ practice run, but the version tags 3.1.5 3.1.5-linux-amd64 3.1.5-linux-arm64 are not rehearsal-<run id> tags"
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0

	setup
	real_run
	export VERSION_TAGS="rehearsal-7 rehearsal-7-linux-amd64 rehearsal-7-linux-arm64"
	publish precheck-version-tags
	expect_status 1
	has_line "✘ real run, but the version tags rehearsal-7 rehearsal-7-linux-amd64 rehearsal-7-linux-arm64 are not X.Y.Z tags"
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
}

@test "precheck: a bad digest, or a bad or unset account or retry setting, is refused before any AWS call" {
	local setting
	for setting in DIGEST=sha256:abc DIGEST= PUBLISH_ACCOUNT_ID= PUBLISH_ACCOUNT_ID=12345 \
		"PUBLISH_ACCOUNT_ID=$PUBLISH_ACCOUNT " AWS_RETRY_MODE= AWS_MAX_ATTEMPTS=; do
		setup
		export "${setting?}"
		publish precheck-version-tags
		expect_status 1
		lacks_text "✔ all version tags"
		expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
	done
}

# --- copy-version-tags -------------------------------------------------------------------------------------------

@test "copy: a fresh practice run copies all three tags from staging in the fixed order and reads each one back" {
	good_routes
	publish copy-version-tags
	expect_status 0
	has_line "✔ using the pull role's own credentials"
	has_line "✔ $STAGING_REPO@$DIGEST is staged as rehearsal-7 and has no tags of the other mode"
	has_line "✔ both images are labelled $LABEL=practice"
	has_line "✔ platforms: linux/amd64 linux/arm64"
	has_line "✔ published $SANDBOX@$DIGEST as rehearsal-7 rehearsal-7-linux-amd64 rehearsal-7-linux-arm64"
	expect_eq "$(cat "$GITHUB_OUTPUT")" "publicRepo=$SANDBOX"
	expect_clean
	# Each aws call runs with the right role's credentials. The mode check comes after the staging login it
	# needs and before the first public write; each tag is re-checked right before its write and read back after.
	expect_eq "$(order_summary)" "aws ecr get-login-password key=AKIAPULLMARKER
crane login $STAGING_REGISTRY
aws ecr-public get-login-password key=AKIAPUBLISHMARKER
crane login public.ecr.aws
aws ecr describe-images imageDigest=$DIGEST key=AKIAPULLMARKER
crane config $STAGING_REPO@$DIGEST
crane config $STAGING_REPO@$DIGEST
aws ecr-public describe-images imageTag=rehearsal-7 key=AKIAPUBLISHMARKER
crane copy $SANDBOX:rehearsal-7
aws ecr-public describe-images imageTag=rehearsal-7 key=AKIAPUBLISHMARKER
aws ecr-public describe-images imageTag=rehearsal-7-linux-amd64 key=AKIAPUBLISHMARKER
crane copy $SANDBOX:rehearsal-7-linux-amd64
aws ecr-public describe-images imageTag=rehearsal-7-linux-amd64 key=AKIAPUBLISHMARKER
aws ecr-public describe-images imageTag=rehearsal-7-linux-arm64 key=AKIAPUBLISHMARKER
crane copy $SANDBOX:rehearsal-7-linux-arm64
aws ecr-public describe-images imageTag=rehearsal-7-linux-arm64 key=AKIAPUBLISHMARKER
crane manifest $SANDBOX@$DIGEST"
}

@test "copy: a real run copies the X.Y.Z tags to the production repo" {
	real_run
	good_routes
	publish copy-version-tags
	expect_status 0
	has_line "✔ target $PROD (real run, the production repo)"
	has_line "✔ $STAGING_REPO@$DIGEST is staged as 3.1.5 and has no tags of the other mode"
	has_line "✔ both images are labelled $LABEL=real"
	has_line "✔ published $PROD@$DIGEST as 3.1.5 3.1.5-linux-amd64 3.1.5-linux-arm64"
	expect_eq "$(grep '^copy ' "$FAKE_DIR/crane.calls")" "copy $STAGING_REPO@$DIGEST $PROD:3.1.5
copy $STAGING_REPO@$DIGEST $PROD:3.1.5-linux-amd64
copy $STAGING_REPO@$DIGEST $PROD:3.1.5-linux-arm64"
	expect_eq "$(grep '^manifest ' "$FAKE_DIR/crane.calls")" "manifest $PROD@$DIGEST"
	has_line "✔ platforms: linux/amd64 linux/arm64"
	expect_eq "$(cat "$GITHUB_OUTPUT")" "publicRepo=$PROD"
	expect_clean
}

@test "copy: every mix of absent and already-published tags writes only the absent ones (re-runs)" {
	local states state tag expected i
	for states in "absent absent absent" "ours absent absent" "absent ours absent" "absent absent ours" \
		"ours ours absent" "ours absent ours" "absent ours ours" "ours ours ours"; do
		setup
		good_routes
		expected="" i=0
		for state in $states; do
			i=$((i + 1))
			tag=$(tags | cut -d' ' -f"$i")
			if [[ "$state" == ours ]]; then
				tag_route "$tag" ours
			else
				expected="$expected${expected:+$'\n'}copy $tag"
			fi
		done
		publish copy-version-tags
		expect_status 0
		expect_eq "$(crane_writes)" "$expected"
		expect_eq "$(cat "$GITHUB_OUTPUT")" "publicRepo=$SANDBOX"
		expect_clean
	done
}

@test "copy: a tag on another digest at its re-check stops the run before that write" {
	good_routes
	tag_route rehearsal-7-linux-amd64 foreign
	publish copy-version-tags
	expect_status 1
	has_line "✘ rehearsal-7-linux-amd64 now points at $OTHER_DIGEST, not $DIGEST; stopping"
	expect_eq "$(crane_writes)" "copy rehearsal-7"
	expect_eq "$(describes_of rehearsal-7-linux-arm64)" 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	expect_clean
}

@test "copy: a foreign digest on read-back aborts at once, with no retry and no further write" {
	good_routes
	tag_route rehearsal-7 absent,foreign,ours
	publish copy-version-tags
	expect_status 1
	has_line "✘ after the write, rehearsal-7 points at $OTHER_DIGEST, not $DIGEST; stopping"
	expect_eq "$(describes_of rehearsal-7)" 2
	expect_eq "$(crane_writes)" "copy rehearsal-7"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	expect_clean
}

@test "copy: a tag that never reads back as the digest fails closed after 6 reads" {
	good_routes
	tag_route rehearsal-7 absent
	publish copy-version-tags
	expect_status 1
	has_line "✘ after 6 reads, rehearsal-7 still reads as absent, not $DIGEST"
	expect_eq "$(describes_of rehearsal-7)" 7
	expect_eq "$(crane_writes)" "copy rehearsal-7"
	expect_clean
}

@test "copy: a failed crane copy stops the run, with no read-back and no further write" {
	good_routes
	printf 'PUT https://public.ecr.aws/v2/x/manifests/rehearsal-7-linux-amd64: DENIED\n' >"$FAKE_DIR/crane/denied.err"
	echo 1 >"$FAKE_DIR/crane/denied.exit"
	crane_route copy:rehearsal-7-linux-amd64 denied
	publish copy-version-tags
	expect_status 1
	has_line "✘ could not copy $STAGING_REPO@$DIGEST to $SANDBOX:rehearsal-7-linux-amd64 (crane exit 1)"
	has_line "  PUT https://public.ecr.aws/v2/x/manifests/rehearsal-7-linux-amd64: DENIED"
	expect_eq "$(crane_writes)" "copy rehearsal-7
copy rehearsal-7-linux-amd64"
	expect_eq "$(describes_of rehearsal-7-linux-amd64)" 1
	expect_eq "$(describes_of rehearsal-7-linux-arm64)" 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	expect_clean
}

# An index with amd64 and arm64 passes the label check, so only the last look can catch its extra entries.
@test "copy: a published index with more than the two platforms fails after the writes" {
	local index="$BATS_TEST_TMPDIR/index.json"
	# The recorded index, with its 2 attestation entries.
	tr -d '\n' <"$FIXTURES/index-public-3.1.4.json" >"$index"
	export DIGEST="sha256:$(digest_of "$index")"
	good_routes
	cp "$index" "$FAKE_DIR/crane/manifest.out"
	publish copy-version-tags
	expect_status 1
	has_line "✘ expected exactly linux/amd64 and linux/arm64, found: linux/amd64 linux/arm64 unknown/unknown unknown/unknown"
	expect_eq "$(crane_writes)" "copy rehearsal-7
copy rehearsal-7-linux-amd64
copy rehearsal-7-linux-arm64"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	expect_clean
}

# An index without arm64 fails earlier: crane finds no arm64 image to read the label from. The error is crane
# v0.22.1's, from `crane config --platform linux/arm64` on an amd64-only index.
@test "copy: a source index without an arm64 image fails at the label check, before any public write" {
	local index="$BATS_TEST_TMPDIR/amd64-only.json" ref
	jq -c '.manifests |= map(select(.platform.architecture == "amd64"))' "$GOOD_INDEX" | tr -d '\n' >"$index"
	export DIGEST="sha256:$(digest_of "$index")"
	ref=$STAGING_REPO@$DIGEST
	good_routes
	printf 'Error: fetching config: reading image "%s": no child with platform linux/arm64 in index %s\n' "$ref" "$ref" \
		>"$FAKE_DIR/crane/no-arm64.err"
	echo 1 >"$FAKE_DIR/crane/no-arm64.exit"
	crane_route config:linux/arm64 no-arm64
	publish copy-version-tags
	expect_status 1
	has_line "✘ could not read the linux/arm64 image config of $ref (crane exit 1)"
	has_line "  Error: fetching config: reading image \"$ref\": no child with platform linux/arm64 in index $ref"
	expect_eq "$(crane_writes)" ""
	expect_no_public_reads
	expect_clean
}

@test "copy: the source digest must carry this run's stage tag, before any public write" {
	local tags
	# Only the -testing tag, or another run's stage tag.
	for tags in "rehearsal-7-testing" "rehearsal-8-testing rehearsal-8"; do
		setup
		good_routes
		staging_tags $tags
		publish copy-version-tags
		expect_status 1
		has_line "✘ $STAGING_REPO@$DIGEST doesn't carry the stage tag rehearsal-7 (tags: $tags )"
		expect_eq "$(crane_writes)" ""
		expect_no_public_reads
		expect_clean
	done
}

@test "copy: a practice run refuses a digest with a release tag, before any public write" {
	local tag
	for tag in 3.1.4 3.1.4-testing; do
		setup
		good_routes
		staging_tags rehearsal-7-testing rehearsal-7 "$tag"
		publish copy-version-tags
		expect_status 1
		has_line "✘ practice run, but $STAGING_REPO@$DIGEST has the release tag $tag"
		expect_eq "$(crane_writes)" ""
		expect_no_public_reads
		expect_clean
	done
}

@test "copy: a real run refuses a digest with a rehearsal tag, before any public write" {
	local tag
	for tag in rehearsal-7 rehearsal-7-testing; do
		setup
		real_run
		good_routes
		staging_tags 3.1.5-testing 3.1.5 "$tag"
		publish copy-version-tags
		expect_status 1
		has_line "✘ real run, but $STAGING_REPO@$DIGEST has the practice tag $tag"
		expect_eq "$(crane_writes)" ""
		expect_no_public_reads
		expect_clean
	done
}

@test "copy: the mode label must match the run's mode" {
	local label
	for label in real "" Practice; do
		setup
		good_routes
		crane_config "$label"
		publish copy-version-tags
		expect_status 1
		has_text "✘ practice run, but the linux/amd64 image's $LABEL label is"
		expect_eq "$(crane_writes)" ""
	done
}

@test "copy: a wrong or missing mode label on the arm64 image alone fails too, before any public write" {
	local label
	for label in real ""; do
		setup
		good_routes
		crane_config practice "$label"
		publish copy-version-tags
		expect_status 1
		has_line "✘ practice run, but the linux/arm64 image's $LABEL label is $(printf '%q' "$label")"
		expect_eq "$(crane_writes)" ""
		expect_no_public_reads
		expect_clean
	done

	setup
	real_run
	good_routes
	crane_config real practice
	publish copy-version-tags
	expect_status 1
	has_line "✘ real run, but the linux/arm64 image's $LABEL label is practice"
	expect_eq "$(crane_writes)" ""
	expect_no_public_reads
	expect_clean
}

@test "copy: a pull role outside the staging repo's account is refused before any call" {
	good_routes
	export STAGING_PULL_ROLE_ARN=arn:aws:iam::$PUBLISH_ACCOUNT:role/ExamplePullRole
	publish copy-version-tags
	expect_status 1
	has_line "✘ the pull role is in account $PUBLISH_ACCOUNT, but the staging repo is in $STAGING_ACCOUNT"
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
}

@test "copy: no credential or password reaches the output" {
	good_routes
	publish copy-version-tags
	expect_status 0
	lacks_text MARKER
}

@test "copy: each pull credential, missing or with whitespace, fails before any call" {
	local name value
	for name in STAGING_PULL_ACCESS_KEY_ID STAGING_PULL_SECRET_ACCESS_KEY STAGING_PULL_SESSION_TOKEN; do
		for value in "" "AKIA PULL"; do
			setup
			good_routes
			export "$name=$value"
			publish copy-version-tags
			expect_status 1
			lacks_text MARKER
			expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
		done
	done
}

# crane auth login only writes the config file, and succeeds even with an empty password, so a login fails when
# get-login-password fails, on the left of the pipe.
@test "copy: a failed get-login-password fails the login, and DOCKER_CONFIG is removed" {
	local key registry
	for key in get-login-password public:get-login-password; do
		setup
		good_routes
		aws_error no-password AccessDeniedException GetAuthorizationToken "User is not authorized"
		aws_route "$key" no-password
		registry=public.ecr.aws
		if [[ "$key" == get-login-password ]]; then
			registry=$STAGING_REGISTRY
		fi
		publish copy-version-tags
		expect_status 1
		has_line "✘ could not log in to $registry (exit 254)"
		has_text "An error occurred (AccessDeniedException) when calling the GetAuthorizationToken operation"
		lacks_text "✔ logged in to $registry"
		expect_eq "$(crane_writes)" ""
		expect_no_public_reads
		expect_clean
	done
}

@test "copy: a failed crane login (it could not write its config) fails, and DOCKER_CONFIG is removed" {
	good_routes
	echo "Error: made-up failure saving the config file" >"$FAKE_DIR/crane/bad-login.err"
	echo 1 >"$FAKE_DIR/crane/bad-login.exit"
	crane_route login:public.ecr.aws bad-login
	publish copy-version-tags
	expect_status 1
	has_line "✘ could not log in to public.ecr.aws (exit 1)"
	has_line "  Error: made-up failure saving the config file"
	expect_eq "$(crane_writes)" ""
	expect_clean
}

# --- every command -----------------------------------------------------------------------------------------------

@test "an unknown command is a usage error that lists only the publish commands" {
	publish verify
	expect_status 2
	expect_eq "$output" "usage: $SCRIPT no-env-credentials | install-crane | role-accounts | precheck-version-tags | copy-version-tags"
	publish
	expect_status 2
}
