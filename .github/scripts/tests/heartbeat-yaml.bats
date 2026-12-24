#!/usr/bin/env bats
#
# Structure tests for the release heartbeat workflow (heartbeat.yml), read with yq, and its two inline checks (the
# role ARN and the metric's timestamp) run with bash against tables of values.

load test_helper

HEARTBEAT="$REAL_REPO/.github/workflows/heartbeat.yml"
RELEASE="$REAL_REPO/.github/workflows/release.yml"
ROLE_ARN=arn:aws:iam::111122223333:role/ASCPHeartbeatRole

setup() {
	common_setup
}

teardown() {
	common_teardown
}

# hb_job <job id> <yq expression> : the expression's result for that job of heartbeat.yml.
hb_job() { JOB=$1 yq "explode(.) | .jobs[strenv(JOB)] | $2" "$HEARTBEAT"; }

# hb_step <job id> <step name> <yq expression> : the same for the one step of that job with that name (prints nothing
# if the name is not there exactly once).
hb_step() {
	JOB=$1 STEP=$2 yq "explode(.) | [.jobs[strenv(JOB)].steps[] | select(.name == strenv(STEP))] |
		select(length == 1) | .[0] | $3" "$HEARTBEAT"
}

@test "heartbeat.yml: runs at 10:17 UTC every Monday or by hand with no inputs, with no default permissions" {
	expect_eq "$(yq '.on | keys | join(" ")' "$HEARTBEAT")" "schedule workflow_dispatch"
	expect_eq "$(yq '.on.schedule | map(.cron) | join(" | ")' "$HEARTBEAT")" "17 10 * * 1"
	expect_eq "$(yq '.on.workflow_dispatch | length' "$HEARTBEAT")" 0
	expect_eq "$(yq '.permissions | tag + " " + (length | tostring)' "$HEARTBEAT")" "!!map 0"
	expect_eq "$(yq '.jobs | keys | join(" ")' "$HEARTBEAT")" "version release heartbeat"
	# Its own lock could make the run wait on itself; release.yml's lock applies.
	expect_eq "$(yq '[.. | select(tag == "!!map") | select(has("concurrency"))] | length' "$HEARTBEAT")" 0
}

@test "version: reads the chart version on the real repo only, with read-only rights" {
	local job=version
	expect_eq "$(hb_job $job '.if')" "github.repository == 'aws/secrets-store-csi-driver-provider-aws'"
	expect_eq "$(hb_job $job '.["runs-on"]')" ubuntu-24.04
	expect_eq "$(hb_job $job '.["timeout-minutes"]')" 5
	expect_eq "$(hb_job $job '.permissions | to_entries | map(.key + ": " + .value) | join(", ")')" "contents: read"
	expect_eq "$(hb_job $job '[.steps[].name] | join(", ")')" "Harden Runner, Checkout, Read the chart version"
	expect_eq "$(hb_step $job "Harden Runner" '.with["egress-policy"]')" audit
	expect_eq "$(hb_step $job Checkout '.with["persist-credentials"]')" false
	expect_eq "$(hb_job $job '.outputs.version')" '${{ steps.read.outputs.version }}'
	expect_eq "$(hb_step $job "Read the chart version" '.id')" read
	expect_eq "$(hb_step $job "Read the chart version" '.run')" \
		'version=$(yq '"'"'.version'"'"' charts/secrets-store-csi-driver-provider-aws/Chart.yaml)
echo "version=$version" >>"$GITHUB_OUTPUT"'
}

@test "release: calls release.yml for a practice run, with the secrets by name and only the rights it needs" {
	local job=release
	expect_eq "$(hb_job $job '.needs')" version
	expect_eq "$(hb_job $job '.uses')" '$/.github/workflows/release.yml'
	expect_eq "$(hb_job $job '.with | to_entries | map(.key + "=" + (.value | tostring)) | join(" ")')" \
		'version=${{ needs.version.outputs.version }} practice=true'
	expect_eq "$(hb_job $job '.with.practice | tag')" '!!bool'
	# Exactly these 2 secrets, by name (`secrets: inherit` is a string, so yq fails and the check does too).
	expect_eq "$(hb_job $job '.secrets | to_entries | map(.key + "=" + .value) | join(" ")')" \
		'ROLE_ARN=${{ secrets.ROLE_ARN }} POD_IDENTITY_ROLE_ARN=${{ secrets.POD_IDENTITY_ROLE_ARN }}'
	# release.yml's jobs' rights, bump-manifest-pr's writes included (that job runs in real runs only).
	expect_eq "$(hb_job $job '.permissions | to_entries | map(.key + ": " + .value) | join(", ")')" \
		"contents: write, id-token: write, packages: read, pull-requests: write"
	# The secrets release.yml takes from a caller are the ones passed here.
	expect_eq "$(yq '.on.workflow_call.secrets | keys | join(" ")' "$RELEASE")" "ROLE_ARN POD_IDENTITY_ROLE_ARN"
}

