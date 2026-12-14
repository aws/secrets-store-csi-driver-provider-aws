#!/usr/bin/env bats
#
# Tests for staging-image.sh (the Release workflow's steps against the private staging repo). Fake aws, docker and
# go (fake-bin/) answer from per-test replies, so no test touches AWS or a registry.

load test_helper

SCRIPT="$SCRIPTS_DIR/staging-image.sh"
ACCOUNT=123456789012
REGISTRY=$ACCOUNT.dkr.ecr.us-west-2.amazonaws.com
# The tests default to a practice run, so to the practice repo; a real run uses the real staging repo, ascp.
REPO_NAME=ascp-practice
REPO=$REGISTRY/$REPO_NAME
RELEASE_REPO=$REGISTRY/ascp
OCI_INDEX=application/vnd.oci.image.index.v1+json
TIMEOUTS="--output json --cli-read-timeout 30 --cli-connect-timeout 10"
ECR_ARGS="--registry-id $ACCOUNT --repository-name $REPO_NAME --region us-west-2"

setup() {
	common_setup
	mkdir -p "$FAKE_DIR/aws"
	: >"$FAKE_DIR/aws.routes"
	: >"$FAKE_DIR/aws.calls"
	: >"$FAKE_DIR/docker.calls"
	: >"$FAKE_DIR/go.calls"
	unset $CREDENTIAL_VARS

	# The recorded public 3.1.4 index: 2 platforms + their 2 attestation entries, the same shape the build pushes.
	# ECR's own reply for it is not recorded.
	GOOD_INDEX="$FIXTURES/index-public-3.1.4.json"
	export DIGEST="sha256:$(digest_of "$GOOD_INDEX")"

	export IMAGE_REPO=$REPO AWS_REGION=us-west-2 AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=5
	export PRACTICE=true TESTING_TAG=rehearsal-7-testing VERSION=3.1.4
	export ROOTFS="$BATS_TEST_TMPDIR/rootfs" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
	: >"$GITHUB_OUTPUT"
}

teardown() {
	common_teardown
}

staging() {
	run bash "$SCRIPT" "$@"
}

digest_of() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{ print $1 }'
	else
		shasum -a 256 "$1" | awk '{ print $1 }'
	fi
}

# --- fake aws replies --------------------------------------------------------------------------------------------

# aws_route <key> <reply> : replaces any earlier route for the key.
aws_route() {
	awk -v key="$1" '$1 != key' "$FAKE_DIR/aws.routes" >"$FAKE_DIR/aws.routes.new"
	echo "$1 $2" >>"$FAKE_DIR/aws.routes.new"
	mv "$FAKE_DIR/aws.routes.new" "$FAKE_DIR/aws.routes"
}

# aws_reply <name> <json>
aws_reply() { printf '%s\n' "$2" >"$FAKE_DIR/aws/$1.out"; }

# aws_error <name> <ErrorName> <Operation> <message> : a service error in the recorded CLI v2 format, exit 254.
aws_error() {
	printf '\naws: [ERROR]: An error occurred (%s) when calling the %s operation: %s\n' "$2" "$3" "$4" \
		>"$FAKE_DIR/aws/$1.err"
	echo 254 >"$FAKE_DIR/aws/$1.exit"
}

