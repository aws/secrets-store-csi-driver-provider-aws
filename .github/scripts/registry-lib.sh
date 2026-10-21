# shellcheck shell=bash
#
# The two checks every public-registry release step shares. This file is sourced, never run. It only defines
# functions and REGISTRY_* names: it sets no shell options and no traps, and loading it runs nothing.
#
#   check_target      PUBLIC_REPO is a public.ecr.aws repo and the right one for PRACTICE (no network)
#   check_platforms   an image index lists exactly linux/amd64 and linux/arm64
#
# The caller provides ok and fail, which print a ✔ or ✘ line. Both checks call them and return 1 after a fail, so a
# fail that exits and a fail that only counts a problem both work.
#
# Bash 3.2 compatible. Bash turns off `set -e` inside functions called from `if`, `||` or `&&`, so every command's
# exit status is tested by hand.

# The production public repo. A literal here, not only in GitHub settings, so a wrong variable can't point a
# practice run at it (or a real run away from it).
REGISTRY_PRODUCTION_REPO="public.ecr.aws/aws-secrets-manager/secrets-store-csi-driver-provider-aws"
# A path part, by Docker's rule (the same as resolve-integ-image.sh): lowercase letters and digits, joined by ".",
# "_", "__" or one or more "-".
REGISTRY_PART='[a-z0-9]+((\.|_|__|-+)[a-z0-9]+)*'
REGISTRY_MAX_REPO_LENGTH=255

# The target repo is public.ecr.aws/<namespace>/<name>, and the production repo exactly when PRACTICE is false.
# Reads only PUBLIC_REPO and PRACTICE: no network, no credentials.
check_target() {
	local repo_re="^public\\.ecr\\.aws/$REGISTRY_PART/$REGISTRY_PART\$"
	if [[ "${PRACTICE:-}" != true && "${PRACTICE:-}" != false ]]; then
		fail "PRACTICE must be true or false, not $(printf '%q' "${PRACTICE:-}")"
		return 1
	fi
	if [[ -z "${PUBLIC_REPO:-}" ]]; then
		fail "PUBLIC_REPO is not set"
		return 1
	fi
	if ((${#PUBLIC_REPO} > REGISTRY_MAX_REPO_LENGTH)) || [[ ! "$PUBLIC_REPO" =~ $repo_re ]]; then
		fail "PUBLIC_REPO $(printf '%q' "$PUBLIC_REPO") is not public.ecr.aws/<namespace>/<name>"
		return 1
	fi
	if [[ "$PRACTICE" == true && "$PUBLIC_REPO" == "$REGISTRY_PRODUCTION_REPO" ]]; then
		fail "a practice run must not publish to the production repo $REGISTRY_PRODUCTION_REPO"
		return 1
	fi
	if [[ "$PRACTICE" == false && "$PUBLIC_REPO" != "$REGISTRY_PRODUCTION_REPO" ]]; then
		fail "a real run must publish to $REGISTRY_PRODUCTION_REPO, not $PUBLIC_REPO"
		return 1
	fi
	if [[ "$PRACTICE" == true ]]; then
		ok "target $PUBLIC_REPO (practice run, not the production repo)"
	else
		ok "target $PUBLIC_REPO (real run, the production repo)"
	fi
}

# check_platforms <index file> <name for messages> : the index lists exactly linux/amd64 and linux/arm64 (arm64
# may carry variant v8). Provenance and the SBOM add one attestation entry per platform (unknown/unknown), which
# is skipped. An entry marked as an attestation with any other platform is listed as attestation:<platform>, so it
# fails the check and can't stand in for an image.
check_platforms() {
	local file=$1 what=$2 entries
	# A missing manifests list or platform is an error, as is a platform that isn't an object or a variant that
	# isn't text. A non-string os or architecture prints as JSON. The names are joined with spaces below, so a name
	# with whitespace in it is an error too: it could pass for two platforms.
	if ! entries=$(jq -r '
		.manifests // error("no manifests")
		| map(
			(.platform // error("no platform")
				| if type != "object" then error("platform is not an object") else . end
				| if .variant and (.variant | type) != "string" then error("variant is not text") else . end
				| "\(.os)/\(.architecture)\(if .variant then "/" + .variant else "" end)")
				as $platform
			| if ($platform | test("\\s")) then error("whitespace in a platform name") else . end
			| if .annotations."vnd.docker.reference.type" != "attestation-manifest" then $platform
			elif $platform == "unknown/unknown" then empty
			else "attestation:\($platform)" end)
		| sort | join(" ")
	' "$file" 2>/dev/null); then
		fail "could not read the platforms of $what"
		return 1
	fi
	case "$entries" in
	"linux/amd64 linux/arm64" | "linux/amd64 linux/arm64/v8") ok "platforms: $entries" ;;
	*)
		fail "expected exactly linux/amd64 and linux/arm64, found: ${entries:-nothing}"
		return 1
		;;
	esac
}