@test "heartbeat: runs in the practice environment only after a verified release, with block egress" {
	local job=heartbeat endpoints
	expect_eq "$(hb_job $job '[.needs] | flatten | join(" ")')" release
	expect_eq "$(hb_job $job '.if')" "needs.release.outputs.verified == 'true'"
	expect_eq "$(hb_job $job '.environment')" practice
	expect_eq "$(hb_job $job '.["runs-on"]')" ubuntu-24.04
	expect_eq "$(hb_job $job '.["timeout-minutes"]')" 10
	expect_eq "$(hb_job $job '.permissions | to_entries | map(.key + ": " + .value) | join(", ")')" "id-token: write"
	expect_eq "$(hb_job $job '.env | to_entries | map(.key + "=" + .value) | join(" ")')" \
		"AWS_RETRY_MODE=standard AWS_MAX_ATTEMPTS=5"
	expect_eq "$(hb_job $job '[.steps[].name] | join(", ")')" \
		"Harden Runner, Check the role ARN, Get AWS credentials, Send the metric"
	expect_eq "$(hb_job $job '.steps[0].with["egress-policy"]')" block
	endpoints=$(hb_job $job '.steps[0].with["allowed-endpoints"]' | tr -s ' \n' '\n' | grep -v '^$' | sort | tr '\n' ' ')
	expect_eq "$endpoints" "*.actions.githubusercontent.com:443 monitoring.us-west-2.amazonaws.com:443 sts.us-west-2.amazonaws.com:443 "
	# Only the metric step gets the keys.
	expect_eq "$(hb_job $job '[.. | select(tag == "!!str") | select(test("steps[.]aws[.]outputs"))] | length')" 3
}

@test "heartbeat: logs in to the checked role with keys kept out of the job environment" {
	local job=heartbeat creds="Get AWS credentials"
	expect_eq "$(hb_step $job "Check the role ARN" '.id')" role
	expect_eq "$(hb_step $job "Check the role ARN" '.env | to_entries | map(.key + "=" + .value) | join(" ")')" \
		'HEARTBEAT_ROLE_ARN=${{ vars.HEARTBEAT_ROLE_ARN }} STAGING_REGISTRY=${{ vars.STAGING_REGISTRY }}'
	expect_eq "$(hb_step $job "$creds" '.with | to_entries | map(.key + ": " + (.value | tostring)) | join(", ")')" \
		'role-to-assume: ${{ vars.HEARTBEAT_ROLE_ARN }}, role-session-name: ascp-heartbeat-${{ github.run_id }}-${{ github.run_attempt }}, aws-region: us-west-2, allowed-account-ids: ${{ steps.role.outputs.accountId }}, mask-aws-account-id: false, output-credentials: true, output-env-credentials: false'
}

# GNU date (gdate on macOS), as on the runner. type -P finds only programs, never the fake date function below.
GNU_DATE=$(type -P gdate || type -P date)
export GNU_DATE

# fake_now <YYYY-MM-DDTHH:MM:SSZ> : makes the metric step's date -u +%Y-%m-%dT%H:%M:%SZ (the current time) print
# this; any other date call runs GNU date.
fake_now() {
	FAKE_NOW=$1
	export FAKE_NOW
	date() { if [[ "$*" == "-u +%Y-%m-%dT%H:%M:%SZ" ]]; then echo "$FAKE_NOW"; else "$GNU_DATE" "$@"; fi; }
	export -f date
}

