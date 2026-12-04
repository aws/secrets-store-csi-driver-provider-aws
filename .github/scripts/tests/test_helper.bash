# Shared setup for the release script tests. Loaded with `load test_helper`.
#
# Assertions are plain functions that return 1 with a message, because a failed `[[ ]]` that isn't the last
# command of a test doesn't stop the test under bash 3.2.

SCRIPTS_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
REAL_REPO="$(cd "$SCRIPTS_DIR/../.." && pwd)"
FIXTURES="$BATS_TEST_DIRNAME/fixtures"
CHART_DIR=charts/secrets-store-csi-driver-provider-aws
# Every name no-env-credentials refuses (registry-lib.sh). Tests unset them all, so the runner's own AWS settings
# never leak into a test.
CREDENTIAL_VARS="AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE
	AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE AWS_CREDENTIAL_FILE BOTO_CONFIG AWS_WEB_IDENTITY_TOKEN_FILE
	AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_EC2_METADATA_SERVICE_ENDPOINT"

# --- fakes and environment ---------------------------------------------------------------------------------------

common_setup() {
	export FAKE_DIR="$BATS_TEST_TMPDIR/fake"
	export FAKE_VIOLATIONS="$BATS_TEST_TMPDIR/violations"
	mkdir -p "$FAKE_DIR"
	# Tests that loop call this again per case; keep earlier violations so teardown still sees them.
	if [[ ! -e "$FAKE_VIOLATIONS" ]]; then
		: >"$FAKE_VIOLATIONS"
	fi
	: >"$FAKE_DIR/crane.calls"
	: >"$FAKE_DIR/git.calls"
	: >"$FAKE_DIR/timeout.calls"
	rm -f "$FAKE_DIR/crane-tags" "$FAKE_DIR/crane-ls.exit"

	if [[ ":$PATH:" != *":$BATS_TEST_DIRNAME/fake-bin:"* ]]; then
		export PATH="$BATS_TEST_DIRNAME/fake-bin:$PATH"
	fi
	unset FAKE_TIMEOUT_EXPIRE
	export GITHUB_REF=refs/heads/main
	export PRACTICE=false

	export REPO_ROOT="$BATS_TEST_TMPDIR/repo"
	mkdir -p "$REPO_ROOT/$CHART_DIR" "$REPO_ROOT/deployment"
	cp "$REAL_REPO/Makefile" "$REPO_ROOT/Makefile"
	cp "$REAL_REPO/$CHART_DIR/Chart.yaml" "$REAL_REPO/$CHART_DIR/values.yaml" "$REPO_ROOT/$CHART_DIR/"
	cp "$REAL_REPO/deployment/aws-provider-installer.yaml" "$REPO_ROOT/deployment/"
}

# Fails the test if a fake saw a call it didn't expect.
common_teardown() {
	if [[ -s "$FAKE_VIOLATIONS" ]]; then
		echo "fake violations:"
		cat "$FAKE_VIOLATIONS"
		return 1
	fi
}

# --- repo files --------------------------------------------------------------------------------------------------

# Rewrites a file through sed (no `sed -i`: its flags differ between GNU and macOS).
edit_file() {
	local file=$1 expr=$2
	sed -E "$expr" "$file" >"$file.new"
	mv "$file.new" "$file"
}

makefile() { echo "$REPO_ROOT/Makefile"; }
chart_yaml() { echo "$REPO_ROOT/$CHART_DIR/Chart.yaml"; }
values_yaml() { echo "$REPO_ROOT/$CHART_DIR/values.yaml"; }

# Sets the version in all 3 repo files.
set_version() {
	local major minor patch
	IFS=. read -r major minor patch <<<"$1"
	edit_file "$(makefile)" "s/^MAJOR_REV=.*/MAJOR_REV=$major/; s/^MINOR_REV=.*/MINOR_REV=$minor/; s/^PATCH_REV=.*/PATCH_REV=$patch/"
	edit_file "$(chart_yaml)" "s/^version:.*/version: $1/"
	edit_file "$(values_yaml)" "s/^  tag:.*/  tag: $1/"
}

