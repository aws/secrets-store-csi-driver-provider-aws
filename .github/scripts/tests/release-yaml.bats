#!/usr/bin/env bats
#
# Structure tests for the release workflow's YAML. actionlint can't check what these check (and can't parse
# release.yml's self-repository reusable call), so these checks verify how jobs and steps are wired.
# Newer checks read the YAML with yq (yq_job, yq_step). The older line-based ones follow image-check.bats: awk pulls
# out one job or step block, and each test asserts exact lines in it. Those parsers rely on this repo's layout: jobs
# at 2 spaces, job keys at 4, steps at "      - name:".
#
# One section per part of the release workflow, each headed "# --- <part> ---" with what it covers.

load test_helper

RELEASE="$REAL_REPO/.github/workflows/release.yml"
CHART_RELEASE="$REAL_REPO/.github/workflows/release-chart.yml"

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

# count_matching <text> <extended regex> : the number of lines of text matching it.
count_matching() { printf '%s\n' "$1" | grep -cE -- "$2" || true; }

# yq_job <job id> <yq expression> : the expression's result for that job of release.yml, e.g. yq_job build '.needs'.
# yq reads the YAML the way GitHub does, so quoting, comments and layout can't change the result. If yq fails, it
# prints nothing, so the check comparing its result fails.
yq_job() { JOB=$1 yq "explode(.) | .jobs[strenv(JOB)] | $2" "$RELEASE"; }

# yq_step <job id> <step name> <yq expression> : the same for one step of that job. Prints nothing unless the job has
# exactly one step with that name.
yq_step() {
	local count
	count=$(JOB=$1 STEP=$2 yq 'explode(.) | [.jobs[strenv(JOB)].steps[] | select(.name == strenv(STEP))] | length' "$RELEASE") ||
		return 1
	if [[ "$count" != 1 ]]; then
		echo "$1 has $count steps named $2" >&2
		return 1
	fi
	JOB=$1 STEP=$2 yq "explode(.) | .jobs[strenv(JOB)].steps[] | select(.name == strenv(STEP)) | $3" "$RELEASE"
}

# The number of strings in the job that read the publish role's login outputs (steps.aws.outputs).
publish_key_reads() { yq_job "$1" '[.. | select(tag == "!!str") | select(test("steps[.]aws[.]outputs"))] | length'; }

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
	if ((refs < 5)); then
		echo "only $refs needs.*.outputs references found; is the parser reading the file?"
		return 1
	fi
	job_ids "$RELEASE" | grep -qxF publish-version-tags
}

@test "release-chart.yml: every needs.<job>.outputs reference names a job in that job's own needs" {
	run check_direct_needs "$CHART_RELEASE"
	expect_status 0
	expect_eq "$output" ""
	# Not vacuous: the parser finds the jobs that read extract-image-info's outputs.
	job_ids "$CHART_RELEASE" | grep -qxF check-image-public
	job_ids "$CHART_RELEASE" | grep -qxF integration-tests
}

# --- triggers and the caller check -----------------------------------------------------------------------------------

CALLER_CHECK="Check what started the run"
OURS=aws/secrets-store-csi-driver-provider-aws/.github/workflows

