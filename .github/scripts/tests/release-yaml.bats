#!/usr/bin/env bats
#
# Structure tests for the release workflow's YAML. actionlint can't check what these check (and can't parse
# release.yml's self-repository reusable call), so these line-based checks verify how jobs and steps are wired.
# They follow image-check.bats: awk pulls out one job or step block, and each test asserts exact lines in it. The
# parsers rely on this repo's layout: jobs at 2 spaces, job keys at 4, steps at "      - name:".
#
# One section per part of the release workflow, each headed "# --- <part> ---" with what it covers.

load test_helper

RELEASE="$REAL_REPO/.github/workflows/release.yml"

setup() {
	common_setup
}

teardown() {
	common_teardown
}

# The job ids of a workflow, in order.
job_ids() {
	awk '
		/^jobs:$/ { inside = 1; next }
		inside && /^[^ #]/ { exit }
		inside && /^  [A-Za-z0-9_-]+:$/ { sub(/^  /, ""); sub(/:$/, ""); print }
	' "$1"
}

# job_block <file> <job id> : the job's lines, from its "  <id>:" line up to the next job.
job_block() {
	awk -v id="  $2:" '
		/^jobs:$/ { jobs = 1; next }
		jobs && $0 == id { inside = 1; print; next }
		inside && (/^  [A-Za-z0-9_-]+:$/ || /^[^ #]/) { exit }
		inside { print }
	' "$1"
}

# The job ids in a job block's needs:, one per line. Reads "needs: a" and "needs: [a, b]"; any other form gives
# nothing, so check_direct_needs then flags every outputs reference in that job.
needs_of() {
	awk '
		/^    needs:/ {
			value = $0
			sub(/^    needs:[ ]*/, "", value)
			gsub(/[][ ]/, "", value)
			n = split(value, parts, ",")
			for (i = 1; i <= n; i++) print parts[i]
			exit
		}
	'
}

# check_direct_needs <file> : every needs.<job>.outputs reference in a job names a job in that job's own needs:
# (GitHub only exposes the outputs of direct needs). Prints each violation; returns 1 if there is one.
check_direct_needs() {
	local file=$1 job block needs ref bad=0
	for job in $(job_ids "$file"); do
		block=$(job_block "$file" "$job")
		needs=$(printf '%s\n' "$block" | needs_of)
		for ref in $(printf '%s\n' "$block" | grep -oE 'needs\.[A-Za-z0-9_-]+\.outputs' | sed -E 's/^needs\.|\.outputs$//g' | sort -u); do
			if ! printf '%s\n' "$needs" | grep -qxF -- "$ref"; then
				echo "$job reads needs.$ref.outputs but its needs: is [$(printf '%s' "$needs" | tr '\n' ' ')]"
				bad=1
			fi
		done
	done
	return "$bad"
}

# step_block <job block> <step name> : the step's lines, from "      - name: <name>" to the next step.
step_block() {
	printf '%s\n' "$1" | awk -v name="      - name: $2" '
		$0 == name { inside = 1; print; next }
		inside && /^      - name:/ { exit }
		inside { print }
	'
}

# Line number of a step within a job block, or nothing.
step_line() { printf '%s\n' "$1" | grep -nxF "      - name: $2" | cut -d: -f1; }

# count_matching <text> <extended regex> : the number of lines of text matching it.
count_matching() { printf '%s\n' "$1" | grep -cE -- "$2" || true; }

# --- direct needs ---------------------------------------------------------------------------------------------------

@test "self-check: a job reading the outputs of a job it doesn't need directly is caught" {
	local file="$BATS_TEST_TMPDIR/bad.yml"
	cat >"$file" <<'YAML'
on: push
jobs:
  a:
    runs-on: x
  b:
    needs: a
    runs-on: x
  c:
    needs: [b]
    env:
      X: ${{ needs.b.outputs.x }}
      Y: ${{ needs.a.outputs.y }}
YAML
	run check_direct_needs "$file"
	expect_status 1
	expect_eq "$output" "c reads needs.a.outputs but its needs: is [b]"
}

@test "release.yml: every needs.<job>.outputs reference names a job in that job's own needs" {
	local refs
	run check_direct_needs "$RELEASE"
	expect_status 0
	expect_eq "$output" ""
	# Not vacuous: the file has jobs that read other jobs' outputs.
	refs=$(grep -cE 'needs\.[A-Za-z0-9_-]+\.outputs' "$RELEASE" || true)
	if ((refs < 10)); then
		echo "only $refs needs.*.outputs references found; is the parser reading the file?"
		return 1
	fi
	job_ids "$RELEASE" | grep -qxF publish-version-tags
}

# --- publish-version-tags --------------------------------------------------------------------------------------------

@test "publish-version-tags: needs build and stage, and keeps the repo guard" {
	local block
	block=$(job_block "$RELEASE" publish-version-tags)
	expect_eq "$(printf '%s\n' "$block" | needs_of | tr '\n' ' ')" "build stage "
	expect_eq "$(count_matching "$block" "^    # Keep this guard in any future \`if:\`\\.$")" 1
	expect_eq "$(count_matching "$block" "^    if: github\\.repository == 'aws/secrets-store-csi-driver-provider-aws'$")" 1
	expect_eq "$(count_matching "$block" '^    if:')" 1
}

@test "publish-version-tags: one release at a time, under the workflow's release-image group" {
	local file
	file=$(cat "$RELEASE")
	expect_eq "$(count_matching "$file" '^concurrency:$')" 1
	expect_eq "$(count_matching "$file" '^  group: release-image$')" 1
	expect_eq "$(count_matching "$file" '^  cancel-in-progress: false$')" 1
	# Without it, a new run would cancel a run that is still waiting in the group.
	expect_eq "$(count_matching "$file" '^  queue: max$')" 1
	# A job-level group would let that job run beside another release.
	expect_eq "$(count_matching "$file" '^ +concurrency:')" 0
}

@test "publish-version-tags: sandbox environment when practice, prod otherwise" {
	local block
	block=$(job_block "$RELEASE" publish-version-tags)
	expect_eq "$(count_matching "$block" "^    environment: \\$\\{\\{ inputs\\.practice && 'sandbox' \\|\\| 'prod' \\}\\}$")" 1
	expect_eq "$(count_matching "$block" '^    environment:')" 1
}

@test "publish-version-tags: least-privilege permissions, a fixed runner, a timeout and the publicRepo output" {
	local block permissions
	block=$(job_block "$RELEASE" publish-version-tags)
	permissions=$(printf '%s\n' "$block" | awk '/^    permissions:$/ { inside = 1; next } inside && /^    [^ ]/ { exit } inside')
	expect_eq "$permissions" "      contents: read
      id-token: write"
	expect_eq "$(count_matching "$block" '^    runs-on: ubuntu-24\.04$')" 1
	expect_eq "$(count_matching "$block" '^    timeout-minutes: 30$')" 1
	expect_eq "$(count_matching "$block" '^    outputs:$')" 1
	expect_eq "$(count_matching "$block" '^      publicRepo: \$\{\{ steps\.copy\.outputs\.publicRepo \}\}$')" 1
}

@test "publish-version-tags: the pre-check runs before the copy, and both after the credential checks" {
	local block tags accounts crane creds pull noenv precheck copy cleanup
	block=$(job_block "$RELEASE" publish-version-tags)
	tags=$(step_line "$block" "Work out the public tags")
	accounts=$(step_line "$block" "Check the role ARNs")
	crane=$(step_line "$block" "Install crane")
	creds=$(step_line "$block" "Get AWS credentials")
	pull=$(step_line "$block" "Get the staging pull credentials")
	noenv=$(step_line "$block" "Check no AWS keys reached the job environment")
	precheck=$(step_line "$block" "Check the version tags are free")
	copy=$(step_line "$block" "Copy the tested image to the version tags")
	cleanup=$(step_line "$block" "Remove any registry logins left behind")
	if ! ((tags < accounts && accounts < crane && crane < creds && creds < pull && pull < noenv &&
		noenv < precheck && precheck < copy && copy < cleanup)); then
		echo "order: tags $tags, accounts $accounts, crane $crane, creds $creds, pull $pull, no-env $noenv, precheck $precheck, copy $copy, cleanup $cleanup"
		return 1
	fi
	# crane is installed before any AWS credentials exist, so that step gets none.
	step_block "$block" "Install crane" | grep -qxF '        run: bash .github/scripts/install-crane.sh'
	expect_eq "$(count_matching "$(step_block "$block" "Install crane")" 'steps\.aws\.outputs|^        env:')" 0
	step_block "$block" "Check the version tags are free" |
		grep -qxF '        run: bash .github/scripts/publish-image.sh precheck-version-tags'
	step_block "$block" "Copy the tested image to the version tags" |
		grep -qxF '        run: bash .github/scripts/publish-image.sh copy-version-tags'
	# No other step writes to the public repo (comment lines aside).
	expect_eq "$(printf '%s\n' "$block" | grep -v '^ *#' |
		grep -cE 'copy-version-tags|crane (copy|tag|push|mutate|append|delete)|docker (image )?push|ecr-public (put-image|batch-delete-image)' || true)" 1
}

@test "publish-version-tags: the credentials step uses the publish role and keeps keys out of the job env" {
	local step
	step=$(step_block "$(job_block "$RELEASE" publish-version-tags)" "Get AWS credentials")
	expect_eq "$(count_matching "$step" '^          role-to-assume: \$\{\{ vars\.PUBLISH_ROLE_ARN \}\}$')" 1
	expect_eq "$(count_matching "$step" '^          role-session-name: ascp-publish-\$\{\{ github\.run_id \}\}-\$\{\{ github\.run_attempt \}\}$')" 1
	expect_eq "$(count_matching "$step" '^          aws-region: us-east-1$')" 1
	expect_eq "$(count_matching "$step" '^          allowed-account-ids: \$\{\{ steps\.accounts\.outputs\.publishAccountId \}\}$')" 1
	expect_eq "$(count_matching "$step" '^          output-credentials: true$')" 1
	expect_eq "$(count_matching "$step" '^          output-env-credentials: false$')" 1
}

@test "publish-version-tags: the pull role has its own login, and only the copy step gets its keys" {
	local block step
	block=$(job_block "$RELEASE" publish-version-tags)
	step=$(step_block "$block" "Get the staging pull credentials")
	expect_eq "$(count_matching "$step" '^          role-to-assume: \$\{\{ vars\.STAGING_PULL_ROLE_ARN \}\}$')" 1
	expect_eq "$(count_matching "$step" '^          aws-region: us-east-1$')" 1
	expect_eq "$(count_matching "$step" '^          allowed-account-ids: \$\{\{ steps\.accounts\.outputs\.pullAccountId \}\}$')" 1
	expect_eq "$(count_matching "$step" '^          output-credentials: true$')" 1
	expect_eq "$(count_matching "$step" '^          output-env-credentials: false$')" 1
	expect_eq "$(count_matching "$step" 'role-chaining')" 0
	expect_eq "$(count_matching "$block" 'steps\.pull\.outputs')" 3
	step=$(step_block "$block" "Copy the tested image to the version tags")
	expect_eq "$(count_matching "$step" '^          STAGING_PULL_ACCESS_KEY_ID: \$\{\{ steps\.pull\.outputs\.aws-access-key-id \}\}$')" 1
	expect_eq "$(count_matching "$step" '^          STAGING_PULL_SECRET_ACCESS_KEY: \$\{\{ steps\.pull\.outputs\.aws-secret-access-key \}\}$')" 1
	expect_eq "$(count_matching "$step" '^          STAGING_PULL_SESSION_TOKEN: \$\{\{ steps\.pull\.outputs\.aws-session-token \}\}$')" 1
	# Nothing in the workflow chains roles.
	expect_eq "$(grep -cE 'sts assume-role|role-chaining' "$RELEASE" || true)" 0
}

@test "publish-version-tags: both publish steps take the digest from build, and only they get the publish keys" {
	local block name step
	block=$(job_block "$RELEASE" publish-version-tags)
	# 3 keys in each of the 2 publish steps, none anywhere else in the job.
	expect_eq "$(count_matching "$block" 'steps\.aws\.outputs')" 6
	for name in "Check the version tags are free" "Copy the tested image to the version tags"; do
		step=$(step_block "$block" "$name")
		expect_eq "$(count_matching "$step" '^          DIGEST: \$\{\{ needs\.build\.outputs\.digest \}\}$')" 1
		expect_eq "$(count_matching "$step" '^          AWS_ACCESS_KEY_ID: \$\{\{ steps\.aws\.outputs\.aws-access-key-id \}\}$')" 1
		expect_eq "$(count_matching "$step" '^          AWS_SECRET_ACCESS_KEY: \$\{\{ steps\.aws\.outputs\.aws-secret-access-key \}\}$')" 1
		expect_eq "$(count_matching "$step" '^          AWS_SESSION_TOKEN: \$\{\{ steps\.aws\.outputs\.aws-session-token \}\}$')" 1
	done
	step=$(step_block "$block" "Copy the tested image to the version tags")
	expect_eq "$(count_matching "$step" '^          IMAGE_REPO: \$\{\{ needs\.build\.outputs\.imageRepo \}\}$')" 1
}

@test "publish-version-tags: a final always() step removes any leftover DOCKER_CONFIG" {
	local step
	step=$(step_block "$(job_block "$RELEASE" publish-version-tags)" "Remove any registry logins left behind")
	expect_eq "$(count_matching "$step" '^        if: always\(\)$')" 1
	expect_eq "$(count_matching "$step" '^        run: rm -rf "\$\{RUNNER_TEMP:\?\}"/dc\.\*$')" 1
}

@test "role-accounts runs only in jobs with the sandbox or prod environment" {
	local job block found=0
	for job in $(job_ids "$RELEASE"); do
		block=$(job_block "$RELEASE" "$job")
		if [[ "$block" == *"publish-image.sh role-accounts"* ]]; then
			found=$((found + 1))
			expect_eq "$(count_matching "$block" "^    environment: \\$\\{\\{ inputs\\.practice && 'sandbox' \\|\\| 'prod' \\}\\}$")" 1
		fi
	done
	if ((found == 0)); then
		echo "no job runs role-accounts"
		return 1
	fi
}

# --- anonymous verify jobs -------------------------------------------------------------------------------------------

# check_no_credential_path <file> <job id> : the job has no way to get AWS credentials. Read with yq, so comments,
# quoting and the one-line `- { uses: ... }` step form can't hide anything: permissions is a map of read or none,
# with no id-token; no environment; the word secrets (any case) nowhere in the job; no job-level uses: and no step
# uses: but harden-runner and checkout; no AWS_* name anywhere in the job but AWS_EC2_METADATA_DISABLED, and that one
# only as an env key set to 'true'; and no secrets or AWS_ anywhere outside the jobs. YAML aliases (*x) are expanded
# first, as yq's has() doesn't see through them, and a `<<:` merge key anywhere fails the check: yq can let a merge
# overwrite a key written next to it (it depends on the yq version). Prints each problem; returns 1 if any, or if yq
# fails.
check_no_credential_path() {
	local file="$BATS_TEST_TMPDIR/expanded.yml" job=$2 json uses_list uses outside name metadata_text metadata_true merges
	local bad=0
	# The word secrets in any form (secrets.X, secrets['X'], toJSON(secrets), secrets: inherit) and any case (GitHub
	# reads SECRETS.X too), but not inside a name like the repo's. In the JSON a line break is the two characters \n,
	# so a secret at the start of a line follows \n, \r or \t.
	local secrets_re='(^|[^A-Za-z0-9_/-]|\\[nrt])secrets([^A-Za-z0-9_-]|$)'
	export JOB=$job
	if ! merges=$(yq '[.. | select(tag == "!!map") | keys[] | select(. == "<<")] | length' "$1"); then
		echo "yq could not read $1"
		return 1
	fi
	if [[ "$merges" != 0 ]]; then
		echo "the workflow has a <<: merge key"
		return 1
	fi
	if ! yq 'explode(.)' "$1" >"$file"; then
		echo "yq could not read $1"
		return 1
	fi
	if [[ "$(yq '.jobs | has(strenv(JOB))' "$file")" != true ]]; then
		echo "no job $job"
		return 1
	fi
	# The job as one line of JSON: no comments, every key and value quoted the same way.
	if ! json=$(yq -o json -I 0 '.jobs[strenv(JOB)]' "$file") ||
		! uses_list=$(yq '.jobs[strenv(JOB)].steps[] | select(has("uses")) | .uses' "$file") ||
		! outside=$(yq -o json 'del(.jobs)' "$file"); then
		echo "yq could not read $1"
		return 1
	fi
	if [[ "$(yq '.jobs[strenv(JOB)].permissions | [tag == "!!map", (has("id-token") | not),
		([.[] | select(. != "read") | select(. != "none")] | length) == 0] | all' "$file")" != true ]]; then
		echo "$job permissions are not a read-only map without id-token"
		bad=1
	fi
	if [[ "$(yq '.jobs[strenv(JOB)] | has("environment")' "$file")" != false ]]; then
		echo "$job has an environment"
		bad=1
	fi
	if printf '%s\n' "$json" | grep -qiE "$secrets_re"; then
		echo "$job reads secrets"
		bad=1
	fi
	if [[ "$(yq '.jobs[strenv(JOB)] | has("uses")' "$file")" != false ]]; then
		echo "$job calls a reusable workflow"
		bad=1
	fi
	for uses in $uses_list; do
		case "$uses" in
		step-security/harden-runner@* | actions/checkout@*) ;;
		*)
			echo "$job uses $uses"
			bad=1
			;;
		esac
	done
	for name in $(printf '%s\n' "$json" | grep -oE 'AWS_[A-Z0-9_]+' | sort -u); do
		if [[ "$name" != AWS_EC2_METADATA_DISABLED ]]; then
			echo "$job names $name"
			bad=1
		fi
	done
	metadata_text=$(printf '%s\n' "$json" | grep -oE 'AWS_EC2_METADATA_DISABLED' | wc -l | tr -d ' ')
	metadata_true=$(yq '[.jobs[strenv(JOB)] | .. | select(tag == "!!map") | to_entries[] |
		select(.key == "AWS_EC2_METADATA_DISABLED") | select(.value == "true") | select((.value | tag) == "!!str")] |
		length' "$file")
	if [[ "$metadata_text" != "$metadata_true" ]]; then
		echo "$job names AWS_EC2_METADATA_DISABLED other than as an env key set to 'true'"
		bad=1
	fi
	if printf '%s\n' "$outside" | grep -q 'AWS_'; then
		echo "the workflow names an AWS_ variable outside its jobs"
		bad=1
	fi
	if printf '%s\n' "$outside" | grep -qiE "$secrets_re"; then
		echo "the workflow reads secrets outside its jobs"
		bad=1
	fi
	return "$bad"
}

@test "verify-image: has no way to get AWS credentials" {
	run check_no_credential_path "$RELEASE" verify-image
	expect_status 0
	expect_eq "$output" ""
}

# credential_case <expected line> [<top-level lines>] : writes stdin (a job body, indented 4) as job "j" of a small
# workflow, after any top-level lines, and checks that check_no_credential_path prints exactly that line ("" for
# none) and fails (passes for "").
credential_case() {
	local file="$BATS_TEST_TMPDIR/workflow.yml"
	{
		printf 'name: t\non: workflow_dispatch\n%sjobs:\n  j:\n' "${2:-}"
		cat
	} >"$file"
	run check_no_credential_path "$file" j
	expect_eq "$output" "$1"
	if [[ -z "$1" ]]; then
		expect_status 0
	else
		expect_status 1
	fi
}

@test "check_no_credential_path: catches each way a job could get AWS credentials" {
	# The good job, and each rule broken once by a small change to it.
	local good='    permissions:
      contents: read
    steps:
      - uses: step-security/harden-runner@0000000000000000000000000000000000000000 # v2
      - { name: x, uses: actions/checkout@0000000000000000000000000000000000000000 }
      # uses: aws-actions/configure-aws-credentials@v4 (a comment, so it is not read)
      - run: echo "secrets-store-csi-driver-provider-aws"
        env:
          AWS_EC2_METADATA_DISABLED: '"'true'"'
'
	local permissions='    permissions:
      contents: read'
	local metadata="AWS_EC2_METADATA_DISABLED: 'true'"
	local metadata_message="j names AWS_EC2_METADATA_DISABLED other than as an env key set to 'true'"
	# changed <from> <to> : the good job with the first <from> replaced by <to>.
	changed() { printf '%s\n' "${good/"$1"/$2}"; }

	local permissions_message="j permissions are not a read-only map without id-token"
	credential_case "" <<<"$good"
	credential_case "$permissions_message" <<<"$(changed 'contents: read' 'id-token: write')"
	credential_case "$permissions_message" <<<"$(changed 'contents: read' 'contents: write')"
	credential_case "$permissions_message" <<<"$(changed "$permissions" '    permissions: write-all')"
	credential_case "$permissions_message" <<<"$(changed "$permissions" '')"
	credential_case "j has an environment" <<<"$(changed '    steps:' '    environment: sandbox
    steps:')"
	credential_case "j reads secrets" <<<"$(changed 'echo ' 'echo ${{ secrets.X }} ')"
	credential_case "j reads secrets" <<<"$(changed 'echo ' 'echo ${{ toJSON(secrets) }} ')"
	credential_case "j reads secrets" <<<"$(changed 'echo ' 'echo ${{ SECRETS.X }} ')"
	credential_case "j reads secrets" <<<"$good      - run: |
          echo \${{
          secrets.X }}"
	credential_case "j uses aws-actions/configure-aws-credentials@v4" <<<"$good
      - { name: y, uses: aws-actions/configure-aws-credentials@v4 }"
	credential_case "j calls a reusable workflow" <<<"    uses: ./.github/workflows/other.yml
$good"
	credential_case "j names AWS_ACCESS_KEY_ID" <<<"$(changed 'echo ' 'AWS_ACCESS_KEY_ID=x echo ')"
	credential_case "j names AWS_ROLE_ARN" <<<"$good          AWS_ROLE_ARN: arn"
	credential_case "$metadata_message" <<<"$(changed "$metadata" 'AWS_EC2_METADATA_DISABLED: false')"
	credential_case "$metadata_message" <<<"$(changed "$metadata" 'AWS_EC2_METADATA_DISABLED: true')"
	credential_case "$metadata_message" <<<"$(changed 'echo ' 'AWS_EC2_METADATA_DISABLED=false echo ')"
	credential_case "the workflow names an AWS_ variable outside its jobs" <<<"${good}env:
  AWS_REGION: us-east-1"
	credential_case "the workflow reads secrets outside its jobs" <<<"${good}env:
  K: \${{ secrets.KEY }}"
	# A merge that would overwrite the step's own uses: with checkout, and a step reused through a YAML alias.
	credential_case "the workflow has a <<: merge key" 'x-checkout: &c { uses: actions/checkout@v4 }
' <<<"$good      - { uses: aws-actions/configure-aws-credentials@v4, <<: *c }"
	credential_case "j uses aws-actions/configure-aws-credentials@v4" \
		'x-creds: &creds { uses: aws-actions/configure-aws-credentials@v4 }
' <<<"$good      - *creds"
	run check_no_credential_path "$BATS_TEST_TMPDIR/workflow.yml" other
	expect_eq "$output" "no job other"
}

@test "verify-image: needs build and publish-version-tags, reads only, and checks build's digest" {
	local block permissions step
	block=$(job_block "$RELEASE" verify-image)
	expect_eq "$(printf '%s\n' "$block" | needs_of | tr '\n' ' ')" "build publish-version-tags "
	expect_eq "$(count_matching "$block" "^    # Keep this guard in any future \`if:\`\\.$")" 1
	expect_eq "$(count_matching "$block" "^    if: github\\.repository == 'aws/secrets-store-csi-driver-provider-aws'$")" 1
	permissions=$(printf '%s\n' "$block" | awk '/^    permissions:$/ { inside = 1; next } inside && /^    [^ ]/ { exit } inside')
	expect_eq "$permissions" "      contents: read"
	expect_eq "$(count_matching "$block" '^    runs-on: ubuntu-24\.04$')" 1
	expect_eq "$(count_matching "$block" '^    timeout-minutes: 20$')" 1
	step_block "$block" "Checkout" | grep -qxF '          persist-credentials: false'
	expect_eq "$(yq '[.jobs["verify-image"].steps[].name] | join(", ")' "$RELEASE")" \
		"Harden Runner, Checkout, Work out the public tags, Install crane, Check the version tags anonymously"
	step=$(step_block "$block" "Install crane")
	expect_eq "$(count_matching "$step" '^        run: bash \.github/scripts/install-crane\.sh$')" 1
	step=$(step_block "$block" "Check the version tags anonymously")
	expect_eq "$(count_matching "$step" '^        run: bash \.github/scripts/verify-public-image\.sh version-tags$')" 1
	expect_eq "$(count_matching "$step" '^          DIGEST: \$\{\{ needs\.build\.outputs\.digest \}\}$')" 1
	expect_eq "$(count_matching "$step" '^          PUBLIC_REPO: \$\{\{ needs\.publish-version-tags\.outputs\.publicRepo \}\}$')" 1
	expect_eq "$(count_matching "$step" '^          VERSION_TAGS: \$\{\{ steps\.tags\.outputs\.versionTags \}\}$')" 1
	expect_eq "$(count_matching "$step" "^          AWS_EC2_METADATA_DISABLED: 'true'$")" 1
}

# --- public-image-integ ----------------------------------------------------------------------------------------------

@test "public-image-integ: tests the public repo, pinned by build's digest, with the secrets passed by name" {
	local block
	block=$(job_block "$RELEASE" public-image-integ)
	expect_eq "$(printf '%s\n' "$block" | needs_of | tr '\n' ' ')" "build publish-version-tags verify-image "
	expect_eq "$(count_matching "$block" "^    if: github\\.repository == 'aws/secrets-store-csi-driver-provider-aws'$")" 1
	expect_eq "$(count_matching "$block" '^    uses: \$/\.github/workflows/integ\.yml$')" 1
	expect_eq "$(count_matching "$block" '^      imageRepo: \$\{\{ needs\.publish-version-tags\.outputs\.publicRepo \}\}$')" 1
	expect_eq "$(count_matching "$block" '^      imageTagAmd64: \$\{\{ needs\.build\.outputs\.stageTag \}\}$')" 1
	expect_eq "$(count_matching "$block" '^      imageTagArm64: \$\{\{ needs\.build\.outputs\.stageTag \}\}$')" 1
	expect_eq "$(count_matching "$block" '^      imageDigest: \$\{\{ needs\.build\.outputs\.digest \}\}$')" 1
	expect_eq "$(count_matching "$block" '^      ROLE_ARN: \$\{\{ secrets\.ROLE_ARN \}\}$')" 1
	expect_eq "$(count_matching "$block" '^      POD_IDENTITY_ROLE_ARN: \$\{\{ secrets\.POD_IDENTITY_ROLE_ARN \}\}$')" 1
}

@test "public-image-integ: build's stageTag is the first version tag, in real and practice runs" {
	local practice stage first
	for practice in false true; do
		: >"$BATS_TEST_TMPDIR/out"
		GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out" VERSION=3.1.5 PRACTICE=$practice STAGING_REGISTRY=111122223333.dkr.ecr.us-west-2.amazonaws.com \
			GITHUB_RUN_ID=7 GITHUB_RUN_ATTEMPT=1 GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 \
			bash "$SCRIPTS_DIR/release-tags.sh" >/dev/null
		GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out" VERSION=3.1.5 PRACTICE=$practice GITHUB_RUN_ID=7 \
			bash "$SCRIPTS_DIR/public-tags.sh" >/dev/null
		stage=$(sed -n 's/^stageTag=//p' "$BATS_TEST_TMPDIR/out")
		first=$(sed -n 's/^versionTags=//p' "$BATS_TEST_TMPDIR/out" | cut -d' ' -f1)
		expect_eq "$stage" "$first"
	done
	expect_eq "$stage" rehearsal-7
}

# --- publish-alias-tags ----------------------------------------------------------------------------------------------

@test "publish-alias-tags: needs, guard, environment, permissions and output" {
	local block permissions
	block=$(job_block "$RELEASE" publish-alias-tags)
	expect_eq "$(printf '%s\n' "$block" | needs_of | tr '\n' ' ')" "build publish-version-tags verify-image public-image-integ "
	expect_eq "$(count_matching "$block" "^    if: github\\.repository == 'aws/secrets-store-csi-driver-provider-aws'$")" 1
	expect_eq "$(count_matching "$block" "^    environment: \\$\\{\\{ inputs\\.practice && 'sandbox' \\|\\| 'prod' \\}\\}$")" 1
	permissions=$(printf '%s\n' "$block" | awk '/^    permissions:$/ { inside = 1; next } inside && /^    [^ ]/ { exit } inside')
	expect_eq "$permissions" "      contents: read
      id-token: write"
	expect_eq "$(count_matching "$block" '^      previousDigests: \$\{\{ steps\.copy\.outputs\.previousDigests \}\}$')" 1
}

@test "publish-alias-tags: checks the repo, then credentials, then freshness, then the alias write" {
	local block repo tags accounts crane creds noenv fresh copy cleanup
	block=$(job_block "$RELEASE" publish-alias-tags)
	repo=$(step_line "$block" "Check the public repo is the one the version tags went to")
	tags=$(step_line "$block" "Work out the public tags")
	accounts=$(step_line "$block" "Check the role ARNs")
	crane=$(step_line "$block" "Install crane")
	creds=$(step_line "$block" "Get AWS credentials")
	noenv=$(step_line "$block" "Check no AWS keys reached the job environment")
	fresh=$(step_line "$block" "Check no newer release is published")
	copy=$(step_line "$block" "Point the alias tags at the tested image")
	cleanup=$(step_line "$block" "Remove any registry logins left behind")
	if ! ((repo < tags && tags < accounts && accounts < crane && crane < creds && creds < noenv &&
		noenv < fresh && fresh < copy && copy < cleanup)); then
		echo "order: repo $repo, tags $tags, accounts $accounts, crane $crane, creds $creds, no-env $noenv, fresh $fresh, copy $copy, cleanup $cleanup"
		return 1
	fi
	# Nothing runs between the freshness check and the alias writes.
	expect_eq "$(printf '%s\n' "$block" | sed -n 's/^      - name: //p' | grep -A1 -xF "Check no newer release is published" | tail -n 1)" \
		"Point the alias tags at the tested image"
}