@test "heartbeat: sends one GoodRun Count, stamped with the time of the week check, for a build from this week" {
	local job=heartbeat send="Send the metric"
	expect_eq "$(hb_step $job "$send" '.env | to_entries | map(.key + "=" + .value) | join(" ")')" \
		'AWS_ACCESS_KEY_ID=${{ steps.aws.outputs.aws-access-key-id }} AWS_SECRET_ACCESS_KEY=${{ steps.aws.outputs.aws-secret-access-key }} AWS_SESSION_TOKEN=${{ steps.aws.outputs.aws-session-token }} BUILT_AT=${{ needs.release.outputs.builtAt }} BUILD_ATTEMPT=${{ needs.release.outputs.buildAttempt }}'
	expect_eq "$(hb_step $job "$send" '.run | test("[$][{][{]")')" false
	# The call, run with a fake aws that prints its arguments, on a Thursday for a build at the start of its Monday.
	aws() { echo "aws $*"; }
	export -f aws
	fake_now 2026-12-17T08:30:00Z
	BUILD_ATTEMPT=1 BUILT_AT=2026-12-14T00:00:00Z run bash -eo pipefail -c "$(hb_step $job "$send" '.run')"
	expect_status 0
	expect_eq "$output" "aws cloudwatch put-metric-data --region us-west-2 --namespace ASCP/ReleaseHeartbeat --metric-name GoodRun --value 1 --unit Count --timestamp 2026-12-17T08:30:00Z
sent GoodRun 1 at 2026-12-17T08:30:00Z for the build that finished at 2026-12-14T00:00:00Z"
}

@test "heartbeat: a build from before this week (from Monday 00:00 UTC) fails before sending" {
	local script
	script=$(hb_step heartbeat "Send the metric" '.run')
	aws() { echo "aws called"; }
	export -f aws
	# week_case <now> <builtAt> [<week start>] : given a week start, the build is before it and must be refused;
	# otherwise it must be sent.
	week_case() {
		fake_now "$1"
		BUILD_ATTEMPT=1 BUILT_AT=$2 run bash -eo pipefail -c "$script"
		if [[ -n "${3:-}" ]]; then
			expect_status 1
			expect_eq "$output" "::error::build finished at $2, before this week (from $3): start a new run instead"
		else
			expect_status 0
			expect_eq "${lines[0]}" "aws called"
		fi
	}
	# A Thursday, a Monday (the scheduled run's day), the last second of a Sunday, the first second of the Monday
	# after it, and a Friday whose week began in the year before.
	week_case 2026-12-17T08:30:00Z 2026-12-13T23:59:59Z 2026-12-14T00:00:00Z
	week_case 2026-12-17T08:30:00Z 2026-12-08T11:42:07Z 2026-12-14T00:00:00Z
	week_case 2026-12-14T10:17:05Z 2026-12-13T23:59:59Z 2026-12-14T00:00:00Z
	week_case 2026-12-14T10:17:05Z 2026-12-14T10:17:00Z
	week_case 2026-12-20T23:59:59Z 2026-12-14T00:00:00Z
	week_case 2026-12-21T00:00:00Z 2026-12-14T00:00:00Z 2026-12-21T00:00:00Z
	week_case 2027-01-01T08:30:00Z 2026-12-27T23:59:59Z 2026-12-28T00:00:00Z
	week_case 2027-01-01T08:30:00Z 2026-12-28T00:00:00Z
}

@test "heartbeat: a missing or badly formed builtAt fails before sending" {
	local value script
	script=$(hb_step heartbeat "Send the metric" '.run')
	aws() { echo "aws called"; }
	export -f aws
	for value in "" 2026-12-11 "2026-12-11 11:42:07Z" 2026-12-11T11:42:07 2026-12-11T11:42:07+00:00 \
		2026-12-11T11:42:07.5Z x2026-12-11T11:42:07Z; do
		BUILD_ATTEMPT=1 BUILT_AT=$value run bash -eo pipefail -c "$script"
		expect_status 1
		expect_eq "$output" "::error::builtAt from release.yml is $(printf '%q' "$value"), not YYYY-MM-DDTHH:MM:SSZ"
	done
}

@test "heartbeat: a build from a later attempt of the run fails before sending" {
	local value script
	script=$(hb_step heartbeat "Send the metric" '.run')
	aws() { echo "aws called"; }
	export -f aws
	# A re-run that built again, then a missing, padded or odd value.
	for value in 2 3 "" 01 " 1" "1 " x; do
		BUILD_ATTEMPT=$value BUILT_AT=2026-12-11T11:42:07Z run bash -eo pipefail -c "$script"
		expect_status 1
		expect_eq "$output" "::error::build ran in attempt $(printf '%q' "$value") of this run, not 1: start a new run instead"
	done
}

# role_case <ARN> [<account>] : runs the role ARN check's run: text, with STAGING_REGISTRY in $REGISTRY's account
# (default 111122223333); given an account it must pass and write that account ID, otherwise fail with the refusal
# line and write nothing.
role_case() {
	local out="$BATS_TEST_TMPDIR/github_output"
	: >"$out"
	HEARTBEAT_ROLE_ARN=$1 STAGING_REGISTRY=${REGISTRY:-111122223333}.dkr.ecr.us-west-2.amazonaws.com GITHUB_OUTPUT=$out \
		run bash -eo pipefail -c "$(hb_step heartbeat "Check the role ARN" '.run')"
	if [[ -n "${2:-}" ]]; then
		expect_status 0
		expect_eq "$output" ""
		expect_eq "$(cat "$out")" "accountId=$2"
	else
		expect_status 1
		expect_eq "$output" \
			"::error::HEARTBEAT_ROLE_ARN is $(printf '%q' "$1"), not arn:aws:iam::<account>:role/ASCPHeartbeatRole"
		expect_eq "$(cat "$out")" ""
	fi
}

@test "heartbeat: the role ARN check accepts only an ARN naming the heartbeat role" {
	local arn
	role_case "$ROLE_ARN" 111122223333
	REGISTRY=444455556666 role_case arn:aws:iam::444455556666:role/ASCPHeartbeatRole 444455556666
	# Another role (the integration test account's), a wrong partition, a role path, a longer name, the name in lower
	# case, 11 and 13 digits, letters in the account, a leading or trailing space, a newline after it, and empty.
	for arn in arn:aws:iam::444455556666:role/GithubActionsRole arn:aws-cn:iam::111122223333:role/ASCPHeartbeatRole \
		arn:aws:iam::111122223333:role/ci/ASCPHeartbeatRole arn:aws:iam::111122223333:role/ASCPHeartbeatRoleX \
		arn:aws:iam::111122223333:role/ascpheartbeatrole arn:aws:iam::11112222333:role/ASCPHeartbeatRole \
		arn:aws:iam::1111222233334:role/ASCPHeartbeatRole arn:aws:iam::11112222333a:role/ASCPHeartbeatRole \
		" $ROLE_ARN" "$ROLE_ARN " "$ROLE_ARN"$'\n' ""; do
		role_case "$arn"
	done
}

@test "heartbeat: the role ARN check refuses a heartbeat role outside the STAGING_REGISTRY account" {
	local registry out="$BATS_TEST_TMPDIR/github_output"
	# Another account, and an empty or missing variable.
	for registry in 444455556666.dkr.ecr.us-west-2.amazonaws.com ""; do
		: >"$out"
		HEARTBEAT_ROLE_ARN=$ROLE_ARN STAGING_REGISTRY=$registry GITHUB_OUTPUT=$out \
			run bash -eo pipefail -c "$(hb_step heartbeat "Check the role ARN" '.run')"
		expect_status 1
		expect_eq "$output" \
			"::error::HEARTBEAT_ROLE_ARN is in account 111122223333, not the account of STAGING_REGISTRY ($(printf '%q' "$registry"))"
		expect_eq "$(cat "$out")" ""
	done
}

@test "heartbeat.yml: uses the same pinned action commits as release.yml" {
	local uses all='[.. | select(tag == "!!map") | select(has("uses")) | .uses]'
	# Every uses: in the file, in order: harden-runner, checkout, the call, harden-runner, the login action.
	expect_eq "$(yq "$all | map(sub(\"@.*\", \"\")) | join(\" \")" "$HEARTBEAT")" \
		'step-security/harden-runner actions/checkout $/.github/workflows/release.yml step-security/harden-runner aws-actions/configure-aws-credentials'
	for uses in $(yq "$all | .[] | select(test(\"^[$]/\") | not)" "$HEARTBEAT"); do
		if [[ ! "$uses" =~ @[0-9a-f]{40}$ ]]; then
			echo "$uses is not pinned to a commit"
			return 1
		fi
		expect_eq "$(USES=$uses yq "$all | any_c(. == strenv(USES))" "$RELEASE")" true
	done
}