@test "release.yml: a call takes the same inputs as a run by hand, and exactly the two integ secrets" {
	local inputs='.inputs | to_entries | map(.key + " " + .value.type + " " + (.value.required // false | tostring) +
		" " + (.value.default // "-" | tostring)) | join(", ")'
	expect_eq "$(yq ".on.workflow_dispatch | $inputs" "$RELEASE")" "version string true -, practice boolean false true"
	expect_eq "$(yq ".on.workflow_call | $inputs" "$RELEASE")" "version string true -, practice boolean false true"
	expect_eq "$(yq '.on | keys | join(" ")' "$RELEASE")" "workflow_dispatch workflow_call"
	expect_eq "$(yq '.on.workflow_call.secrets | to_entries | map(.key + " " + (.value.required | tostring)) |
		join(", ")' "$RELEASE")" "ROLE_ARN true, POD_IDENTITY_ROLE_ARN true"
}

@test "validate-version: the caller check runs after harden-runner and before checkout, on env values only" {
	local job=validate-version
	expect_eq "$(yq_job $job '.steps[0].uses | sub("@.*", "")')" step-security/harden-runner
	expect_eq "$(yq_job $job '.steps[1].name')" "$CALLER_CHECK"
	expect_eq "$(yq_job $job '.steps[2].name')" Checkout
	expect_eq "$(yq_step $job "$CALLER_CHECK" 'keys | join(" ")')" "name run env"
	expect_eq "$(yq_step $job "$CALLER_CHECK" '.env | to_entries | map(.key + "=" + .value) | join(" ")')" \
		'EVENT_NAME=${{ github.event_name }} WORKFLOW_REF=${{ github.workflow_ref }} JOB_WORKFLOW_REF=${{ job.workflow_ref }} PRACTICE=${{ inputs.practice }}'
	expect_eq "$(yq_step $job "$CALLER_CHECK" '.run | test("[$][{][{]")')" false
}

@test "release.yml: every job needs validate-version, directly or through another job" {
	local job todo next seen need
	for job in $(yq '.jobs | keys | .[]' "$RELEASE"); do
		[[ "$job" == validate-version ]] && continue
		todo=$job seen=" "
		while [[ -n "$todo" ]]; do
			next=""
			for need in $todo; do
				[[ "$seen" == *" $need "* ]] && continue
				seen="$seen$need "
				next="$next $(yq_job "$need" '[.needs] | flatten | .[] | select(. != null)' | tr '\n' ' ')"
			done
			todo=$(printf '%s' "$next" | tr -s ' ')
			todo=${todo# }
		done
		if [[ "$seen" != *" validate-version "* ]]; then
			echo "a job does not reach validate-version: $seen"
			return 1
		fi
	done
}

# caller_case <event> <workflow ref> <practice> [<refusal line>] : runs the caller check's run: text from release.yml
# with these values; it passes when no refusal is given, otherwise fails with exactly that line.
caller_case() {
	local script
	script=$(yq_step validate-version "$CALLER_CHECK" '.run')
	EVENT_NAME=$1 WORKFLOW_REF=$2 PRACTICE=$3 JOB_WORKFLOW_REF=$OURS/release.yml@refs/heads/main \
		run bash -eo pipefail -c "$script"
	expect_eq "${lines[0]}" "started by $2 ($1); this job is in $OURS/release.yml@refs/heads/main"
	if [[ -z "${4:-}" ]]; then
		expect_status 0
		expect_eq "${#lines[@]}" 1
	else
		expect_status 1
		expect_eq "${lines[1]}" "$4"
	fi
}

@test "validate-version: the caller check allows release.yml by hand and the heartbeat's practice run, on main" {
	local main=refs/heads/main practice
	for practice in true false; do
		caller_case workflow_dispatch "$OURS/release.yml@$main" $practice
	done
	caller_case schedule "$OURS/heartbeat.yml@$main" true
	caller_case workflow_dispatch "$OURS/heartbeat.yml@$main" true
}

@test "validate-version: the caller check refuses any other repo, ref, file, event or a real run from the heartbeat" {
	local ref event practice
	while read -r event ref practice; do
		caller_case "$event" "$ref" "$practice" \
			"::error::$ref ($event) may not start this workflow: only release.yml by hand, or heartbeat.yml for a practice run, on main"
	done <<EOF
workflow_dispatch someone/fork/.github/workflows/release.yml@refs/heads/main true
schedule someone/fork/.github/workflows/heartbeat.yml@refs/heads/main true
workflow_dispatch $OURS/release.yml@refs/heads/try true
schedule $OURS/heartbeat.yml@refs/heads/try true
workflow_dispatch $OURS/release.yml@refs/tags/3.2.0 true
workflow_dispatch $OURS/heartbeat.yml@refs/tags/3.2.0 true
pull_request $OURS/release.yml@refs/pull/1/merge true
pull_request $OURS/heartbeat.yml@refs/pull/1/merge true
workflow_dispatch $OURS/caller-test.yml@refs/heads/main true
schedule $OURS/integ.yml@refs/heads/main true
schedule $OURS/heartbeat.yml@refs/heads/main false
workflow_dispatch $OURS/heartbeat.yml@refs/heads/main false
push $OURS/heartbeat.yml@refs/heads/main true
schedule $OURS/release.yml@refs/heads/main true
push $OURS/release.yml@refs/heads/main true
EOF
}

# --- build -----------------------------------------------------------------------------------------------------------

@test "build: practice environment when practice, staging otherwise, and the staging repo name from its settings" {
	expect_eq "$(yq_job build '.environment')" "\${{ inputs.practice && 'practice' || 'staging' }}"
	expect_eq "$(yq_step build 'Work out tags, build args and labels' '.env | keys | join(" ")')" \
		"VERSION PRACTICE STAGING_REGISTRY STAGING_REPO_NAME"
	expect_eq "$(yq_step build 'Work out tags, build args and labels' '.env.STAGING_REPO_NAME')" \
		'${{ vars.STAGING_REPO_NAME }}'
	# The scripts after it use the address release-tags.sh checked, not one made from the settings again.
	expect_eq "$(yq_step build 'Log in to the staging registry' '.env.IMAGE_REPO')" '${{ steps.tags.outputs.imageRepo }}'
	expect_eq "$(yq_step build 'Check the pushed image' '.env.IMAGE_REPO')" '${{ steps.tags.outputs.imageRepo }}'
}

# --- publish-version-tags --------------------------------------------------------------------------------------------

@test "publish-version-tags: needs build and integ, and keeps the repo guard" {
	local block
	block=$(job_block "$RELEASE" publish-version-tags)
	expect_eq "$(printf '%s\n' "$block" | needs_of | tr '\n' ' ')" "build integ "
	expect_eq "$(count_matching "$block" "^    # Keep this guard in any future \`if:\`\\.$")" 1
	expect_eq "$(count_matching "$block" "^    if: github\\.repository == 'aws/secrets-store-csi-driver-provider-aws'$")" 1
	expect_eq "$(count_matching "$block" '^    if:')" 1
}

@test "publish-version-tags: one real and one practice release at a time, under the release-image-real and release-image-practice groups" {
	# yq keeps only the last of two same-named keys, so count the line too.
	expect_eq "$(count_matching "$(cat "$RELEASE")" '^concurrency:$')" 1
	# One group per mode: a real run waiting for approval doesn't hold up practice runs.
	expect_eq "$(yq '.concurrency.group' "$RELEASE")" "release-image-\${{ inputs.practice && 'practice' || 'real' }}"
	expect_eq "$(yq '.concurrency["cancel-in-progress"]' "$RELEASE")" false
	# Without it, a new run would cancel a run that is still waiting in the group.
	expect_eq "$(yq '.concurrency.queue' "$RELEASE")" max
	# A job-level group would let that job run beside another release.
	expect_eq "$(yq '[.jobs[] | select(has("concurrency"))] | length' "$RELEASE")" 0
}

@test "every job with id-token: write blocks egress, or calls integ.yml" {
	local job jobs
	jobs=$(yq '[.jobs | to_entries[] | select(.value.permissions["id-token"] == "write") | .key] | join(" ")' "$RELEASE")
	expect_eq "$jobs" "build integ publish-version-tags public-image-integ publish-alias-tags"
	for job in build publish-version-tags publish-alias-tags; do
		expect_eq "$(yq_job $job '.steps[0].uses | sub("@.*", "")')" step-security/harden-runner
		expect_eq "$(yq_job $job '.steps[0].with["egress-policy"]')" block
	done
	for job in integ public-image-integ; do
		expect_eq "$(yq_job $job '.uses')" '$/.github/workflows/integ.yml'
	done
}

@test "the blocking jobs allow only exact hosts on 443, apart from GitHub's own OIDC token hosts" {
	local job endpoints staging
	for job in build publish-version-tags publish-alias-tags; do
		# The staging registry comes from this run's environment (through build), so no account ID is in the code.
		# publish-alias-tags reads only ECR Public.
		case $job in
		build) staging='${{ vars.STAGING_REGISTRY }}:443' ;;
		publish-version-tags) staging='${{ needs.build.outputs.stagingRegistry }}:443' ;;
		*) staging='' ;;
		esac
		# One entry per line. An expression has spaces inside its braces, so it is matched whole.
		endpoints=$(yq_job $job '.steps[0].with["allowed-endpoints"]' | grep -oE '\$\{\{[^}]*\}\}:443|[^ ]+')
		expect_eq "$(printf '%s\n' "$endpoints" | grep -cxF -- "${staging:-<none>}" || true)" "$([[ -n $staging ]] && echo 1 || echo 0)"
		# Anything left after dropping exact host:443 entries, the one wildcard and the staging registry is wrong.
		expect_eq "$(printf '%s\n' "$endpoints" | grep -vxE '[a-z0-9.-]+:443' |
			grep -vxF -e '*.actions.githubusercontent.com:443' -e "${staging:-<none>}" || true)" ""
		expect_eq "$(count_matching "$endpoints" 'dkr\.ecr|[0-9]{12}')" 0
	done
	expect_eq "$(yq_job build '.outputs.stagingRegistry')" '${{ steps.tags.outputs.registry }}'
}

