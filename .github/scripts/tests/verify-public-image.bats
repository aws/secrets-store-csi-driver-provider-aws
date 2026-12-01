#!/usr/bin/env bats
#
# Tests for verify-public-image.sh. The fake crane (fake-bin/) serves a made-up two-platform image: an index, its
# two image manifests and their configs, so the hashes the script computes are real. The fake also checks that every
# call runs with an empty Docker config (no logins).

load test_helper

SCRIPT="$SCRIPTS_DIR/verify-public-image.sh"
PROD=public.ecr.aws/aws-secrets-manager/secrets-store-csi-driver-provider-aws
OTHER_DIGEST=sha256:1111111111111111111111111111111111111111111111111111111111111111
PREVIOUS_DIGEST=sha256:2222222222222222222222222222222222222222222222222222222222222222
ALIASES="latest-amd64 latest-arm64 latest-linux-amd64 latest-linux-arm64 3 latest"
CREDENTIAL_VARS="AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE
AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_ARN AWS_SHARED_CREDENTIALS_FILE AWS_CONFIG_FILE AWS_CREDENTIAL_FILE BOTO_CONFIG
AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_EC2_METADATA_SERVICE_ENDPOINT"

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

# The alias-tags inputs and routes: every alias shows the tested digest, and the digest list holds absent and one
# earlier digest.
alias_routes() {
	local tag
	export ALIAS_TAGS=$ALIASES PREVIOUS_DIGESTS="[null,\"$PREVIOUS_DIGEST\"]"
	echo "$PREVIOUS_DIGEST" >"$BATS_TEST_TMPDIR/previous-digest"
	read_reply previous-digest "$BATS_TEST_TMPDIR/previous-digest"
	for tag in $ALIASES; do
		read_route "digest:$tag" digest
	done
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

# --- alias-tags ----------------------------------------------------------------------------------------------------

@test "alias-tags: reads each alias's digest once, anonymously, and passes" {
	local tag expected=""
	alias_routes
	verify alias-tags
	expect_status 0
	for tag in $ALIASES; do
		expected="$expected${expected:+$'\n'}digest $PROD:$tag"
	done
	expect_eq "$(cat "$FAKE_DIR/crane.calls")" "$expected"
	expect_eq "$(sort -u "$FAKE_DIR/crane.docker-config" | sed 's|.*/||')" anonymous-docker-config
	has_line "✔ no AWS credential variables are set"
	has_line "✔ latest points at $DIGEST"
	has_line "✔ every alias of $PROD points at $DIGEST: $ALIASES"
}

@test "alias-tags: a practice run reads the rehearsal aliases of the sandbox repo" {
	local sandbox=public.ecr.aws/made-up/sandbox-repo tag
	local rehearsal="rehearsal-7-latest-amd64 rehearsal-7-latest-arm64 rehearsal-7-latest-linux-amd64 rehearsal-7-latest-linux-arm64 rehearsal-7-3 rehearsal-7-latest"
	alias_routes
	for tag in $rehearsal; do
		read_route "digest:$tag" digest
	done
	PRACTICE=true PUBLIC_REPO=$sandbox ALIAS_TAGS=$rehearsal verify alias-tags
	expect_status 0
	expect_eq "$(grep -c "^digest $sandbox:rehearsal-7-" "$FAKE_DIR/crane.calls")" 6
	has_line "✔ every alias of $sandbox points at $DIGEST: $rehearsal"
}

@test "alias-tags: an alias not there yet, or on a digest from before this run, is read until it shows the tested digest" {
	alias_routes
	read_route digest:latest unknown,previous-digest,digest
	verify alias-tags
	expect_status 0
	expect_eq "$(read_calls digest:latest)" 3
	has_line "  latest shows nothing (not there yet); reading it again in 0 s"
	has_line "  latest shows $PREVIOUS_DIGEST, a digest from before this run; reading it again in 0 s"
	has_line "✔ latest points at $DIGEST"
}

@test "alias-tags: an alias that keeps a digest from before this run fails closed at the deadline" {
	alias_routes
	read_route digest:latest-arm64 previous-digest
	export REGISTRY_RETRY_SCALE=1 REGISTRY_DEADLINE=10
	verify alias-tags
	expect_status 1
	has_line "✘ ran out of time: latest-arm64 shows $PREVIOUS_DIGEST, a digest from before this run, not the tested $DIGEST"
	expect_eq "$(read_calls digest:latest)" 0
	lacks_text "✔ every alias"
}

@test "alias-tags: an alias on any other digest stops at once" {
	alias_routes
	read_route digest:3 other-digest
	verify alias-tags
	expect_status 1
	has_line "✘ 3 points at $OTHER_DIGEST, not the tested $DIGEST: it is on another image; stopping"
	expect_eq "$(read_calls digest:3)" 1
	expect_eq "$(read_calls digest:latest)" 0
}

@test "alias-tags: a read the registry refuses stops at once" {
	alias_routes
	read_route digest:3 denied,digest
	verify alias-tags
	expect_status 1
	has_line "✘ could not read 3 (see the error above)"
	expect_eq "$(read_calls digest:3)" 1
	expect_eq "$(read_calls digest:latest)" 0
}

@test "alias-tags: a digest list that is not JSON null or other sha256 digests fails before any read" {
	local list
	alias_routes
	for list in 'not json' '{}' '"x"' '["sha256:abc"]' "[null,\"$DIGEST\"]" '[1]' '[[]]' \
		"[\"$PREVIOUS_DIGEST\n\"]" "[null] [\"sha256:abc\"]"; do
		PREVIOUS_DIGESTS=$list verify alias-tags
		expect_status 1
		has_line "✘ PREVIOUS_DIGESTS $(printf '%q' "$list") is not a JSON list of null and sha256:<64 hex> digests other than $DIGEST"
	done
	expect_eq "$(count_lines "$FAKE_DIR/crane.calls")" 0
}

@test "alias-tags: refuses to start if any AWS credential variable is set, before any read" {
	local name
	alias_routes
	for name in $CREDENTIAL_VARS; do
		export "$name=x"
		verify alias-tags
		unset "$name"
		expect_status 1
		has_line "✘ $name is set"
		has_line "✘ this check must run with no way to get AWS credentials; remove the variables above from the job"
	done
	expect_eq "$(count_lines "$FAKE_DIR/crane.calls")" 0
}

@test "alias-tags: a practice run aimed at the production repo, or a real run aimed elsewhere, fails before any read" {
	alias_routes
	PRACTICE=true ALIAS_TAGS="rehearsal-7-latest-amd64 rehearsal-7-latest-arm64 rehearsal-7-latest-linux-amd64 rehearsal-7-latest-linux-arm64 rehearsal-7-3 rehearsal-7-latest" \
		verify alias-tags
	expect_status 1
	has_line "✘ a practice run must not publish to the production repo $PROD"
	PUBLIC_REPO=public.ecr.aws/made-up/sandbox-repo verify alias-tags
	expect_status 1
	has_line "✘ a real run must publish to $PROD, not public.ecr.aws/made-up/sandbox-repo"
	expect_eq "$(count_lines "$FAKE_DIR/crane.calls")" 0
}

@test "alias-tags: alias tags that are not the six, latest last, fail before any read" {
	local tags
	alias_routes
	for tags in "" "latest-amd64 latest-arm64 latest-linux-amd64 latest-linux-arm64 3" \
		"latest-amd64 latest-arm64 latest-linux-amd64 latest-linux-arm64 latest 3" \
		"latest-amd64 latest-arm64 latest-linux-amd64 latest-linux-arm64 x latest" \
		"latest-amd64  latest-arm64 latest-linux-amd64 latest-linux-arm64 3 latest" \
		"rehearsal-7-latest-amd64 rehearsal-7-latest-arm64 rehearsal-7-latest-linux-amd64 rehearsal-7-latest-linux-arm64 rehearsal-7-3 rehearsal-7-latest"; do
		ALIAS_TAGS=$tags verify alias-tags
		expect_status 1
		if [[ -z "$tags" ]]; then
			has_line "✘ ALIAS_TAGS is not set"
		else
			has_line "✘ ALIAS_TAGS $(printf '%q' "$tags") is not the six alias tags, latest last"
		fi
	done
	# A practice run needs the rehearsal-<run id>- prefix on every alias.
	PRACTICE=true PUBLIC_REPO=public.ecr.aws/made-up/sandbox-repo verify alias-tags
	expect_status 1
	has_line "✘ practice run, but the alias tags $(printf '%q' "$ALIASES") are not rehearsal-<run id>- tags"
	PRACTICE=true PUBLIC_REPO=public.ecr.aws/made-up/sandbox-repo \
		ALIAS_TAGS="rehearsal-7-latest-amd64 rehearsal-8-latest-arm64 rehearsal-7-latest-linux-amd64 rehearsal-7-latest-linux-arm64 rehearsal-7-3 rehearsal-7-latest" \
		verify alias-tags
	expect_status 1
	has_line "✘ ALIAS_TAGS $(printf '%q' "rehearsal-7-latest-amd64 rehearsal-8-latest-arm64 rehearsal-7-latest-linux-amd64 rehearsal-7-latest-linux-arm64 rehearsal-7-3 rehearsal-7-latest") is not the six alias tags, latest last"
	expect_eq "$(count_lines "$FAKE_DIR/crane.calls")" 0
}

@test "alias-tags: a DIGEST that is not sha256:<64 lowercase hex> fails before any read" {
	local digest
	alias_routes
	for digest in "" sha256:abc "sha256:$(printf '%s' "${DIGEST#sha256:}" | tr a-f A-F)" "$DIGEST "; do
		DIGEST=$digest verify alias-tags
		expect_status 1
		if [[ -z "$digest" ]]; then
			has_line "✘ DIGEST is not set"
		else
			has_line "✘ DIGEST $(printf '%q' "$digest") is not sha256:<64 lowercase hex>"
		fi
	done
	expect_eq "$(count_lines "$FAKE_DIR/crane.calls")" 0
}