# --- tags for the fake crane -------------------------------------------------------------------------------------

# crane_tags <tag>... : the tags the fake crane lists. No arguments: the recorded ECR Public tags (newest 3.2.0).
crane_tags() {
	if (($# == 0)); then
		cp "$FIXTURES/ecr-public-tags.txt" "$FAKE_DIR/crane-tags"
	else
		printf '%s\n' "$@" >"$FAKE_DIR/crane-tags"
	fi
}

# crane_fails <status> : the fake crane exits with <status> instead of listing tags.
crane_fails() { echo "$1" >"$FAKE_DIR/crane-ls.exit"; }

# --- anonymous reads with the fake crane (crane_read in registry-lib.sh) ------------------------------------------

# Call after common_setup in tests whose script reads a public repo with crane_read.
reads_setup() {
	mkdir -p "$FAKE_DIR/crane"
	local file
	for file in crane.routes crane.keys crane.docker-config order.log; do
		: >"$FAKE_DIR/$file"
	done
	unset DOCKER_CONFIG DOCKER_AUTH_CONFIG REGISTRY_AUTH_FILE
	export REGISTRY_RETRY_SCALE=0
	# Made-up crane errors, in the format crane v0.22.1 prints for ECR Public.
	read_error unknown "Error: GET https://public.ecr.aws/v2/x/y/manifests/z: MANIFEST_UNKNOWN: Requested image not found"
	read_error throttled "Error: GET https://public.ecr.aws/v2/x/y/manifests/z: TOOMANYREQUESTS: Rate exceeded"
	# A refused HEAD is only a warning when crane then tries a GET; the GET's error is the one that counts.
	read_error head-refused-then-throttled "2026/11/30 12:00:00 HEAD request failed, falling back on GET: HEAD https://public.ecr.aws/v2/x/y/manifests/z: unexpected status code 403 Forbidden (HEAD responses have no body, use GET for details)
Error: GET https://public.ecr.aws/v2/x/y/manifests/z: TOOMANYREQUESTS: Rate exceeded"
	read_error short-config "Error: error verifying size; got 5, want 10"
	# A refusal from another host, or one only mentioned in a reply's text, is retried.
	read_error other-host-refused "Error: GET https://made-up-blob-host.example/x: unexpected status code 403 Forbidden: made-up body"
	read_error refusal-in-text "Error: GET https://public.ecr.aws/v2/x/y/manifests/z: unexpected status code 503 Service Unavailable: made-up body: unexpected status code 403 "
	# Errors a retry can't fix (REGISTRY_CRANE_FINAL in registry-lib.sh).
	read_error denied "Error: GET https://public.ecr.aws/v2/x/y/manifests/z: DENIED: made-up access denied"
	# `crane ls` puts "reading tags for <repo>: " before the URL.
	read_error ls-denied "Error: reading tags for public.ecr.aws/x/y: GET https://public.ecr.aws/v2/x/y/tags/list?n=1000: DENIED: made-up access denied"
	read_error unauthorized "Error: GET https://public.ecr.aws/token/: UNAUTHORIZED: made-up authentication required"
	read_error forbidden "Error: GET https://public.ecr.aws/v2/x/y/manifests/z: unexpected status code 403 Forbidden: made-up body"
	read_error no-repo "Error: GET https://public.ecr.aws/v2/x/y/manifests/z: NAME_UNKNOWN: The repository with name 'y' does not exist"
	read_error other-manifest 'Error: manifest digest: "sha256:1111111111111111111111111111111111111111111111111111111111111111" does not match requested digest: "sha256:2222222222222222222222222222222222222222222222222222222222222222" for "public.ecr.aws/x/y@sha256:2222222222222222222222222222222222222222222222222222222222222222"'
	read_error other-config "Error: error verifying sha256 checksum after reading 10 bytes; got \"sha256:1111111111111111111111111111111111111111111111111111111111111111\", want \"sha256:2222222222222222222222222222222222222222222222222222222222222222\""
}

# read_route <key> <reply>[,<reply>...] : replaces any earlier route for the key (see fake-bin/crane).
read_route() {
	local routes="$FAKE_DIR/crane.routes"
	awk -v key="$1" '$1 != key' "$routes" >"$routes.new"
	echo "$1 $2" >>"$routes.new"
	mv "$routes.new" "$routes"
}

# read_reply <name> <file> : a reply that prints the file's bytes.
read_reply() { cp "$2" "$FAKE_DIR/crane/$1.out"; }

# read_error <name> <error text> : a reply that prints the error to stderr and exits 1, as crane does on any failure.
read_error() {
	printf '%s\n' "$2" >"$FAKE_DIR/crane/$1.err"
	echo 1 >"$FAKE_DIR/crane/$1.exit"
}

# Number of fake crane calls with one key.
read_calls() { grep -cxF -- "$1" "$FAKE_DIR/crane.keys" || true; }

# route <url> <fixture>[,<fixture>...] : what the fake curl hands back for a download (see fake-bin/curl).
route() { echo "$1 $2" >>"$FAKE_DIR/routes"; }

count_lines() { wc -l <"$1" | tr -d ' '; }

# --- assertions --------------------------------------------------------------------------------------------------

expect_status() {
	if [[ "$status" != "$1" ]]; then
		printf 'expected status %s, got %s\noutput:\n%s\n' "$1" "$status" "$output"
		return 1
	fi
}

# The output has this exact line.
has_line() {
	local line
	while IFS= read -r line; do
		if [[ "$line" == "$1" ]]; then
			return 0
		fi
	done <<<"$output"
	printf 'missing line: %s\noutput:\n%s\n' "$1" "$output"
	return 1
}

# The output doesn't contain this text anywhere.
lacks_text() {
	if [[ "$output" == *"$1"* ]]; then
		printf 'unexpected text: %s\noutput:\n%s\n' "$1" "$output"
		return 1
	fi
}

expect_eq() {
	if [[ "$1" != "$2" ]]; then
		printf 'expected: %s\nactual:   %s\n' "$2" "$1"
		return 1
	fi
}

# The ✔ / ✘ / – lines of the output, in order (the header line and stderr diagnostics are dropped).
result_lines() {
	printf '%s\n' "$output" | grep -E '^(✔|✘|– skipped|→)' || true
}

# expect_results <line>... : the output's result lines are exactly these, one per check (5), in order, then the
# matching "→" summary. "ok" stands for that check's usual ✔ line for $VERSION (current release 3.2.0). With
# PRACTICE=true, "ok" for checks 3-4 is the practice skip line and the summary ends in " (practice)".
expect_results() {
	local version=${VERSION:-} expected="" line i=0 failed=0 suffix=""
	local -a ok_lines=(
		"✔ on main"
		"✔ $version is a valid version"
		"✔ Makefile, Chart.yaml and values.yaml all say $version"
		"✔ no git tag $version yet"
		"✔ $version is not on ECR Public and is higher than the current release (3.2.0)"
	)
	if [[ "${PRACTICE:-}" == true ]]; then
		ok_lines[3]="– skipped: practice run"
		ok_lines[4]="– skipped: practice run"
		suffix=" (practice)"
	fi
	if (($# != ${#ok_lines[@]})); then
		echo "expect_results needs ${#ok_lines[@]} lines, got $#"
		return 1
	fi
	for line in "$@"; do
		if [[ "$line" == ok ]]; then
			line=${ok_lines[i]}
		elif [[ "$line" == ✘* ]]; then
			failed=$((failed + 1))
		fi
		expected="$expected$line"$'\n'
		i=$((i + 1))
	done
	# ${expected} needs the braces: bash 3.2 can read the bytes of "→" as part of the variable name.
	case "$failed" in
	0) expected="${expected}→ all checks passed${suffix}" ;;
	1) expected="${expected}→ 1 problem${suffix}" ;;
	*) expected="${expected}→ $failed problems${suffix}" ;;
	esac
	expect_eq "$(result_lines)" "$expected"
}