# describe_reply <name> <digest> <tag>... : describe-images finds one image with these tags.
describe_reply() {
	local name=$1 digest=$2
	shift 2
	aws_reply "$name" "$(jq -n --arg d "$digest" --arg a "$ACCOUNT" --arg r "${IMAGE_REPO##*/}" '
		{imageDetails: [{registryId: $a, repositoryName: $r, imageDigest: $d,
			imageTags: $ARGS.positional, imageSizeInBytes: 18003485, imagePushedAt: "2026-10-16T10:00:00-07:00",
			imageManifestMediaType: "application/vnd.oci.image.index.v1+json"}]}' --args "$@")"
}

# manifest_reply <name> <manifest file> [media type] : batch-get-image returns these exact bytes.
manifest_reply() {
	local name=$1 file=$2 type=${3:-$OCI_INDEX}
	aws_reply "$name" "$(jq -n --rawfile m "$file" --arg d "$DIGEST" --arg a "$ACCOUNT" --arg t "$type" \
		--arg r "${IMAGE_REPO##*/}" '
		{images: [{registryId: $a, repositoryName: $r, imageId: {imageDigest: $d}, imageManifest: $m,
			imageManifestMediaType: $t}], failures: []}')"
}

# Routes for a pushed build that passes every check-build check.
good_build_routes() {
	manifest_reply index "$GOOD_INDEX"
	aws_route "batch-get-image:imageDigest=$DIGEST" index
	describe_reply digest-tags "$DIGEST" "$TESTING_TAG"
	aws_route "describe-images:imageDigest=$DIGEST" digest-tags
	make_rootfs
}

# The build's local copy: linux_amd64/ and linux_arm64/, each with the binary and the certificate folders.
make_rootfs() {
	local arch
	for arch in amd64 arm64; do
		mkdir -p "$ROOTFS/linux_$arch/bin" "$ROOTFS/linux_$arch/etc/pki" "$ROOTFS/linux_$arch/etc/ssl/certs"
		: >"$ROOTFS/linux_$arch/bin/secrets-store-csi-driver-provider-aws"
		go_output "$arch" "s/3\\.1\\.4/$VERSION/g"
	done
}

# go_output <arch> <sed expression> : the recorded `go version -m` output for <arch>, edited.
go_output() {
	sed -E "$2" "$FIXTURES/go-version-m-$1.txt" >"$FAKE_DIR/go-$1.out"
}

# --- no-env-credentials ------------------------------------------------------------------------------------------

@test "no-env-credentials: passes with no AWS credentials in the environment" {
	staging no-env-credentials
	expect_status 0
	has_line "✔ no AWS credentials in the job environment"
}

@test "no-env-credentials: each AWS credential setting, even empty, fails" {
	local name
	for name in $CREDENTIAL_VARS; do
		export "$name=x"
		staging no-env-credentials
		expect_status 1
		has_line "✘ $name is set in the job environment"
		export "$name="
		staging no-env-credentials
		expect_status 1
		has_line "✘ $name is set in the job environment"
		unset "$name"
	done
}

# --- login / logout ----------------------------------------------------------------------------------------------

@test "login: pipes the password into docker login and prints neither" {
	echo fake-ecr-password >"$FAKE_DIR/aws/password.out"
	aws_route get-login-password password
	staging login
	expect_status 0
	has_line "✔ logged in to $REGISTRY"
	lacks_text fake-ecr-password
	expect_eq "$(cat "$FAKE_DIR/docker.password")" fake-ecr-password
	expect_eq "$(cat "$FAKE_DIR/docker.calls")" "login --username AWS --password-stdin $REGISTRY"
	expect_eq "$(cat "$FAKE_DIR/aws.calls")" \
		"get-login-password --region us-west-2 --cli-read-timeout 30 --cli-connect-timeout 10 | retry=standard,5"
}

@test "login: a failed login fails and still doesn't print the password" {
	echo fake-ecr-password >"$FAKE_DIR/aws/password.out"
	aws_route get-login-password password
	echo exit:1 >"$FAKE_DIR/docker.login"
	staging login
	expect_status 1
	has_line "✘ could not log in to $REGISTRY (exit 1)"
	lacks_text fake-ecr-password
}

@test "logout: logs out of the registry" {
	staging logout
	expect_status 0
	has_line "Removing login credentials for $REGISTRY"
	expect_eq "$(cat "$FAKE_DIR/docker.calls")" "logout $REGISTRY"
}

@test "logout: with an empty or unset image repo there is nothing to log out of" {
	export IMAGE_REPO=""
	staging logout
	expect_status 0
	has_line "nothing to log out of (no image repo)"
	unset IMAGE_REPO
	staging logout
	expect_status 0
	has_line "nothing to log out of (no image repo)"
	expect_eq "$(count_lines "$FAKE_DIR/docker.calls")" 0
}

# --- check-build -------------------------------------------------------------------------------------------------

@test "check-build: a good index passes and writes the digest" {
	good_build_routes
	staging check-build
	expect_status 0
	has_line "✔ $DIGEST is an image index ($OCI_INDEX)"
	has_line "✔ platforms: linux/amd64 linux/arm64"
	has_line "✔ amd64 binary: linux/amd64, no cgo, version 3.1.4"
	has_line "✔ arm64 binary: linux/arm64, no cgo, version 3.1.4"
	has_line "✔ $DIGEST carries rehearsal-7-testing"
	expect_eq "$(cat "$GITHUB_OUTPUT")" "digest=$DIGEST"
	expect_eq "$(cat "$FAKE_DIR/aws.calls")" \
		"batch-get-image $ECR_ARGS --image-ids imageDigest=$DIGEST $TIMEOUTS | retry=standard,5
describe-images $ECR_ARGS --image-ids imageDigest=$DIGEST $TIMEOUTS | retry=standard,5"
}

@test "check-build: a real run reads the real staging repo" {
	export PRACTICE=false TESTING_TAG=3.1.4-testing IMAGE_REPO=$RELEASE_REPO
	good_build_routes
	staging check-build
	expect_status 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" "digest=$DIGEST"
	expect_eq "$(grep -c -- "--repository-name ascp --region" "$FAKE_DIR/aws.calls")" 2
}

@test "check-build: a practice run on the real staging repo, or a real run on another repo, fails before any AWS call" {
	export IMAGE_REPO=$RELEASE_REPO
	staging check-build
	expect_status 1
	has_line "✘ a practice run must not use the real staging repo ascp"

	export PRACTICE=false TESTING_TAG=3.1.4-testing IMAGE_REPO=$REPO
	staging check-build
	expect_status 1
	has_line "✘ a real run must use the staging repo ascp, not $REPO_NAME"
	expect_eq "$(count_lines "$FAKE_DIR/aws.calls")" 0
}

@test "check-build: a real run refuses names close to ascp before any AWS call" {
	local name
	export PRACTICE=false TESTING_TAG=3.1.4-testing
	for name in ascp-x xascp ascp2 ascp.x; do
		export IMAGE_REPO=$REGISTRY/$name
		staging check-build
		expect_status 1
		has_line "✘ a real run must use the staging repo ascp, not $name"
	done
	expect_eq "$(count_lines "$FAKE_DIR/aws.calls")" 0
}

@test "login and logout take either staging repo" {
	local repo
	echo fake-ecr-password >"$FAKE_DIR/aws/password.out"
	aws_route get-login-password password
	for repo in "$REPO" "$RELEASE_REPO"; do
		IMAGE_REPO=$repo staging login
		expect_status 0
		has_line "✔ logged in to $REGISTRY"
		IMAGE_REPO=$repo staging logout
		expect_status 0
	done
}

@test "check-build: manifest bytes that don't hash to the digest fail" {
	good_build_routes
	printf '%s ' "$(cat "$GOOD_INDEX")" >"$BATS_TEST_TMPDIR/changed.json"
	manifest_reply index "$BATS_TEST_TMPDIR/changed.json"
	staging check-build
	expect_status 1
	has_line "✘ the manifest ECR returned hashes to sha256:$(digest_of "$BATS_TEST_TMPDIR/changed.json"), not $DIGEST"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "check-build: an unknown/unknown entry not marked as an attestation fails" {
	good_build_routes
	jq -c '.manifests[2].annotations = null' "$GOOD_INDEX" | tr -d '\n' >"$BATS_TEST_TMPDIR/unmarked.json"
	DIGEST="sha256:$(digest_of "$BATS_TEST_TMPDIR/unmarked.json")"
	manifest_reply index "$BATS_TEST_TMPDIR/unmarked.json"
	aws_route "batch-get-image:imageDigest=$DIGEST" index
	describe_reply digest-tags "$DIGEST" rehearsal-7-testing
	aws_route "describe-images:imageDigest=$DIGEST" digest-tags
	staging check-build
	expect_status 1
	has_line "✘ expected exactly linux/amd64 and linux/arm64, found: linux/amd64 linux/arm64 unknown/unknown"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "check-build: an entry marked as an attestation can't stand in for a missing image" {
	good_build_routes
	# Drops the real amd64 image (entry 1) and relabels the first attestation as linux/amd64.
	jq -c 'del(.manifests[1]) | .manifests[1].platform = {"architecture": "amd64", "os": "linux"}' "$GOOD_INDEX" |
		tr -d '\n' >"$BATS_TEST_TMPDIR/marked-amd64.json"
	DIGEST="sha256:$(digest_of "$BATS_TEST_TMPDIR/marked-amd64.json")"
	manifest_reply index "$BATS_TEST_TMPDIR/marked-amd64.json"
	aws_route "batch-get-image:imageDigest=$DIGEST" index
	describe_reply digest-tags "$DIGEST" rehearsal-7-testing
	aws_route "describe-images:imageDigest=$DIGEST" digest-tags
	staging check-build
	expect_status 1
	has_line "✘ expected exactly linux/amd64 and linux/arm64, found: attestation:linux/amd64 linux/arm64"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "check-build: a media type that isn't an index fails" {
	good_build_routes
	manifest_reply index "$GOOD_INDEX" application/vnd.oci.image.manifest.v1+json
	staging check-build
	expect_status 1
	has_line "✘ $DIGEST is not an image index (media type application/vnd.oci.image.manifest.v1+json)"
}

@test "check-build: a failed AWS call fails and writes no digest" {
	good_build_routes
	aws_error denied AccessDeniedException DescribeImages "User is not authorized to perform: ecr:DescribeImages"
	aws_route "describe-images:imageDigest=$DIGEST" denied
	staging check-build
	expect_status 1
	has_line "✘ could not read the tags of $DIGEST (exit 254)"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "check-build: a version that only starts with VERSION fails (3.1.50 for 3.1.5)" {
	export VERSION=3.1.5
	good_build_routes
	go_output arm64 's/3\.1\.4/3.1.50/g'
	staging check-build
	expect_status 1
	has_line "✘ the arm64 binary's server.Version isn't 3.1.5 (ldflags: -X 'github.com/aws/secrets-store-csi-driver-provider-aws/server.Version=3.1.50' -X 'github.com/aws/secrets-store-csi-driver-provider-aws/server.ProviderVersion=3.1.50' -extldflags '-static')"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "check-build: the expected testing tag missing from the digest fails" {
	good_build_routes
	describe_reply digest-tags "$DIGEST"
	staging check-build
	expect_status 1
	has_line "✘ $DIGEST doesn't carry the tag rehearsal-7-testing (tags: )"
}

@test "check-build: a binary built for the wrong platform or with cgo fails" {
	local edit
	for edit in "GOARCH=arm64/GOARCH=amd64" "GOOS=linux/GOOS=darwin" "CGO_ENABLED=0/CGO_ENABLED=1"; do
		setup
		good_build_routes
		go_output arm64 "s/$edit/"
		staging check-build
		expect_status 1
		has_line "✘ the arm64 binary wasn't built with ${edit%%/*}"
		expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	done
}

@test "check-build: a binary missing the ProviderVersion stamp fails" {
	good_build_routes
	go_output arm64 's/ProviderVersion=3\.1\.4/ProviderVersion=3.1.3/'
	staging check-build
	expect_status 1
	has_line "✘ the arm64 binary's server.ProviderVersion isn't 3.1.4 (ldflags: -X 'github.com/aws/secrets-store-csi-driver-provider-aws/server.Version=3.1.4' -X 'github.com/aws/secrets-store-csi-driver-provider-aws/server.ProviderVersion=3.1.3' -extldflags '-static')"
}

@test "check-build: a second -X for the version fails (the linker uses the last one)" {
	good_build_routes
	go_output arm64 "s| -extldflags| -X 'github.com/aws/secrets-store-csi-driver-provider-aws/server.Version=0.0.1-dev' -extldflags|"
	staging check-build
	expect_status 1
	has_line "✘ the arm64 binary's server.Version isn't 3.1.4 (ldflags: -X 'github.com/aws/secrets-store-csi-driver-provider-aws/server.Version=3.1.4' -X 'github.com/aws/secrets-store-csi-driver-provider-aws/server.ProviderVersion=3.1.4' -X 'github.com/aws/secrets-store-csi-driver-provider-aws/server.Version=0.0.1-dev' -extldflags '-static')"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "check-build: another package's server.Version stamp passes" {
	good_build_routes
	go_output arm64 "s| -extldflags| -X 'example.com/dep/server.Version=2.0.0' -extldflags|"
	staging check-build
	expect_status 0
	has_line "✔ arm64 binary: linux/arm64, no cgo, version 3.1.4"
}

@test "check-build: in a real run, a testing tag other than VERSION-testing fails before any AWS call" {
	local bad
	export PRACTICE=false IMAGE_REPO=$RELEASE_REPO
	for bad in 3.1.5-testing rehearsal-7-testing 3.1.4; do
		export TESTING_TAG=$bad
		staging check-build
		expect_status 1
		has_line "✘ real run, but TESTING_TAG $bad is not 3.1.4-testing"
	done
	expect_eq "$(count_lines "$FAKE_DIR/aws.calls")" 0
}

@test "check-build: PRACTICE other than true/false fails before any AWS call" {
	export PRACTICE=yes
	staging check-build
	expect_status 1
	has_line "✘ PRACTICE must be true or false, not yes"
	expect_eq "$(count_lines "$FAKE_DIR/aws.calls")" 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "check-build: a missing build copy, or one without exactly the 2 platform folders, fails" {
	good_build_routes
	rm -rf "$ROOTFS"
	staging check-build
	expect_status 1
	has_line "✘ the build's local copy $ROOTFS is missing"

	make_rootfs
	mkdir "$ROOTFS/linux_386"
	staging check-build
	expect_status 1
	has_line "✘ expected exactly linux_amd64/ and linux_arm64/ in $ROOTFS, found: linux_386 linux_amd64 linux_arm64 "

	rm -rf "$ROOTFS/linux_386" "$ROOTFS/linux_arm64"
	staging check-build
	expect_status 1
	has_line "✘ expected exactly linux_amd64/ and linux_arm64/ in $ROOTFS, found: linux_amd64 "
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "check-build: a failing go version -m fails" {
	good_build_routes
	echo 1 >"$FAKE_DIR/go-amd64.exit"
	staging check-build
	expect_status 1
	has_line "✘ go version -m failed for the amd64 binary"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

# check-build reads the binary at BINARY and expects CGO_ENABLED=0 and one -ldflags. The Dockerfile is what makes
# that true; if it changes, this test fails instead of the first real release.
@test "check-build: the Dockerfile still builds the binary check-build expects" {
	local dockerfile="$REAL_REPO/Dockerfile" binary build_lines
	local hint="update the Dockerfile and check_binary in staging-image.sh together"
	binary=$(sed -nE 's/^readonly BINARY=//p' "$SCRIPT")
	expect_eq "$binary" bin/secrets-store-csi-driver-provider-aws
	expect_eq "$(grep -cxF 'ENV CGO_ENABLED=0' "$dockerfile" || true) ($hint)" "1 ($hint)"
	build_lines=$(grep -E '^RUN go build ' "$dockerfile" || true)
	expect_eq "$build_lines ($hint)" \
		"RUN go build -v -ldflags \"\${LDFLAGS}\" -o _output/secrets-store-csi-driver-provider-aws ($hint)"
	expect_eq "$(grep -cxE "COPY --from=go +/workdir/_output/secrets-store-csi-driver-provider-aws /$binary" \
		"$dockerfile" || true) ($hint)" "1 ($hint)"
}

# --- practice / real separation ----------------------------------------------------------------------------------

@test "separation: a practice build whose digest has a release tag fails" {
	good_build_routes
	describe_reply digest-tags "$DIGEST" rehearsal-7-testing 3.1.4
	staging check-build
	expect_status 1
	has_line "✘ practice run, but $DIGEST already has the release tag 3.1.4"
	# The fix removes this run's practice tag, never the release tag.
	has_line "  aws ecr batch-delete-image --registry-id $ACCOUNT --repository-name $REPO_NAME --region us-west-2 --image-ids imageTag=rehearsal-7-testing"
	lacks_text "imageTag=3.1.4"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "separation: a real build whose digest has a practice tag fails" {
	export PRACTICE=false TESTING_TAG=3.1.4-testing IMAGE_REPO=$RELEASE_REPO
	good_build_routes
	describe_reply digest-tags "$DIGEST" 3.1.4-testing rehearsal-9-testing
	staging check-build
	expect_status 1
	has_line "✘ real run, but $DIGEST already has the practice tag rehearsal-9-testing"
	has_line "  aws ecr batch-delete-image --registry-id $ACCOUNT --repository-name ascp --region us-west-2 --image-ids imageTag=rehearsal-9-testing"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

@test "separation: a digest that lost this run's testing tag fails on that, with no delete command" {
	good_build_routes
	describe_reply digest-tags "$DIGEST" 3.1.4
	staging check-build
	expect_status 1
	has_line "✘ $DIGEST doesn't carry the tag rehearsal-7-testing (tags: 3.1.4 )"
	lacks_text "batch-delete-image"
}

# --- every AWS command -------------------------------------------------------------------------------------------

@test "every AWS command refuses IMAGE_REPO look-alikes" {
	local bad command
	for command in login check-build; do
		for bad in "$REGISTRY/ascp/x" "$REGISTRY/Ascp" "$REGISTRY/-ascp" "$REGISTRY/ascp-" "$REGISTRY/" "$REGISTRY" \
			"x$REPO" "$ACCOUNT.dkr.ecr.us-west-2.amazonaws.com.evil.example/ascp" "public.ecr.aws/ascp/ascp" \
			"$REPO"$'\n'; do
			export IMAGE_REPO=$bad
			staging "$command"
			expect_status 1
			has_line "✘ IMAGE_REPO $(printf '%q' "$bad") is not <account>.dkr.ecr.<region>.amazonaws.com/<name>"
		done
	done
	expect_eq "$(count_lines "$FAKE_DIR/aws.calls")" 0
	expect_eq "$(count_lines "$FAKE_DIR/docker.calls")" 0
}

@test "every AWS command needs the repo's region and the retry settings" {
	local command
	for command in login check-build; do
		AWS_REGION=us-east-1 staging "$command"
		expect_status 1
		has_line "✘ AWS_REGION us-east-1 is not the repo's region (us-west-2)"
		AWS_RETRY_MODE='' staging "$command"
		expect_status 1
		has_line "✘ AWS_RETRY_MODE is not set"
		AWS_MAX_ATTEMPTS='' staging "$command"
		expect_status 1
		has_line "✘ AWS_MAX_ATTEMPTS is not set"
	done
	expect_eq "$(count_lines "$FAKE_DIR/aws.calls")" 0
	expect_eq "$(count_lines "$FAKE_DIR/docker.calls")" 0
}

@test "the temp directory is removed after every command" {
	export TMPDIR="$BATS_TEST_TMPDIR/tmp"
	mkdir -p "$TMPDIR"
	echo fake-ecr-password >"$FAKE_DIR/aws/password.out"
	aws_route get-login-password password
	staging login
	expect_status 0
	good_build_routes
	staging check-build
	expect_status 0
	expect_eq "$(find "$TMPDIR" -mindepth 1 | wc -l | tr -d ' ')" 0
}

@test "an unknown or missing command prints the usage and exits 2" {
	local command
	for command in "" nope; do
		staging "$command"
		expect_status 2
		has_line "usage: $SCRIPT no-env-credentials | login | logout | check-build"
	done
	staging
	expect_status 2
	has_line "usage: $SCRIPT no-env-credentials | login | logout | check-build"
	expect_eq "$(count_lines "$FAKE_DIR/aws.calls")" 0
}
