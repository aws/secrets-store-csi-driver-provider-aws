#!/usr/bin/env bats
#
# Tests for verify-public-image.sh. The fake crane (fake-bin/) serves a made-up two-platform image: an index, its
# two image manifests and their configs, so the hashes the script computes are real. The fake also checks that every
# call runs with an empty Docker config (no logins).

load test_helper

SCRIPT="$SCRIPTS_DIR/verify-public-image.sh"
PROD=public.ecr.aws/aws-secrets-manager/secrets-store-csi-driver-provider-aws
OTHER_DIGEST=sha256:1111111111111111111111111111111111111111111111111111111111111111
CREDENTIAL_VARS="AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE AWS_WEB_IDENTITY_TOKEN_FILE
AWS_ROLE_ARN AWS_SHARED_CREDENTIALS_FILE AWS_CONFIG_FILE AWS_CONTAINER_CREDENTIALS_RELATIVE_URI
AWS_CONTAINER_CREDENTIALS_FULL_URI"

setup() {
	common_setup
	reads_setup
	local name
	for name in $CREDENTIAL_VARS; do
		unset "$name"
	done
	# Short, so a test that breaks a read fails in seconds instead of retrying for 10 minutes.
	export REGISTRY_DEADLINE=20
	export TMPDIR="$BATS_TEST_TMPDIR/tmp"
	mkdir -p "$TMPDIR"
	export PRACTICE=false PUBLIC_REPO=$PROD VERSION_TAGS="3.1.5 3.1.5-linux-amd64 3.1.5-linux-arm64"
	make_image
	good_routes
}

teardown() {
	common_teardown
}

verify() {
	run bash "$SCRIPT" "$@"
}

sha_hex() { python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; }
file_digest() { echo "sha256:$(sha_hex <"$1")"; }

# An index of two image manifests, each with its own config, as crane replies. Sets DIGEST, IMAGE_<ARCH> and
# CONFIG_<ARCH>.
make_image() {
	local dir="$BATS_TEST_TMPDIR/image" arch
	mkdir -p "$dir"
	for arch in amd64 arm64; do
		printf 'config-%s' "$arch" >"$dir/config-$arch.json"
		printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"%s","size":12},"layers":[]}' \
			"$(file_digest "$dir/config-$arch.json")" >"$dir/$arch.json"
		read_reply "image-$arch" "$dir/$arch.json"
		read_reply "config-$arch" "$dir/config-$arch.json"
	done
	CONFIG_AMD64=$(file_digest "$dir/config-amd64.json")
	CONFIG_ARM64=$(file_digest "$dir/config-arm64.json")
	IMAGE_AMD64=$(file_digest "$dir/amd64.json")
	IMAGE_ARM64=$(file_digest "$dir/arm64.json")
	printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"%s","size":1,"platform":{"architecture":"amd64","os":"linux"}},{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"%s","size":1,"platform":{"architecture":"arm64","os":"linux"}}]}' \
		"$IMAGE_AMD64" "$IMAGE_ARM64" >"$dir/index.json"
	DIGEST=$(file_digest "$dir/index.json")
	export DIGEST
	read_reply index "$dir/index.json"
	# The same index with one byte more: it hashes to another digest.
	printf ' ' | cat "$dir/index.json" - >"$dir/index-changed.json"
	read_reply index-changed "$dir/index-changed.json"
	echo "$DIGEST" >"$dir/digest"
	read_reply digest "$dir/digest"
	echo "$OTHER_DIGEST" >"$dir/other-digest"
	read_reply other-digest "$dir/other-digest"
}

good_routes() {
	local tag
	for tag in $VERSION_TAGS; do
		read_route "digest:$tag" digest
		read_route "manifest:$tag" index
	done
	read_route "manifest:$IMAGE_AMD64" image-amd64
	read_route "manifest:$IMAGE_ARM64" image-arm64
	read_route "config:$IMAGE_AMD64" config-amd64
	read_route "config:$IMAGE_ARM64" config-arm64
}

@test "version-tags: reads each tag, image and config once, anonymously, and passes" {
	verify version-tags
	expect_status 0
	expect_eq "$(cat "$FAKE_DIR/crane.calls")" "digest $PROD:3.1.5
manifest $PROD:3.1.5
digest $PROD:3.1.5-linux-amd64
manifest $PROD:3.1.5-linux-amd64
digest $PROD:3.1.5-linux-arm64
manifest $PROD:3.1.5-linux-arm64
manifest $PROD@$IMAGE_AMD64
config $PROD@$IMAGE_AMD64
manifest $PROD@$IMAGE_ARM64
config $PROD@$IMAGE_ARM64"
	# The fake checks that each call's directory holds only a config.json of {}.
	expect_eq "$(sort -u "$FAKE_DIR/crane.docker-config" | sed 's|.*/||')" anonymous-docker-config
	has_line "✔ no AWS credential variables are set"
	has_line "✔ 3.1.5 points at $DIGEST"
	has_line "✔ 3.1.5-linux-arm64 points at $DIGEST"
	has_line "✔ platforms: linux/amd64 linux/arm64"
	has_line "✔ image $IMAGE_ARM64 and its config $CONFIG_ARM64 are public"
	has_line "✔ $PROD@$DIGEST is public as $VERSION_TAGS, with every image and config it lists"
}