@test "publish-version-tags: practice environment when practice, prod otherwise" {
	expect_eq "$(yq_job publish-version-tags '.environment')" "\${{ inputs.practice && 'practice' || 'prod' }}"
	# yq keeps only the last of two same-named keys, so count the lines too.
	expect_eq "$(count_matching "$(job_block "$RELEASE" publish-version-tags)" '^    environment:')" 1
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
	expect_eq "$(yq_job publish-version-tags '.outputs | to_entries | map(.key + ": " + .value) | join(", ")')" \
		'publicRepo: ${{ steps.write.outputs.publicRepo }}'
	expect_eq "$(yq_step publish-version-tags "Point the version tags at the signed image" '.id')" write
}

@test "publish-version-tags: pre-check, untagged copy, sign, then the version tags, all after the credential checks" {
	local job=publish-version-tags block copy="Copy the tested image to the public repo, with no tag"
	local write="Point the version tags at the signed image"
	block=$(job_block "$RELEASE" $job)
	# Every step, in order: the signing comes between the copy and the tag writes, so no version tag points at an
	# unsigned image.
	expect_eq "$(yq_job $job '[.steps[].name] | join(", ")')" \
		"Harden Runner, Checkout, Work out the public tags, Check the role ARNs, Install crane, Install cosign, Get AWS credentials, Get the staging pull credentials, Check no AWS keys reached the job environment, Check the version tags are free, $copy, Sign the tested image, $write, Remove any registry logins left behind"
	# crane and cosign are installed before any AWS credentials exist, so those steps get none.
	expect_eq "$(yq_step $job "Install crane" 'keys | join(" ")')" "name run"
	expect_eq "$(yq_step $job "Install crane" '.run')" "bash .github/scripts/install-crane.sh"
	expect_eq "$(yq_step $job "Install cosign" 'keys | join(" ")')" "name run"
	expect_eq "$(yq_step $job "Install cosign" '.run')" "bash .github/scripts/sign-image.sh install-cosign"
	expect_eq "$(yq_step $job "Check the version tags are free" '.run')" \
		"bash .github/scripts/publish-image.sh precheck-version-tags"
	expect_eq "$(yq_step $job "$copy" '.run')" "bash .github/scripts/publish-image.sh copy-image"
	expect_eq "$(yq_step $job "Sign the tested image" '.run')" "bash .github/scripts/sign-image.sh sign"
	expect_eq "$(yq_step $job "$write" '.run')" "bash .github/scripts/publish-image.sh write-version-tags"
	# The order alone keeps the tags after the signature (write-version-tags doesn't check it), so a failed step
	# must stop the job: only the logins cleanup has an if (always()), no step or the job may continue on error,
	# and the copy, sign and tag steps have no other keys.
	expect_eq "$(yq_job $job '[.steps[] | select(has("if")) | .name + ": " + .if] | join(", ")')" \
		"Remove any registry logins left behind: always()"
	expect_eq "$(yq_job $job '[.steps[] | select(has("continue-on-error")) | .name] | length')" 0
	expect_eq "$(yq_job $job 'has("continue-on-error")')" false
	expect_eq "$(yq_step $job "$copy" 'keys | join(" ")')" "name run env"
	expect_eq "$(yq_step $job "Sign the tested image" 'keys | join(" ")')" "name run env"
	expect_eq "$(yq_step $job "$write" 'keys | join(" ")')" "name id run env"
	# No other step writes to the public repo (comment lines aside): the copy, the signature next to it, the tags.
	expect_eq "$(printf '%s\n' "$block" | grep -v '^ *#' |
		grep -cE 'copy-image|write-version-tags|sign-image\.sh sign|cosign (sign|attest|attach|copy)|crane (copy|tag|push|mutate|append|delete)|docker (image )?push|ecr-public (put-image|batch-delete-image)' || true)" 3
}

