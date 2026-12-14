#!/usr/bin/env bats
#
# Tests for publish-image.sh (the Release workflow's steps that publish the tested image to ECR Public). Fake aws
# and crane (fake-bin/) answer from per-test replies, so no test touches AWS or a registry. The account IDs
# are the AWS documentation's example accounts.

load test_helper

SCRIPT="$SCRIPTS_DIR/publish-image.sh"
STAGING_ACCOUNT=111122223333
PUBLISH_ACCOUNT=444455556666
STAGING_REGISTRY=$STAGING_ACCOUNT.dkr.ecr.us-west-2.amazonaws.com
# The practice staging repo. setup starts every test on it; real_run switches to the real one, ascp.
PRACTICE_STAGING_REPO=$STAGING_REGISTRY/ascp-practice
PROD=public.ecr.aws/aws-secrets-manager/secrets-store-csi-driver-provider-aws
SANDBOX=public.ecr.aws/example-sandbox/secrets-store-csi-driver-provider-aws
PULL_ARN=arn:aws:iam::$STAGING_ACCOUNT:role/ExamplePullRole
PUBLISH_ARN=arn:aws:iam::$PUBLISH_ACCOUNT:role/ExamplePublishRole
OTHER_DIGEST=sha256:1111111111111111111111111111111111111111111111111111111111111111
OLDER_DIGEST=sha256:2222222222222222222222222222222222222222222222222222222222222222
ALIASES="rehearsal-7-latest-amd64 rehearsal-7-latest-arm64 rehearsal-7-latest-linux-amd64 rehearsal-7-latest-linux-arm64 rehearsal-7-3 rehearsal-7-latest"
REAL_ALIASES="latest-amd64 latest-arm64 latest-linux-amd64 latest-linux-arm64 3 latest"
LABEL=com.amazonaws.secrets-store-csi-driver-provider-aws.release.mode