@test "version-tags: a tag on another digest stops at once, naming both digests" {
	read_route digest:3.1.5-linux-amd64 other-digest
	verify version-tags
	expect_status 1
	has_line "✘ 3.1.5-linux-amd64 points at $OTHER_DIGEST, not the tested $DIGEST: it is on another image; stopping"
	expect_eq "$(read_calls digest:3.1.5-linux-amd64)" 1
	expect_eq "$(read_calls digest:3.1.5-linux-arm64)" 0
	expect_eq "$(read_calls "manifest:$IMAGE_AMD64")" 0
}

@test "version-tags: a tag with the right digest but a manifest that hashes to another one stops at once" {
	read_route manifest:3.1.5 index-changed
	verify version-tags
	expect_status 1
	has_line "✘ the manifest 3.1.5 serves hashes to $(file_digest "$FAKE_DIR/crane/index-changed.out"), not the tested $DIGEST: it is on another image; stopping"
	expect_eq "$(read_calls manifest:3.1.5)" 1
	expect_eq "$(read_calls digest:3.1.5-linux-amd64)" 0
}

@test "version-tags: a tag not readable yet, or throttling, is retried until the tag shows the tested digest" {
	read_route digest:3.1.5 unknown,throttled,digest
	read_route "config:$IMAGE_ARM64" unknown,config-arm64
	verify version-tags
	expect_status 0
	expect_eq "$(read_calls digest:3.1.5)" 3
	expect_eq "$(read_calls "config:$IMAGE_ARM64")" 2
	has_line "  crane digest $PROD:3.1.5 failed (exit 1), retrying in 0 s"
	has_line "✔ 3.1.5 points at $DIGEST"
}

@test "version-tags: a read the registry refuses stops at once" {
	read_route digest:3.1.5 denied,digest
	verify version-tags
	expect_status 1
	expect_eq "$(read_calls digest:3.1.5)" 1
	has_line "  crane digest $PROD:3.1.5 failed in a way a retry won't fix; not retrying"
	has_line "✘ could not read the digest of 3.1.5 (see the error above)"
	lacks_text "✔ $PROD@"
}

@test "version-tags: an image or config that crane finds doesn't match its digest stops at once" {
	read_route "manifest:$IMAGE_AMD64" other-manifest,image-amd64
	verify version-tags
	expect_status 1
	expect_eq "$(read_calls "manifest:$IMAGE_AMD64")" 1
	has_line "✘ could not read image $IMAGE_AMD64 (see the error above)"
	read_route "manifest:$IMAGE_AMD64" image-amd64
	read_route "config:$IMAGE_AMD64" other-config,config-amd64
	verify version-tags
	expect_status 1
	expect_eq "$(read_calls "config:$IMAGE_AMD64")" 1
	has_line "✘ could not read the config of image $IMAGE_AMD64 (see the error above)"
}

@test "version-tags: a lasting failure fails closed at the deadline" {
	read_route manifest:3.1.5-linux-arm64 unknown
	export REGISTRY_RETRY_SCALE=1 REGISTRY_DEADLINE=10
	verify version-tags
	expect_status 1
	has_line "  crane manifest $PROD:3.1.5-linux-arm64 failed (exit 1); no time left to retry"
	has_line "✘ ran out of time reading the manifest of 3.1.5-linux-arm64"
	lacks_text "✔ 3.1.5-linux-arm64 points"
	lacks_text "✔ $PROD@"
}

@test "version-tags: refuses to start if any AWS credential variable is set, even to nothing" {
	local name
	for name in $CREDENTIAL_VARS; do
		export "$name=x"
		verify version-tags
		unset "$name"
		expect_status 1
		has_line "✘ $name is set"
		has_line "✘ this check must run with no way to get AWS credentials; remove the variables above from the job"
	done
	export AWS_PROFILE=""
	verify version-tags
	unset AWS_PROFILE
	expect_status 1
	has_line "✘ AWS_PROFILE is set"
	expect_eq "$(count_lines "$FAKE_DIR/crane.calls")" 0
}

@test "version-tags: a saved Docker login in the job is not used" {
	local saved="$BATS_TEST_TMPDIR/saved-login"
	mkdir -p "$saved"
	echo '{"auths":{"public.ecr.aws":{"auth":"bWFkZS11cDptYWRlLXVw"}}}' >"$saved/config.json"
	export DOCKER_CONFIG=$saved
	verify version-tags
	expect_status 0
	lacks_text "$saved"
	expect_eq "$(grep -c saved-login "$FAKE_DIR/crane.docker-config" || true)" 0
}

@test "version-tags: every image in the index is hashed before its config is read" {
	# The amd64 image's digest serves the arm64 image.
	read_route "manifest:$IMAGE_AMD64" image-arm64
	verify version-tags
	expect_status 1
	has_line "✘ image $IMAGE_AMD64 serves a manifest that hashes to $IMAGE_ARM64; stopping"
	expect_eq "$(read_calls "config:$IMAGE_AMD64")" 0
}

@test "version-tags: every config is hashed, and a config crane can't read fails" {
	# The amd64 config's read serves the arm64 config.
	read_route "config:$IMAGE_AMD64" config-arm64
	verify version-tags
	expect_status 1
	has_line "✘ the config of image $IMAGE_AMD64 hashes to $CONFIG_ARM64, not $CONFIG_AMD64; stopping"
	expect_eq "$(read_calls "manifest:$IMAGE_ARM64")" 0

	read_route "config:$IMAGE_AMD64" denied
	verify version-tags
	expect_status 1
	has_line "✘ could not read the config of image $IMAGE_AMD64 (see the error above)"
}