@test "publish-version-tags: the tag step gets the publish role's keys and the version tags, and nothing from staging" {
	local job=publish-version-tags write="Point the version tags at the signed image"
	expect_eq "$(yq_step $job "$write" '.env | keys | join(" ")')" \
		"AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN PUBLIC_REPO PRACTICE DIGEST VERSION_TAGS"
	expect_eq "$(yq_step $job "$write" '.env.AWS_ACCESS_KEY_ID')" '${{ steps.aws.outputs.aws-access-key-id }}'
	expect_eq "$(yq_step $job "$write" '.env.AWS_SECRET_ACCESS_KEY')" '${{ steps.aws.outputs.aws-secret-access-key }}'
	expect_eq "$(yq_step $job "$write" '.env.AWS_SESSION_TOKEN')" '${{ steps.aws.outputs.aws-session-token }}'
	expect_eq "$(yq_step $job "$write" '.env.PUBLIC_REPO')" '${{ vars.PUBLIC_REPO }}'
	expect_eq "$(yq_step $job "$write" '.env.PRACTICE')" '${{ inputs.practice }}'
	expect_eq "$(yq_step $job "$write" '.env.DIGEST')" '${{ needs.build.outputs.digest }}'
	expect_eq "$(yq_step $job "$write" '.env.VERSION_TAGS')" '${{ steps.tags.outputs.versionTags }}'
}

@test "publish-version-tags: the sign step signs build's digest in vars.PUBLIC_REPO with the publish role's keys" {
	local job=publish-version-tags sign="Sign the tested image"
	# Exactly these inputs: GitHub sets the id-token request variables itself.
	expect_eq "$(yq_step $job "$sign" '.env | keys | join(" ")')" \
		"AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN PUBLIC_REPO PRACTICE DIGEST JOB_WORKFLOW_REF"
	expect_eq "$(yq_step $job "$sign" '.env.DIGEST')" '${{ needs.build.outputs.digest }}'
	# The file this job is in (release.yml), not GITHUB_WORKFLOW_REF, which names the caller in a called run.
	expect_eq "$(yq_step $job "$sign" '.env.JOB_WORKFLOW_REF')" '${{ job.workflow_ref }}'
	expect_eq "$(yq_step $job "$sign" '.env.PUBLIC_REPO')" '${{ vars.PUBLIC_REPO }}'
	expect_eq "$(yq_step $job "$sign" '.env.PRACTICE')" '${{ inputs.practice }}'
	expect_eq "$(yq_step $job "$sign" '.env.AWS_ACCESS_KEY_ID')" '${{ steps.aws.outputs.aws-access-key-id }}'
	expect_eq "$(yq_step $job "$sign" '.env.AWS_SECRET_ACCESS_KEY')" '${{ steps.aws.outputs.aws-secret-access-key }}'
	expect_eq "$(yq_step $job "$sign" '.env.AWS_SESSION_TOKEN')" '${{ steps.aws.outputs.aws-session-token }}'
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
	step="Copy the tested image to the public repo, with no tag"
	expect_eq "$(yq_step publish-version-tags "$step" '.env.STAGING_PULL_ACCESS_KEY_ID')" \
		'${{ steps.pull.outputs.aws-access-key-id }}'
	expect_eq "$(yq_step publish-version-tags "$step" '.env.STAGING_PULL_SECRET_ACCESS_KEY')" \
		'${{ steps.pull.outputs.aws-secret-access-key }}'
	expect_eq "$(yq_step publish-version-tags "$step" '.env.STAGING_PULL_SESSION_TOKEN')" \
		'${{ steps.pull.outputs.aws-session-token }}'
	# Nothing in the workflow chains roles.
	expect_eq "$(grep -cE 'sts assume-role|role-chaining' "$RELEASE" || true)" 0
}

@test "publish-version-tags: the digest comes from build, and only the copy, sign and tag steps get the publish keys" {
	local job=publish-version-tags check="Check the version tags are free"
	local copy="Copy the tested image to the public repo, with no tag" sign="Sign the tested image"
	expect_eq "$(yq_step $job "$check" '.env.DIGEST')" '${{ needs.build.outputs.digest }}'
	expect_eq "$(yq_step $job "$copy" '.env.DIGEST')" '${{ needs.build.outputs.digest }}'
	# The check step reads anonymously, so it gets these and nothing else.
	expect_eq "$(yq_step $job "$check" '.env | keys | join(" ")')" "PUBLIC_REPO PRACTICE DIGEST VERSION_TAGS"
	expect_eq "$(yq_step $job "$copy" '.env.AWS_ACCESS_KEY_ID')" '${{ steps.aws.outputs.aws-access-key-id }}'
	expect_eq "$(yq_step $job "$copy" '.env.AWS_SECRET_ACCESS_KEY')" '${{ steps.aws.outputs.aws-secret-access-key }}'
	expect_eq "$(yq_step $job "$copy" '.env.AWS_SESSION_TOKEN')" '${{ steps.aws.outputs.aws-session-token }}'
	expect_eq "$(yq_step $job "$copy" '.env.IMAGE_REPO')" '${{ needs.build.outputs.imageRepo }}'
	# The sign step logs in with the same keys to push the signature next to the image.
	expect_eq "$(yq_step $job "$sign" '.env.AWS_ACCESS_KEY_ID')" '${{ steps.aws.outputs.aws-access-key-id }}'
	expect_eq "$(yq_step $job "$sign" '.env.AWS_SECRET_ACCESS_KEY')" '${{ steps.aws.outputs.aws-secret-access-key }}'
	expect_eq "$(yq_step $job "$sign" '.env.AWS_SESSION_TOKEN')" '${{ steps.aws.outputs.aws-session-token }}'
	# The copy, sign and tag steps' 3 keys each are the only reads of the publish login in the job.
	expect_eq "$(publish_key_reads $job)" 9
}