setup() {
	common_setup
	# The anonymous-read fakes and their named error replies (denied, throttled, ...).
	reads_setup
	mkdir -p "$FAKE_DIR/aws" "$FAKE_DIR/crane"
	local file
	for file in aws.routes aws.calls aws.keys aws-public.calls order.log crane.routes crane.calls crane.keys \
		crane.docker-config; do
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
	STAGING_REPO=$PRACTICE_STAGING_REPO
	export IMAGE_REPO=$STAGING_REPO STAGING_PULL_ROLE_ARN=$PULL_ARN PUBLISH_ROLE_ARN=$PUBLISH_ARN
	# A short deadline, so a test that breaks a public read fails in seconds instead of retrying for minutes.
	export AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=5 REGISTRY_RETRY_SCALE=0 REGISTRY_DEADLINE=20
	unset DOCKER_AUTH_CONFIG REGISTRY_AUTH_FILE
	unset $CREDENTIAL_VARS
	export AWS_ACCESS_KEY_ID=AKIAPUBLISHMARKER AWS_SECRET_ACCESS_KEY=SECRETPUBLISHMARKER
	export AWS_SESSION_TOKEN=TOKENPUBLISHMARKER
	export STAGING_PULL_ACCESS_KEY_ID=AKIAPULLMARKER STAGING_PULL_SECRET_ACCESS_KEY=SECRETPULLMARKER
	export STAGING_PULL_SESSION_TOKEN=TOKENPULLMARKER
	export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
	export VERSION=3.1.4 ALIAS_TAGS=$ALIASES
	unset PREVIOUS_RELEASE_DIGEST
	: >"$GITHUB_OUTPUT"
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
	STAGING_REPO=$STAGING_REGISTRY/ascp
	export IMAGE_REPO=$STAGING_REPO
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

# The replies to a public tag read (anonymous `crane digest`) every test can name: absent (crane v0.22.1's error for
# a missing tag, as recorded 11-30), ours (DIGEST), foreign (OTHER_DIGEST) and older (OLDER_DIGEST).
public_replies() {
	read_error absent "Error: GET https://public.ecr.aws/v2/x/y/manifests/z: MANIFEST_UNKNOWN: Requested image not found"
	echo "$DIGEST" >"$FAKE_DIR/crane/ours.out"
	echo "$OTHER_DIGEST" >"$FAKE_DIR/crane/foreign.out"
	echo "$OLDER_DIGEST" >"$FAKE_DIR/crane/older.out"
}

# tag_route <tag> <reply>[,<reply>...] : the replies to `crane digest` of one public tag, in call order.
tag_route() { crane_route "digest:$1" "$2"; }

# staging_tags <tag>... : the staging repo's describe-images by DIGEST finds these tags on it.
staging_tags() {
	aws_reply staging-digest "$(jq -n --arg d "$DIGEST" --arg a "$STAGING_ACCOUNT" --arg r "${IMAGE_REPO##*/}" '
		{imageDetails: [{registryId: $a, repositoryName: $r, imageDigest: $d, imageTags: $ARGS.positional,
			imageManifestMediaType: "application/vnd.oci.image.index.v1+json"}]}' --args "$@")"
	aws_route "describe-images:imageDigest=$DIGEST" staging-digest
}

# The staging image has no tags at all. Real ECR then leaves imageTags out of the reply rather than sending [].
staging_untagged() {
	aws_reply staging-digest "$(jq -n --arg d "$DIGEST" --arg a "$STAGING_ACCOUNT" --arg r "${IMAGE_REPO##*/}" '
		{imageDetails: [{registryId: $a, repositoryName: $r, imageDigest: $d,
			imageManifestMediaType: "application/vnd.oci.image.index.v1+json"}]}')"
	aws_route "describe-images:imageDigest=$DIGEST" staging-digest
}

# --- fake crane replies ------------------------------------------------------------------------------------------

crane_route() { set_route crane "$@"; }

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

# Routes for a run that passes: both logins, the mode check, crane writes that succeed (the untagged copy and the
# tags), and the public manifest that is the good index. Every version tag is absent, then reads back as ours.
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
	staging_tags "$stage_tag-testing"
	crane_config "$mode"
	: >"$FAKE_DIR/crane/ok.out"
	crane_route copy ok
	for tag in $(tags); do
		tag_route "$tag" absent,ours
		crane_route "tag:$tag" ok
	done
	cp "$GOOD_INDEX" "$FAKE_DIR/crane/manifest.out"
	crane_route manifest manifest
}

# --- call logs ---------------------------------------------------------------------------------------------------

# The crane writes to the public repo, in order: "copy" for the untagged copy, "tag <tag>" for each tag.
crane_writes() {
	awk '$1 == "copy" { print "copy" } $1 == "tag" { print "tag " $3 }' "$FAKE_DIR/crane.calls"
}

# Number of public tag reads (crane digest), all tags or one.
public_reads() { grep -c "^digest " "$FAKE_DIR/crane.calls" || true; }
reads_of() { grep -c "^digest .*:$1\$" "$FAKE_DIR/crane.calls" || true; }

# Every public tag read ran anonymously (the fake checks the config itself), none with a login.
expect_reads_anonymous() {
	expect_eq "$(paste -d' ' "$FAKE_DIR/crane.keys" "$FAKE_DIR/crane.docker-config" |
		awk '$1 ~ /^(digest|ls)/ && $2 !~ /\/anonymous-docker-config$/' | wc -l | tr -d ' ')" 0
}

# Nothing in the public repo was read: no tag lookup and no manifest read (the logins are allowed).
expect_no_public_reads() {
	expect_eq "$(public_reads)" 0
	expect_eq "$(grep -c '^manifest ' "$FAKE_DIR/crane.calls" || true)" 0
}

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
	has_line "✔ read the publish and pull role accounts"
	lacks_text "$PUBLISH_ACCOUNT"
	lacks_text "$STAGING_ACCOUNT"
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

# --- precheck-version-tags ---------------------------------------------------------------------------------------

@test "precheck: no crane fails at once, before any read" {
	local tool path_dir="$BATS_TEST_TMPDIR/no-crane-bin"
	mkdir -p "$path_dir"
	# Only the tools the script runs before the check, so no crane is found on any machine. The exact error line is
	# checked, so a tool missing from this list can't make the test pass by accident.
	for tool in bash dirname; do
		ln -s "$(command -v "$tool")" "$path_dir/$tool"
	done
	PATH=$path_dir publish precheck-version-tags
	expect_status 1
	has_line "✘ crane is not installed (it reads and writes the public tags)"
	expect_no_public_reads
}

@test "precheck: every tag free passes, after reading all three anonymously by web address, with no AWS call" {
	local tag
	public_replies
	for tag in $(tags); do
		tag_route "$tag" absent
	done
	unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_RETRY_MODE AWS_MAX_ATTEMPTS
	publish precheck-version-tags
	expect_status 0
	has_line "✔ target $SANDBOX (practice run, not the production repo)"
	has_line "✔ rehearsal-7 is free"
	has_line "✔ rehearsal-7-linux-amd64 is free"
	has_line "✔ rehearsal-7-linux-arm64 is free"
	has_line "✔ all version tags are free or already on $DIGEST"
	# One read per tag: a missing tag is an answer, not retried.
	expect_eq "$(cat "$FAKE_DIR/crane.calls")" "digest $SANDBOX:rehearsal-7
digest $SANDBOX:rehearsal-7-linux-amd64
digest $SANDBOX:rehearsal-7-linux-arm64"
	expect_reads_anonymous
	lacks_text MANIFEST_UNKNOWN
	expect_eq "$(grep -c '^aws ' "$FAKE_DIR/order.log" || true)" 0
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
		expect_eq "$(public_reads)" 3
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
	expect_eq "$(grep '^digest ' "$FAKE_DIR/crane.calls")" "digest $PROD:3.1.5
digest $PROD:3.1.5-linux-amd64
digest $PROD:3.1.5-linux-arm64"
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

@test "precheck: a reply that is not one digest fails" {
	local reply
	for reply in "" "sha256:1" "$DIGEST"$'\n'"$OTHER_DIGEST" "SHA256:${DIGEST#sha256:}" " $DIGEST"; do
		setup
		printf '%s\n' "$reply" >"$FAKE_DIR/crane/odd.out"
		tag_route rehearsal-7 odd
		publish precheck-version-tags
		expect_status 1
		has_line "✘ could not read rehearsal-7 in $SANDBOX (unexpected reply)"
		lacks_text "free"
	done
}

@test "precheck: any other error fails, never 'free'" {
	tag_route rehearsal-7 denied
	publish precheck-version-tags
	expect_status 1
	has_line "  Error: GET https://public.ecr.aws/v2/x/y/manifests/z: DENIED: made-up access denied"
	has_line "✘ could not read rehearsal-7 in $SANDBOX (see the error above)"
	lacks_text "free"
	expect_eq "$(public_reads)" 1
}

@test "precheck: a target of the wrong mode is refused before any read" {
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

@test "precheck: version tags of the wrong shape or mode are refused before any read" {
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

@test "precheck: a bad digest or deadline is refused before any read" {
	local setting
	for setting in DIGEST=sha256:abc DIGEST= REGISTRY_DEADLINE=x REGISTRY_DEADLINE=0600; do
		setup
		export "${setting?}"
		publish precheck-version-tags
		expect_status 1
		lacks_text "✔ all version tags"
		expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
	done
}

# --- copy-image --------------------------------------------------------------------------------------------------

@test "copy: a fresh practice run copies the build digest from staging to the public repo with no tag" {
	good_routes
	publish copy-image
	expect_status 0
	has_line "✔ using the pull role's own credentials"
	has_line "✔ $STAGING_REPO@$DIGEST carries rehearsal-7-testing and has no tags of the other mode"
	has_line "✔ both images are labelled $LABEL=practice"
	has_line "✔ copied $STAGING_REPO@$DIGEST to $SANDBOX@$DIGEST, with no tag"
	has_line "✔ platforms: linux/amd64 linux/arm64"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	expect_clean
	# Each aws call runs with the right role's credentials. The mode check comes after the staging login it
	# needs; the first tag is read (anonymously) before the one public write, a copy by digest to the same digest.
	# The public image's platforms are checked last, before the sign step.
	expect_eq "$(order_summary)" "aws ecr get-login-password key=AKIAPULLMARKER
crane login $STAGING_REGISTRY
aws ecr-public get-login-password key=AKIAPUBLISHMARKER
crane login public.ecr.aws
aws ecr describe-images imageDigest=$DIGEST key=AKIAPULLMARKER
crane config $STAGING_REPO@$DIGEST
crane config $STAGING_REPO@$DIGEST
crane digest $SANDBOX:rehearsal-7
crane copy $SANDBOX@$DIGEST
crane manifest $SANDBOX@$DIGEST"
	expect_eq "$(grep '^copy ' "$FAKE_DIR/crane.calls")" "copy $STAGING_REPO@$DIGEST $SANDBOX@$DIGEST"
	# The image details come from the practice staging repo, not the real one.
	expect_eq "$(grep -c -- "^describe-images --registry-id $STAGING_ACCOUNT --repository-name ascp-practice " \
		"$FAKE_DIR/aws.calls")" 1
	expect_reads_anonymous
}

@test "copy: a real run copies the build digest to the production repo with no tag" {
	real_run
	good_routes
	publish copy-image
	expect_status 0
	has_line "✔ target $PROD (real run, the production repo)"
	has_line "✔ $STAGING_REPO@$DIGEST carries 3.1.5-testing and has no tags of the other mode"
	has_line "✔ both images are labelled $LABEL=real"
	expect_eq "$(grep '^copy ' "$FAKE_DIR/crane.calls")" "copy $STAGING_REPO@$DIGEST $PROD@$DIGEST"
	expect_eq "$(grep -c -- "^describe-images --registry-id $STAGING_ACCOUNT --repository-name ascp " \
		"$FAKE_DIR/aws.calls")" 1
	expect_eq "$(crane_writes)" "copy"
	expect_clean
}

@test "copy: a re-run whose first tag is already on the build digest copies nothing" {
	good_routes
	tag_route rehearsal-7 ours
	publish copy-image
	expect_status 0
	has_line "✔ rehearsal-7 already points at $DIGEST, so the image is already in $SANDBOX"
	# The platforms are still checked before the sign step.
	has_line "✔ platforms: linux/amd64 linux/arm64"
	expect_eq "$(grep '^manifest ' "$FAKE_DIR/crane.calls")" "manifest $SANDBOX@$DIGEST"
	expect_eq "$(crane_writes)" ""
	expect_eq "$(reads_of rehearsal-7-linux-amd64)" 0
	expect_clean
}

@test "copy: a first tag on another digest stops the run before the copy" {
	good_routes
	tag_route rehearsal-7 foreign
	publish copy-image
	expect_status 1
	has_line "✘ rehearsal-7 now points at $OTHER_DIGEST, not $DIGEST; stopping"
	expect_eq "$(crane_writes)" ""
	expect_clean
}

@test "copy: a failed crane copy stops the run with crane's output" {
	good_routes
	printf 'PUT https://public.ecr.aws/v2/x/manifests/sha256:abc: DENIED\n' >"$FAKE_DIR/crane/denied.err"
	echo 1 >"$FAKE_DIR/crane/denied.exit"
	crane_route copy denied
	publish copy-image
	expect_status 1
	has_line "✘ could not copy $STAGING_REPO@$DIGEST to $SANDBOX@$DIGEST (crane exit 1)"
	has_line "  PUT https://public.ecr.aws/v2/x/manifests/sha256:abc: DENIED"
	expect_clean
}

# --- write-version-tags ------------------------------------------------------------------------------------------

@test "tags: a fresh practice run points all three tags at the build digest in order" {
	good_routes
	unset STAGING_PULL_ACCESS_KEY_ID STAGING_PULL_SECRET_ACCESS_KEY STAGING_PULL_SESSION_TOKEN IMAGE_REPO
	publish write-version-tags
	expect_status 0
	has_line "✔ published $SANDBOX@$DIGEST as rehearsal-7 rehearsal-7-linux-amd64 rehearsal-7-linux-arm64"
	expect_eq "$(cat "$GITHUB_OUTPUT")" "publicRepo=$SANDBOX"
	expect_clean
	# Only the publish role logs in. Each tag is re-checked right before its write and read back after,
	# anonymously, by the same address the tag write uses.
	expect_eq "$(order_summary)" "aws ecr-public get-login-password key=AKIAPUBLISHMARKER
crane login public.ecr.aws
crane digest $SANDBOX:rehearsal-7
crane tag rehearsal-7
crane digest $SANDBOX:rehearsal-7
crane digest $SANDBOX:rehearsal-7-linux-amd64
crane tag rehearsal-7-linux-amd64
crane digest $SANDBOX:rehearsal-7-linux-amd64
crane digest $SANDBOX:rehearsal-7-linux-arm64
crane tag rehearsal-7-linux-arm64
crane digest $SANDBOX:rehearsal-7-linux-arm64"
	expect_eq "$(grep '^tag ' "$FAKE_DIR/crane.calls" | head -1)" "tag $SANDBOX@$DIGEST rehearsal-7"
	expect_reads_anonymous
}

@test "tags: a real run points the X.Y.Z tags at the build digest in the production repo" {
	real_run
	good_routes
	publish write-version-tags
	expect_status 0
	has_line "✔ target $PROD (real run, the production repo)"
	has_line "✔ published $PROD@$DIGEST as 3.1.5 3.1.5-linux-amd64 3.1.5-linux-arm64"
	expect_eq "$(grep '^tag ' "$FAKE_DIR/crane.calls")" "tag $PROD@$DIGEST 3.1.5
tag $PROD@$DIGEST 3.1.5-linux-amd64
tag $PROD@$DIGEST 3.1.5-linux-arm64"
	expect_eq "$(grep -c '^manifest ' "$FAKE_DIR/crane.calls" || true)" 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" "publicRepo=$PROD"
	expect_clean
}

@test "tags: every mix of absent and already-published tags writes only the absent ones (re-runs)" {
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
				expected="$expected${expected:+$'\n'}tag $tag"
			fi
		done
		publish write-version-tags
		expect_status 0
		expect_eq "$(crane_writes)" "$expected"
		expect_eq "$(cat "$GITHUB_OUTPUT")" "publicRepo=$SANDBOX"
		expect_clean
	done
}

@test "tags: a tag on another digest at its re-check stops the run before that write" {
	good_routes
	tag_route rehearsal-7-linux-amd64 foreign
	publish write-version-tags
	expect_status 1
	has_line "✘ rehearsal-7-linux-amd64 now points at $OTHER_DIGEST, not $DIGEST; stopping"
	expect_eq "$(crane_writes)" "tag rehearsal-7"
	expect_eq "$(reads_of rehearsal-7-linux-arm64)" 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	expect_clean
}

@test "tags: a foreign digest on read-back aborts at once, with no retry and no further write" {
	good_routes
	tag_route rehearsal-7 absent,foreign,ours
	publish write-version-tags
	expect_status 1
	has_line "✘ after the write, rehearsal-7 points at $OTHER_DIGEST, not $DIGEST; stopping"
	expect_eq "$(reads_of rehearsal-7)" 2
	expect_eq "$(crane_writes)" "tag rehearsal-7"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	expect_clean
}

@test "tags: a tag that never reads back as the digest fails closed after 6 reads" {
	good_routes
	tag_route rehearsal-7 absent
	publish write-version-tags
	expect_status 1
	has_line "✘ after 6 reads, rehearsal-7 still reads as absent, not $DIGEST"
	expect_eq "$(reads_of rehearsal-7)" 7
	expect_eq "$(crane_writes)" "tag rehearsal-7"
	expect_clean
}

@test "tags: a failed crane tag stops the run, with no read-back and no further write" {
	good_routes
	printf 'PUT https://public.ecr.aws/v2/x/manifests/rehearsal-7-linux-amd64: DENIED\n' >"$FAKE_DIR/crane/denied.err"
	echo 1 >"$FAKE_DIR/crane/denied.exit"
	crane_route tag:rehearsal-7-linux-amd64 denied
	publish write-version-tags
	expect_status 1
	has_line "✘ could not point rehearsal-7-linux-amd64 at $SANDBOX@$DIGEST (crane exit 1)"
	has_line "  PUT https://public.ecr.aws/v2/x/manifests/rehearsal-7-linux-amd64: DENIED"
	expect_eq "$(crane_writes)" "tag rehearsal-7
tag rehearsal-7-linux-amd64"
	expect_eq "$(reads_of rehearsal-7-linux-amd64)" 1
	expect_eq "$(reads_of rehearsal-7-linux-arm64)" 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	expect_clean
}

# An index with amd64 and arm64 passes the label check, so only this look can catch its extra entries. The image is
# already public by digest by then, but the step fails before the sign step, so it gets no signature and no tag.
@test "copy: a public index with more than the two platforms fails after the copy, before the sign step" {
	local index="$BATS_TEST_TMPDIR/index.json" rerun
	# The recorded index, with its 2 attestation entries unmarked, so they count as 2 more platforms.
	jq -c 'del(.manifests[].annotations)' "$FIXTURES/index-public-3.1.4.json" | tr -d '\n' >"$index"
	# A fresh run, then a re-run whose first tag is already on the digest: both check it.
	for rerun in false true; do
		setup
		export DIGEST="sha256:$(digest_of "$index")"
		good_routes
		cp "$index" "$FAKE_DIR/crane/manifest.out"
		if [[ "$rerun" == true ]]; then
			tag_route rehearsal-7 ours
		fi
		publish copy-image
		expect_status 1
		has_line "✘ expected exactly linux/amd64 and linux/arm64, found: linux/amd64 linux/arm64 unknown/unknown unknown/unknown"
		if [[ "$rerun" == true ]]; then
			expect_eq "$(crane_writes)" ""
		else
			expect_eq "$(crane_writes)" "copy"
		fi
		expect_eq "$(tail -1 "$FAKE_DIR/crane.calls")" "manifest $SANDBOX@$DIGEST"
		expect_eq "$(cat "$GITHUB_OUTPUT")" ""
		expect_clean
	done
}

@test "tags: a failed publish login fails before any read or write, and DOCKER_CONFIG is removed" {
	good_routes
	aws_error no-password AccessDeniedException GetAuthorizationToken "User is not authorized"
	aws_route public:get-login-password no-password
	publish write-version-tags
	expect_status 1
	has_line "✘ could not log in to public.ecr.aws (exit 254)"
	expect_eq "$(crane_writes)" ""
	expect_no_public_reads
	expect_clean
}

@test "tags: no credential or password reaches the output" {
	good_routes
	publish write-version-tags
	expect_status 0
	lacks_text MARKER
}

# --- copy-image: the source checks -------------------------------------------------------------------------------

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
	publish copy-image
	expect_status 1
	has_line "✘ could not read the linux/arm64 image config of $ref (crane exit 1)"
	has_line "  Error: fetching config: reading image \"$ref\": no child with platform linux/arm64 in index $ref"
	expect_eq "$(crane_writes)" ""
	expect_no_public_reads
	expect_clean
}

@test "copy: with nothing published, the source digest must still carry this run's -testing tag, before any write" {
	local tags
	# No tags left (a later build moved the -testing tag away), another run's -testing tag, or only the version name.
	for tags in "" "rehearsal-8-testing" "rehearsal-7"; do
		setup
		good_routes
		# shellcheck disable=SC2086 # split into one argument per tag on purpose
		staging_tags $tags
		publish copy-image
		expect_status 1
		has_line "  $STAGING_REPO@$DIGEST doesn't carry rehearsal-7-testing (tags: ${tags:+$tags })"
		has_line "✘ $STAGING_REPO@$DIGEST doesn't carry rehearsal-7-testing and nothing is published yet; publish from the run whose build carries it"
		expect_eq "$(crane_writes)" ""
		expect_eq "$(reads_of rehearsal-7)" 1
		expect_eq "$(reads_of rehearsal-7-linux-amd64)" 0
		expect_clean
	done
}

@test "copy: a real run whose -testing tag was moved to a newer build refuses, before any public write" {
	real_run
	good_routes
	staging_untagged
	publish copy-image
	expect_status 1
	has_line "  $STAGING_REPO@$DIGEST doesn't carry 3.1.5-testing (tags: )"
	has_line "✘ $STAGING_REPO@$DIGEST doesn't carry 3.1.5-testing and nothing is published yet; publish from the run whose build carries it"
	expect_eq "$(crane_writes)" ""
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	expect_clean
}

@test "copy: without -testing, a later tag already public doesn't count as a re-run while the first tag is absent" {
	local states state tag i
	# This workflow writes the first tag first, so these mixes never come from an earlier attempt of this run.
	for states in "absent ours absent" "absent absent ours" "absent ours ours"; do
		setup
		real_run
		good_routes
		staging_tags
		i=0
		for state in $states; do
			i=$((i + 1))
			tag=$(tags | cut -d' ' -f"$i")
			if [[ "$state" == ours ]]; then
				tag_route "$tag" ours
			fi
		done
		publish copy-image
		expect_status 1
		has_line "✘ $STAGING_REPO@$DIGEST doesn't carry 3.1.5-testing and nothing is published yet; publish from the run whose build carries it"
		expect_eq "$(crane_writes)" ""
		expect_eq "$(cat "$GITHUB_OUTPUT")" ""
		expect_clean
	done
}

@test "copy: a re-run that already published its first tag goes on even after a later build moved -testing" {
	# Tags are written in order, after the copy and the signing, so a run that published before has its first tag
	# on DIGEST. write-version-tags then writes whichever tags are still missing.
	real_run
	good_routes
	staging_untagged
	tag_route 3.1.5 ours
	publish copy-image
	expect_status 0
	has_line "  $STAGING_REPO@$DIGEST doesn't carry 3.1.5-testing (tags: )"
	has_line "✔ 3.1.5 is already public on $DIGEST, so this run finishes without its -testing tag"
	has_line "✔ 3.1.5 already points at $DIGEST, so the image is already in $PROD"
	expect_eq "$(crane_writes)" ""
	expect_clean
}

@test "copy: a practice run refuses a digest with a release tag, before any public write" {
	local tag
	for tag in 3.1.4 3.1.4-testing; do
		setup
		good_routes
		staging_tags rehearsal-7-testing "$tag"
		publish copy-image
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
		staging_tags 3.1.5-testing "$tag"
		publish copy-image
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
		publish copy-image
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
		publish copy-image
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
	publish copy-image
	expect_status 1
	has_line "✘ real run, but the linux/arm64 image's $LABEL label is practice"
	expect_eq "$(crane_writes)" ""
	expect_no_public_reads
	expect_clean
}

@test "copy: a pull role outside the staging repo's account is refused before any call" {
	good_routes
	export STAGING_PULL_ROLE_ARN=arn:aws:iam::$PUBLISH_ACCOUNT:role/ExamplePullRole
	publish copy-image
	expect_status 1
	has_line "✘ the pull role and the staging repo are in different accounts"
	lacks_text "$PUBLISH_ACCOUNT"
	lacks_text "$STAGING_ACCOUNT"
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
}

@test "copy: a practice run from the real staging repo, or a real run from another repo, is refused before any call" {
	good_routes
	export IMAGE_REPO=$STAGING_REGISTRY/ascp
	publish copy-image
	expect_status 1
	has_line "✘ a practice run must not use the real staging repo ascp"

	local practice_repo=$STAGING_REPO
	real_run
	export IMAGE_REPO=$practice_repo
	publish copy-image
	expect_status 1
	has_line "✘ a real run must use the staging repo ascp, not ascp-practice"
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
}

@test "copy: IMAGE_REPO look-alikes are refused before any call" {
	local bad
	good_routes
	for bad in "$STAGING_REGISTRY/ascp/x" "$STAGING_REGISTRY/Ascp" "$STAGING_REGISTRY/" "$STAGING_REGISTRY" \
		"x$STAGING_REPO" "public.ecr.aws/ascp/ascp" "$STAGING_REPO"$'\n'; do
		export IMAGE_REPO=$bad
		publish copy-image
		expect_status 1
		has_line "✘ IMAGE_REPO $(printf '%q' "$bad") is not <account>.dkr.ecr.<region>.amazonaws.com/<name>"
	done
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
}

@test "copy: no credential or password reaches the output" {
	good_routes
	publish copy-image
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
			publish copy-image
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
		publish copy-image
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
	publish copy-image
	expect_status 1
	has_line "✘ could not log in to public.ecr.aws (exit 1)"
	has_line "  Error: made-up failure saving the config file"
	expect_eq "$(crane_writes)" ""
	expect_clean
}

# --- check-fresh -------------------------------------------------------------------------------------------------

# releases <tag>... : the production repo's tag list (`crane ls`), one tag per line. No arguments: the recorded
# ECR Public tags (fixtures/ecr-public-tags.txt, newest release 3.2.0).
releases() {
	if (($# == 0)); then
		read_reply listing "$FIXTURES/ecr-public-tags.txt"
	else
		printf '%s\n' "$@" >"$FAKE_DIR/crane/listing.out"
	fi
	crane_route ls listing
}

# check-fresh needs no AWS credentials or settings in either mode.
no_aws() { unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_RETRY_MODE AWS_MAX_ATTEMPTS; }

@test "check-fresh: a higher release stops the run, in either mode" {
	real_run
	no_aws
	releases 3.1.4 3.1.5 3.2.0 latest
	VERSION=3.1.5 publish check-fresh
	expect_status 1
	has_line "✘ a newer release (3.2.0) exists; refusing to move aliases backwards"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	expect_eq "$(cat "$FAKE_DIR/crane.calls")" "ls $PROD"

	setup
	no_aws
	releases
	VERSION=3.1.9 publish check-fresh
	expect_status 1
	has_line "✘ a newer release (3.2.0) exists; refusing to move aliases backwards"
	expect_eq "$(cat "$GITHUB_OUTPUT")" ""
}

# The listing has VERSION (3.1.5) itself, so counting it as higher would fail this test.
@test "check-fresh: a real run with only older releases passes and reads the previous release's digest" {
	real_run
	no_aws
	releases 3.1.4 3.0.1 3.1.4-linux-amd64 3.1.5 3.1.5-linux-amd64 latest
	tag_route 3.1.4 older
	public_replies
	VERSION=3.1.5 publish check-fresh
	expect_status 0
	has_line "✔ no release higher than 3.1.5 is published; the one before it is 3.1.4 ($OLDER_DIGEST)"
	expect_eq "$(cat "$GITHUB_OUTPUT")" "previousReleaseDigest=$OLDER_DIGEST"
	# Both reads anonymous, by the production repo's web address; no AWS call.
	expect_eq "$(cat "$FAKE_DIR/crane.calls")" "ls $PROD
digest $PROD:3.1.4"
	expect_reads_anonymous
	expect_eq "$(grep -c '^aws ' "$FAKE_DIR/order.log" || true)" 0
	expect_clean
}

@test "check-fresh: a practice run reads the production repo's tags anonymously and names no digest" {
	no_aws
	releases
	VERSION=3.2.1 publish check-fresh
	expect_status 0
	has_line "✔ no release higher than 3.2.1 is published; the one before it is 3.2.0"
	expect_eq "$(cat "$GITHUB_OUTPUT")" "previousReleaseDigest="
	expect_eq "$(cat "$FAKE_DIR/crane.calls")" "ls $PROD"
	expect_reads_anonymous
	expect_clean
}

@test "check-fresh: a real run stops if VERSION is not in the production repo's tag list" {
	local listing
	for listing in "3.1.4 3.0.1" "" "3.1.5-linux-amd64 3.1.5-linux-arm64"; do
		setup
		real_run
		no_aws
		if [[ -z "$listing" ]]; then
			# An empty list (releases with no arguments is the recorded one).
			: >"$FAKE_DIR/crane/listing.out"
			crane_route ls listing
		else
			# shellcheck disable=SC2086 # split into tags on purpose
			releases $listing
		fi
		VERSION=3.1.5 publish check-fresh
		expect_status 1
		has_line "✘ 3.1.5 is not in the tag list of $PROD, so the list can't be trusted; no alias was moved"
		expect_eq "$(cat "$GITHUB_OUTPUT")" ""
		expect_eq "$(cat "$FAKE_DIR/crane.calls")" "ls $PROD"
	done
}

@test "check-fresh: a failed read stops the run, in either mode" {
	local practice
	for practice in true false; do
		setup
		if [[ "$practice" == false ]]; then
			real_run
		fi
		no_aws
		crane_route ls ls-denied
		VERSION=3.1.5 publish check-fresh
		expect_status 1
		has_line "  $(cat "$FAKE_DIR/crane/ls-denied.err")"
		has_line "  crane ls $PROD failed in a way a retry won't fix; not retrying"
		has_line "✘ could not read the tags of $PROD (see the error above)"
		expect_eq "$(cat "$GITHUB_OUTPUT")" ""
		expect_eq "$(cat "$FAKE_DIR/crane.calls")" "ls $PROD"
		expect_clean
	done
}

@test "check-fresh: a real run stops if the previous release can't be read" {
	local reply
	for reply in absent denied odd; do
		setup
		real_run
		no_aws
		public_replies
		echo "not a digest" >"$FAKE_DIR/crane/odd.out"
		releases 3.1.4 3.1.5
		tag_route 3.1.4 "$reply"
		VERSION=3.1.5 publish check-fresh
		expect_status 1
		case "$reply" in
		absent) has_line "✘ 3.1.4 is in the tag list of $PROD, but reading it finds no such tag" ;;
		denied) has_line "✘ could not read 3.1.4 in $PROD (see the error above)" ;;
		odd) has_line "✘ could not read 3.1.4 in $PROD (unexpected reply)" ;;
		esac
		expect_eq "$(cat "$GITHUB_OUTPUT")" ""
	done
}

# --- copy-alias-tags ---------------------------------------------------------------------------------------------

# Routes for an alias run that passes: the public login, and every alias absent, then reading back as ours.
alias_routes() {
	local tag
	public_replies
	aws_reply public-password PUBLICPASSWORDMARKER
	aws_route public:get-login-password public-password
	: >"$FAKE_DIR/crane/ok.out"
	for tag in $ALIASES; do
		tag_route "$tag" absent,ours
		crane_route "tag:$tag" ok
	done
}

# The alias writes crane made, in order, as "tag <repo>@<digest> <alias>".
alias_writes() { grep '^tag ' "$FAKE_DIR/crane.calls" || true; }

# The alias names crane wrote, in order, on one line.
aliases_written() { alias_writes | awk '{ print $3 }' | tr '\n' ' '; }

# expected_writes <repo> <alias>... : the alias_writes lines for pointing these aliases at DIGEST in <repo>.
expected_writes() {
	local repo=$1 tag
	shift
	for tag in "$@"; do
		echo "tag $repo@$DIGEST $tag"
	done
}

@test "copy-alias-tags: writes every alias in order, latest last, then reads all six back again" {
	local tag expected="crane digest $SANDBOX:rehearsal-7-latest"
	alias_routes
	publish copy-alias-tags
	expect_status 0
	# shellcheck disable=SC2086 # split into tags on purpose
	expect_eq "$(alias_writes)" "$(expected_writes "$SANDBOX" $ALIASES)"
	# After the latest write: its read-back, one more read of each alias, and nothing else.
	for tag in $ALIASES; do
		expected="$expected"$'\n'"crane digest $SANDBOX:$tag"
	done
	expect_eq "$(order_summary | awk 'f { print } /^crane tag rehearsal-7-latest$/ { f = 1 }')" "$expected"
	expect_reads_anonymous
	expect_eq "$(cat "$GITHUB_OUTPUT")" "previousDigests=[null]"
	has_line "✔ every alias of $SANDBOX points at $DIGEST: $ALIASES"
	expect_clean
}

@test "copy-alias-tags: a real run points the real aliases at DIGEST in the production repo" {
	real_run
	export ALIAS_TAGS=$REAL_ALIASES ALIASES=$REAL_ALIASES PREVIOUS_RELEASE_DIGEST=$OLDER_DIGEST
	alias_routes
	publish copy-alias-tags
	expect_status 0
	# shellcheck disable=SC2086 # split into tags on purpose
	expect_eq "$(alias_writes)" "$(expected_writes "$PROD" $REAL_ALIASES)"
	expect_eq "$(cat "$GITHUB_OUTPUT")" "previousDigests=[null,\"$OLDER_DIGEST\"]"
	has_line "✔ every alias of $PROD points at $DIGEST: $REAL_ALIASES"
	expect_clean
}

@test "copy-alias-tags: a run of the wrong mode, or aliases of the wrong mode, is refused before any read or write" {
	# A practice run aimed at the production repo.
	alias_routes
	export PUBLIC_REPO=$PROD
	publish copy-alias-tags
	expect_status 1
	has_line "✘ a practice run must not publish to the production repo $PROD"
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0

	# The real alias names in a practice run.
	setup
	alias_routes
	export ALIAS_TAGS=$REAL_ALIASES
	publish copy-alias-tags
	expect_status 1
	has_line "✘ practice run, but the alias tags $(printf '%q' "$REAL_ALIASES") are not rehearsal-<run id>- tags"
	expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0

	# Rehearsal names, or latest out of place, in a real run.
	local value
	for value in "$ALIASES" "latest latest-amd64 latest-arm64 latest-linux-amd64 latest-linux-arm64 3" \
		"latest-amd64 latest-arm64 latest-linux-amd64 latest-linux-arm64 latest 3"; do
		setup
		real_run
		alias_routes
		export ALIAS_TAGS=$value
		publish copy-alias-tags
		expect_status 1
		has_line "✘ ALIAS_TAGS $(printf '%q' "$value") is not the six alias tags, latest last"
		expect_eq "$(count_lines "$FAKE_DIR/order.log")" 0
	done
}

@test "copy-alias-tags: a re-run skips the aliases already on the build digest" {
	local tag
	alias_routes
	for tag in rehearsal-7-latest-amd64 rehearsal-7-latest-arm64 rehearsal-7-latest-linux-amd64; do
		tag_route "$tag" ours
	done
	publish copy-alias-tags
	expect_status 0
	has_line "✔ rehearsal-7-latest-arm64 already points at $DIGEST"
	expect_eq "$(alias_writes)" "$(expected_writes "$SANDBOX" rehearsal-7-latest-linux-arm64 rehearsal-7-3 rehearsal-7-latest)"
	expect_eq "$(cat "$GITHUB_OUTPUT")" "previousDigests=[null]"
}

@test "copy-alias-tags: a signal mid-loop stops further writes, leaves latest unmoved and removes DOCKER_CONFIG" {
	alias_routes
	crane_route tag:rehearsal-7-latest-linux-amd64 signal:TERM
	publish copy-alias-tags
	expect_status 143
	expect_eq "$(alias_writes)" "$(expected_writes "$SANDBOX" rehearsal-7-latest-amd64 rehearsal-7-latest-arm64 rehearsal-7-latest-linux-amd64)"
	expect_eq "$(reads_of rehearsal-7-latest)" 1
	expect_clean
}

@test "copy-alias-tags: the final read-back stops on a digest no alias pointed at" {
	alias_routes
	tag_route rehearsal-7-latest-amd64 absent,ours,foreign
	publish copy-alias-tags
	expect_status 1
	has_line "✘ after the write, rehearsal-7-latest-amd64 points at $OTHER_DIGEST, not $DIGEST; stopping"
	# shellcheck disable=SC2086 # split into tags on purpose
	expect_eq "$(alias_writes)" "$(expected_writes "$SANDBOX" $ALIASES)"
	expect_clean
}

@test "copy-alias-tags: an alias on an earlier digest is read again until it shows the build digest" {
	local tag
	alias_routes
	for tag in $ALIASES; do
		tag_route "$tag" older,older,older,ours
	done
	publish copy-alias-tags
	expect_status 0
	expect_eq "$(cat "$GITHUB_OUTPUT")" "previousDigests=[null,\"$OLDER_DIGEST\"]"
	expect_eq "$(reads_of rehearsal-7-latest-amd64)" 5
	has_line "  read back rehearsal-7-latest-amd64 (attempt 2): $OLDER_DIGEST"
	has_line "  read back rehearsal-7-latest-amd64 (attempt 3): $DIGEST"
}

# --- every command -----------------------------------------------------------------------------------------------

@test "an unknown command is a usage error that lists only the publish commands" {
	publish verify
	expect_status 2
	expect_eq "$output" "usage: $SCRIPT no-env-credentials | role-accounts | precheck-version-tags | copy-image
       $SCRIPT write-version-tags | check-fresh | copy-alias-tags"
	publish
	expect_status 2
}