@test "release.yml: no job or step env gets the publish account" {
	# The account only feeds allowed-account-ids on the login steps; no script reads it. Each check looks at every
	# env map in the workflow, job-level and step-level: first the names, then the values.
	expect_eq "$(yq 'explode(.) | [.jobs[] | (.env, (.steps // [])[].env) | select(. != null) |
		keys[] | select(. == "PUBLISH_ACCOUNT_ID")] | length' "$RELEASE")" 0
	expect_eq "$(yq 'explode(.) | [.jobs[] | (.env, (.steps // [])[].env) | select(. != null) |
		.[] | select(tag == "!!str") | select(test("publishAccountId"))] | length' "$RELEASE")" 0
}

@test "publish-version-tags: a final always() step removes any leftover DOCKER_CONFIG" {
	local step
	step=$(step_block "$(job_block "$RELEASE" publish-version-tags)" "Remove any registry logins left behind")
	expect_eq "$(count_matching "$step" '^        if: always\(\)$')" 1
	expect_eq "$(count_matching "$step" '^        run: rm -rf "\$\{RUNNER_TEMP:\?\}"/dc\.\*$')" 1
}

@test "role-accounts runs only in jobs with the practice or prod environment" {
	local job block found=0
	for job in $(job_ids "$RELEASE"); do
		block=$(job_block "$RELEASE" "$job")
		if [[ "$block" == *"publish-image.sh role-accounts"* ]]; then
			found=$((found + 1))
			expect_eq "$job: $(yq_job "$job" '.environment')" "$job: \${{ inputs.practice && 'practice' || 'prod' }}"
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
# only as an env key set to 'true'; and no secrets or AWS_ anywhere outside the jobs, apart from the secrets a
# workflow_call declares (on.workflow_call.secrets, which only names them). YAML aliases (*x) are expanded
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
		! outside=$(yq -o json 'del(.jobs) | del(.on.workflow_call.secrets)' "$file"); then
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

@test "verify-image and verify-alias-tags: have no way to get AWS credentials" {
	local job
	for job in verify-image verify-alias-tags; do
		run check_no_credential_path "$RELEASE" "$job"
		expect_status 0
		expect_eq "$output" ""
	done
}

# credential_case <expected line> [<top-level lines>] [<on: block>] : writes stdin (a job body, indented 4) as job "j"
# of a small workflow, after any top-level lines, and checks that check_no_credential_path prints exactly that line
# ("" for none) and fails (passes for ""). The on: block, if given, replaces the default `on: workflow_dispatch`
# (never both: GitHub rejects a second on:, while yq keeps the last one).
credential_case() {
	local file="$BATS_TEST_TMPDIR/workflow.yml"
	{
		printf 'name: t\n%s%sjobs:\n  j:\n' "${3:-$'on: workflow_dispatch\n'}" "${2:-}"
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
	credential_case "j has an environment" <<<"$(changed '    steps:' '    environment: practice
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
	# The secrets a workflow_call declares are allowed; a secrets read anywhere else in on.workflow_call is not.
	local call_secrets='    secrets:
      ROLE_ARN:
        required: true
'
	credential_case "" "" "on:
  workflow_call:
$call_secrets" <<<"$good"
	credential_case "the workflow reads secrets outside its jobs" "" "on:
  workflow_call:
    inputs:
      x:
        type: string
        default: \${{ secrets.KEY }}
$call_secrets" <<<"$good"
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
	local job=public-image-integ
	expect_eq "$(yq_job $job '.needs | join(" ")')" "build publish-version-tags verify-image"
	expect_eq "$(yq_job $job '.if')" "github.repository == 'aws/secrets-store-csi-driver-provider-aws'"
	expect_eq "$(yq_job $job '.uses')" '$/.github/workflows/integ.yml'
	expect_eq "$(yq_job $job '.with.imageRepo')" '${{ needs.publish-version-tags.outputs.publicRepo }}'
	expect_eq "$(yq_job $job '.with.imageTagAmd64')" '${{ needs.build.outputs.stageTag }}'
	expect_eq "$(yq_job $job '.with.imageTagArm64')" '${{ needs.build.outputs.stageTag }}'
	expect_eq "$(yq_job $job '.with.imageDigest')" '${{ needs.build.outputs.digest }}'
	# Exactly these 2 secrets, by name (`secrets: inherit` is a string, so yq fails and the check does too).
	expect_eq "$(yq_job $job '.secrets | to_entries | map(.key + "=" + .value) | join(" ")')" \
		'ROLE_ARN=${{ secrets.ROLE_ARN }} POD_IDENTITY_ROLE_ARN=${{ secrets.POD_IDENTITY_ROLE_ARN }}'
}

@test "public-image-integ: build's stageTag is the first version tag, in real and practice runs" {
	local practice stage first repo_name
	for practice in false true; do
		: >"$BATS_TEST_TMPDIR/out"
		repo_name=ascp
		if [[ "$practice" == true ]]; then
			repo_name=ascp-practice
		fi
		GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out" VERSION=3.1.5 PRACTICE=$practice STAGING_REGISTRY=111122223333.dkr.ecr.us-west-2.amazonaws.com \
			STAGING_REPO_NAME=$repo_name \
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
	local job=publish-alias-tags
	expect_eq "$(yq_job $job '.needs | join(" ")')" "build publish-version-tags verify-image public-image-integ"
	expect_eq "$(yq_job $job '.if')" "github.repository == 'aws/secrets-store-csi-driver-provider-aws'"
	expect_eq "$(yq_job $job '.environment')" "\${{ inputs.practice && 'practice' || 'prod' }}"
	expect_eq "$(yq_job $job '.permissions | to_entries | map(.key + ": " + .value) | join(", ")')" \
		"contents: read, id-token: write"
	expect_eq "$(yq_job $job '.outputs | to_entries | map(.key + ": " + .value) | join(", ")')" \
		'previousDigests: ${{ steps.copy.outputs.previousDigests }}'
}

@test "publish-alias-tags: checks the repo, then credentials, then freshness, then the alias write" {
	local job=publish-alias-tags
	# Every step, in order, so nothing runs between the freshness check and the alias writes.
	expect_eq "$(yq_job $job '[.steps[].name] | join(", ")')" "Harden Runner, Checkout, \
Check the public repo is the one the version tags went to, Work out the public tags, Check the role ARNs, \
Install crane, Get AWS credentials, Check no AWS keys reached the job environment, \
Check no newer release is published, Point the alias tags at the tested image, Remove any registry logins left behind"
	# crane is installed with the shared script, before any AWS credentials exist, and the step has no env or with.
	expect_eq "$(yq_step $job "Install crane" 'keys | join(" ")')" "name run"
	expect_eq "$(yq_step $job "Install crane" '.run')" "bash .github/scripts/install-crane.sh"
}

@test "publish-alias-tags: the alias step takes the digest from build and the publish role's keys from step outputs" {
	local job=publish-alias-tags creds="Get AWS credentials" fresh="Check no newer release is published"
	local alias="Point the alias tags at the tested image" cleanup="Remove any registry logins left behind"
	expect_eq "$(yq_step $job "$creds" '.with["role-to-assume"]')" '${{ vars.PUBLISH_ROLE_ARN }}'
	expect_eq "$(yq_step $job "$creds" '.with["role-session-name"]')" \
		'ascp-publish-${{ github.run_id }}-${{ github.run_attempt }}'
	expect_eq "$(yq_step $job "$creds" '.with["allowed-account-ids"]')" '${{ steps.accounts.outputs.publishAccountId }}'
	expect_eq "$(yq_step $job "$creds" '.with["output-credentials"]')" true
	expect_eq "$(yq_step $job "$creds" '.with["output-env-credentials"]')" false
	# The freshness check reads anonymously, so it gets these and nothing else.
	expect_eq "$(yq_step $job "$fresh" '.env | keys | join(" ")')" "PUBLIC_REPO PRACTICE VERSION"
	expect_eq "$(yq_step $job "$alias" '.run')" "bash .github/scripts/publish-image.sh copy-alias-tags"
	expect_eq "$(yq_step $job "$alias" '.env.DIGEST')" '${{ needs.build.outputs.digest }}'
	expect_eq "$(yq_step $job "$alias" '.env.AWS_ACCESS_KEY_ID')" '${{ steps.aws.outputs.aws-access-key-id }}'
	expect_eq "$(yq_step $job "$alias" '.env.AWS_SECRET_ACCESS_KEY')" '${{ steps.aws.outputs.aws-secret-access-key }}'
	expect_eq "$(yq_step $job "$alias" '.env.AWS_SESSION_TOKEN')" '${{ steps.aws.outputs.aws-session-token }}'
	expect_eq "$(yq_step $job "$alias" '.env.ALIAS_TAGS')" '${{ steps.tags.outputs.aliasTags }}'
	expect_eq "$(yq_step $job "$alias" '.env.PREVIOUS_RELEASE_DIGEST')" '${{ steps.fresh.outputs.previousReleaseDigest }}'
	# The alias step's 3 keys are the only reads of the publish login in the job.
	expect_eq "$(publish_key_reads $job)" 3
	expect_eq "$(yq_step $job "$cleanup" '.if')" 'always()'
	expect_eq "$(yq_step $job "$cleanup" '.run')" 'rm -rf "${RUNNER_TEMP:?}"/dc.*'
}

# --- verify-alias-tags -----------------------------------------------------------------------------------------------

@test "verify-alias-tags: needs the alias job, reads only, and checks build's digest against its digest list" {
	local job=verify-alias-tags check="Check the alias tags anonymously"
	expect_eq "$(yq_job $job '.needs | join(" ")')" "build publish-version-tags publish-alias-tags"
	# yq drops comments, so the guard comment is matched in the job's text.
	expect_eq "$(count_matching "$(job_block "$RELEASE" $job)" "^    # Keep this guard in any future \`if:\`\\.$")" 1
	expect_eq "$(yq_job $job '.if')" "github.repository == 'aws/secrets-store-csi-driver-provider-aws'"
	expect_eq "$(yq_job $job '.permissions | to_entries | map(.key + ": " + .value) | join(", ")')" "contents: read"
	expect_eq "$(yq_job $job '.["runs-on"]')" ubuntu-24.04
	expect_eq "$(yq_job $job '.["timeout-minutes"]')" 30
	expect_eq "$(yq_job $job '[.steps[].name] | join(", ")')" \
		"Harden Runner, Checkout, Work out the public tags, Install crane, Check the alias tags anonymously, Install cosign, Check the signature anonymously, Record that every check passed"
	expect_eq "$(yq_step $job Checkout '.with["persist-credentials"]')" false
	expect_eq "$(yq_step $job "Install crane" 'keys | join(" ")')" "name run"
	expect_eq "$(yq_step $job "Install crane" '.run')" "bash .github/scripts/install-crane.sh"
	expect_eq "$(yq_step $job "$check" '.run')" "bash .github/scripts/verify-public-image.sh alias-tags"
	# Exactly these inputs, and the metadata guard as the string 'true'.
	expect_eq "$(yq_step $job "$check" '.env | keys | join(" ")')" \
		"AWS_EC2_METADATA_DISABLED PUBLIC_REPO PRACTICE DIGEST ALIAS_TAGS PREVIOUS_DIGESTS"
	expect_eq "$(yq_step $job "$check" '.env.AWS_EC2_METADATA_DISABLED | tag + " " + .')" '!!str true'
	expect_eq "$(yq_step $job "$check" '.env.PUBLIC_REPO')" '${{ needs.publish-version-tags.outputs.publicRepo }}'
	expect_eq "$(yq_step $job "$check" '.env.PRACTICE')" '${{ inputs.practice }}'
	expect_eq "$(yq_step $job "$check" '.env.DIGEST')" '${{ needs.build.outputs.digest }}'
	expect_eq "$(yq_step $job "$check" '.env.ALIAS_TAGS')" '${{ steps.tags.outputs.aliasTags }}'
	expect_eq "$(yq_step $job "$check" '.env.PREVIOUS_DIGESTS')" '${{ needs.publish-alias-tags.outputs.previousDigests }}'
}

@test "verify-alias-tags: then checks build's digest's signature anonymously, after installing cosign" {
	# The step order is checked in the test above.
	local job=verify-alias-tags check="Check the signature anonymously"
	expect_eq "$(yq_step $job "Install cosign" 'keys | join(" ")')" "name run"
	expect_eq "$(yq_step $job "Install cosign" '.run')" "bash .github/scripts/sign-image.sh install-cosign"
	expect_eq "$(yq_step $job "$check" '.run')" "bash .github/scripts/sign-image.sh verify"
	# Exactly these inputs, and the metadata guard as the string 'true': no credentials and no registry override.
	expect_eq "$(yq_step $job "$check" '.env | keys | join(" ")')" \
		"AWS_EC2_METADATA_DISABLED PUBLIC_REPO PRACTICE DIGEST JOB_WORKFLOW_REF"
	expect_eq "$(yq_step $job "$check" '.env.AWS_EC2_METADATA_DISABLED | tag + " " + .')" '!!str true'
	expect_eq "$(yq_step $job "$check" '.env.PUBLIC_REPO')" '${{ needs.publish-version-tags.outputs.publicRepo }}'
	expect_eq "$(yq_step $job "$check" '.env.PRACTICE')" '${{ inputs.practice }}'
	expect_eq "$(yq_step $job "$check" '.env.DIGEST')" '${{ needs.build.outputs.digest }}'
	expect_eq "$(yq_step $job "$check" '.env.JOB_WORKFLOW_REF')" '${{ job.workflow_ref }}'
}

@test "release.yml: hands the heartbeat build's finish time and attempt and verify-alias-tags' result" {
	expect_eq "$(yq '.on.workflow_call.outputs | to_entries | map(.key + ": " + .value.value) | join(", ")' "$RELEASE")" \
		'verified: ${{ jobs.verify-alias-tags.outputs.verified }}, builtAt: ${{ jobs.build.outputs.builtAt }}, buildAttempt: ${{ jobs.build.outputs.buildAttempt }}'
	expect_eq "$(yq_job verify-alias-tags '.outputs | to_entries | map(.key + ": " + .value) | join(", ")')" \
		'verified: ${{ steps.verified.outputs.verified }}'
	expect_eq "$(yq_job build '.outputs.builtAt')" '${{ steps.built.outputs.builtAt }}'
	expect_eq "$(yq_job build '.outputs.buildAttempt')" '${{ github.run_attempt }}'
	# Each is the job's last step, with no if:, so it is written only once every step before it passed.
	expect_eq "$(yq_job verify-alias-tags '.steps[-1] | .id + " " + .run + " " + (has("if") | tostring)')" \
		'verified echo "verified=true" >>"$GITHUB_OUTPUT" false'
	expect_eq "$(yq_job build '.steps[-1] | .id + " " + .run + " " + (has("if") | tostring)')" \
		'built echo "builtAt=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$GITHUB_OUTPUT" false'
}

# --- bump-manifest-pr ------------------------------------------------------------------------------------------------

@test "bump-manifest-pr: real runs only, no environment, and only the write permissions a pull request needs" {
	local job=bump-manifest-pr
	expect_eq "$(yq_job $job '.needs | join(" ")')" "build publish-version-tags verify-alias-tags"
	# yq drops comments, so the guard comment is matched in the job's text.
	expect_eq "$(count_matching "$(job_block "$RELEASE" $job)" "^    # Keep this guard in any future \`if:\`\\.$")" 1
	expect_eq "$(yq_job $job '.if')" "github.repository == 'aws/secrets-store-csi-driver-provider-aws' && !inputs.practice"
	expect_eq "$(yq_job $job 'has("environment")')" false
	expect_eq "$(yq_job $job '.permissions | to_entries | map(.key + ": " + .value) | join(", ")')" \
		"contents: write, pull-requests: write"
	expect_eq "$(yq_job $job '.["runs-on"]')" ubuntu-24.04
	expect_eq "$(yq_job $job '.["timeout-minutes"]')" 10
}

@test "bump-manifest-pr: checks out main with full history, and only the open-pr step gets the token" {
	local job=bump-manifest-pr edit="Point the install manifest at the new version" open="Open the pull request" step
	expect_eq "$(yq_job $job '[.steps[].name] | join(", ")')" "Harden Runner, Checkout, $edit, $open"
	expect_eq "$(yq_step $job Checkout '.with | to_entries | map(.key + ": " + (.value | tostring)) | join(", ")')" \
		"ref: main, persist-credentials: false, fetch-depth: 0"
	expect_eq "$(yq_step $job "$edit" '.run')" "bash .github/scripts/bump-manifest.sh edit"
	expect_eq "$(yq_step $job "$edit" '.env | keys | join(" ")')" "PUBLIC_REPO PRACTICE VERSION DIGEST"
	expect_eq "$(yq_step $job "$edit" '.env.DIGEST')" '${{ needs.build.outputs.digest }}'
	expect_eq "$(yq_step $job "$open" '.if')" "steps.edit.outputs.changed == 'true'"
	expect_eq "$(yq_step $job "$open" '.run')" "bash .github/scripts/bump-manifest.sh open-pr"
	expect_eq "$(yq_step $job "$open" '.env | keys | join(" ")')" "GH_TOKEN PUBLIC_REPO PRACTICE VERSION"
	expect_eq "$(yq_step $job "$open" '.env.GH_TOKEN')" '${{ github.token }}'
	# No other key or value in the job names a token or a secret.
	expect_eq "$(yq_job $job '[.. | select(tag == "!!map") | keys | .[] | select(test("GH_TOKEN|GITHUB_TOKEN"))] | length')" 1
	expect_eq "$(yq_job $job '[.. | select(tag == "!!str") | select(test("github\\.token|GITHUB_TOKEN|secrets\\."))] | length')" 1
	# Both steps read the repo publish-version-tags wrote to, and the practice flag check_target needs.
	for step in "$edit" "$open"; do
		expect_eq "$(yq_step $job "$step" '.env.PUBLIC_REPO')" '${{ needs.publish-version-tags.outputs.publicRepo }}'
		expect_eq "$(yq_step $job "$step" '.env.PRACTICE')" '${{ inputs.practice }}'
	done
}

@test "nothing in the release workflow or its scripts merges a pull request" {
	local file hits
	for file in "$RELEASE" "$SCRIPTS_DIR"/*.sh; do
		hits=$(grep -v '^ *#' "$file" | grep -niE 'gh +pr +merge|gh +api .*merge|--auto|--admin|auto-?merge|merge_method|/merges|mergePullRequest' || true)
		if [[ -n "$hits" ]]; then
			printf '%s:\n%s\n' "$file" "$hits"
			return 1
		fi
	done
}

# --- release-chart.yml: check-image-public ---------------------------------------------------------------------------

# yq_chart_job <job id> <yq expression> : yq_job for release-chart.yml.
yq_chart_job() { JOB=$1 yq "explode(.) | .jobs[strenv(JOB)] | $2" "$CHART_RELEASE"; }

# yq_chart_step <job id> <step name> <yq expression> : the expression's result for the one step of that job with
# that name (prints nothing if the name is not there exactly once).
yq_chart_step() {
	JOB=$1 STEP=$2 yq "explode(.) | [.jobs[strenv(JOB)].steps[] | select(.name == strenv(STEP))] |
		select(length == 1) | .[0] | $3" "$CHART_RELEASE"
}

@test "check-image-public: reads only, hardens the runner first, and checks extract-image-info's repo and tag" {
	local job=check-image-public check="Check the image is public"
	expect_eq "$(yq_chart_job $job '.needs | join(" ")')" "extract-image-info"
	expect_eq "$(yq_chart_job $job '.permissions | to_entries | map(.key + ": " + .value) | join(", ")')" "contents: read"
	expect_eq "$(yq_chart_job $job '.["runs-on"]')" ubuntu-24.04
	expect_eq "$(yq_chart_job $job '[.steps[].name] | join(", ")')" "Harden Runner, Checkout, Install crane, $check"
	expect_eq "$(yq_chart_step $job Checkout '.with["persist-credentials"]')" false
	expect_eq "$(yq_chart_step $job "Install crane" '.run')" "bash .github/scripts/install-crane.sh"
	expect_eq "$(yq_chart_step $job "$check" '.run')" "bash .github/scripts/chart-image-public.sh"
	expect_eq "$(yq_chart_step $job "$check" '.env | keys | join(" ")')" "IMAGE_REPO IMAGE_TAG"
	expect_eq "$(yq_chart_step $job "$check" '.env.IMAGE_REPO')" '${{ needs.extract-image-info.outputs.imageRepo }}'
	expect_eq "$(yq_chart_step $job "$check" '.env.IMAGE_TAG')" '${{ needs.extract-image-info.outputs.imageTag }}'
	run check_no_credential_path "$CHART_RELEASE" $job
	expect_status 0
	expect_eq "$output" ""
}

@test "check-image-public: the integration tests and the chart release both wait for it" {
	expect_eq "$(yq_chart_job release '.needs | join(" ")')" "unit-test integration-tests check-image-public"
	expect_eq "$(yq_chart_job integration-tests '.needs | join(" ")')" "extract-image-info check-image-public"
}

@test "release-scripts.yml runs these tests when a workflow or file they read changes" {
	local patterns file pattern found
	patterns=$(awk '/paths: &paths$/ { inside = 1; next } inside && !/^      - / { exit }
		inside { sub(/^      - /, ""); gsub(/'\''/, ""); print }' "$REAL_REPO/.github/workflows/release-scripts.yml")
	for file in .github/workflows/release.yml .github/workflows/heartbeat.yml .github/workflows/release-chart.yml \
		.github/workflows/integ.yml \
		.github/scripts/chart-image-public.sh deployment/aws-provider-installer.yaml "$CHART_DIR/values.yaml"; do
		found=0
		while IFS= read -r pattern; do
			# shellcheck disable=SC2053 # the pattern is a glob on purpose
			if [[ "$file" == $pattern ]]; then
				found=1
			fi
		done <<<"$patterns"
		if ((found == 0)); then
			echo "release-scripts.yml's paths miss $file"
			return 1
		fi
	done
}
