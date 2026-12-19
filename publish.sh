#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# NeoSymbian/publish-action (docs apps/store-ci-publishing.md, ST18): pack + stamp + sign each package with the CI key,
# then POST it to NeoStore's /v1/ci/releases with the job's OIDC token (or an API token). Inputs come from action.yml's
# env. Secrets never go to argv or disk: the seed reaches npk-pack on a pipe, the bearer reaches curl on --config -.
set -euo pipefail

die() { echo "::error::publish-action: $*" >&2; exit 1; }

store=${STORE_URL%/}
tmp=${RUNNER_TEMP:-$(mktemp -d)}/neostore
rm -rf "$tmp" && mkdir -p "$tmp/out"
CI_KEY=$(printf '%s' "$CI_KEY" | tr -d '[:space:]')
[ -z "$CI_KEY" ] || echo "::add-mask::$CI_KEY"
[ -z "$TOKEN" ] || echo "::add-mask::$TOKEN"

# --- channel (decision 2) ---
ref=${GITHUB_REF:-}
case "$CHANNEL" in
	dev | stable) channel=$CHANNEL ;;
	"") case "$ref" in
		refs/heads/*) channel=dev ;;
		refs/tags/v*) channel=stable ;;
		*) die "no channel for ref '$ref': set the channel input" ;;
		esac ;;
	*) die "channel must be dev or stable, not '$CHANNEL'" ;;
esac

# --- what to publish ---
args_files=() npks=()
if [ -d "$PACKAGE" ]; then
	for f in "$PACKAGE"/*.args; do [ -f "$f" ] && args_files+=("$f"); done
	[ ${#args_files[@]} -gt 0 ] || die "$PACKAGE: no <key>.args files (npk-pack arguments, as the build writes out/npk)"
elif [ -f "$PACKAGE" ]; then
	case "$PACKAGE" in
		*.args) args_files=("$PACKAGE") ;;
		*.npk) npks=("$PACKAGE") ;;
		*) die "$PACKAGE: want a folder, a .args or a .npk" ;;
	esac
else
	die "package '$PACKAGE' not found"
fi

# --- pack: version and code (decision 7), signed with the CI key ---
if [ ${#args_files[@]} -gt 0 ]; then
	[[ $CI_KEY =~ ^[0-9a-fA-F]{64}$ ]] || die "ci-key must be the CI key's 32-byte seed as 64 hex digits"

	npk_pack=$NPK_PACK
	if [ -z "$npk_pack" ]; then
		[ "$(uname -s)" = Linux ] || die "the pinned npk-pack is Linux only; give npk-pack: <path>"
		case "$(uname -m)" in
			x86_64) target=x86_64-unknown-linux-musl ;;
			aarch64 | arm64) target=aarch64-unknown-linux-musl ;;
			*) die "no npk-pack for $(uname -m)" ;;
		esac
		pin=$(awk -v v="$NPK_PACK_VERSION" -v t="$target" '$1 == v && $2 == t { print $3 }' "$GITHUB_ACTION_PATH/npk-pack.pins")
		# fail closed: no download runs without a real pin
		[[ $pin =~ ^[0-9a-f]{64}$ ]] || die "npk-pack $NPK_PACK_VERSION isn't pinned for $target (tools/pin.sh)"
		npk_pack=$tmp/npk-pack
		curl -fsSL --retry 3 -o "$npk_pack" \
			"https://github.com/NeoSymbian/store/releases/download/npk-pack-$NPK_PACK_VERSION/npk-pack-$target"
		echo "$pin  $npk_pack" | sha256sum -c --quiet - || die "npk-pack $NPK_PACK_VERSION ($target): sha256 mismatch"
		chmod +x "$npk_pack"
	fi
	npk_pack=$(cd "$(dirname "$npk_pack")" && pwd)/$(basename "$npk_pack")

	[ "$(git rev-parse --is-shallow-repository)" = false ] ||
		die "a shallow checkout: use actions/checkout with fetch-depth: 0 (the version counts commits)"
	code=$(date -u -d "@$(git show -s --format=%ct HEAD)" +%y%m%d%H%M)
	tag_version=""
	if [[ $ref =~ ^refs/tags/v([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
		tag_version=${BASH_REMATCH[1]}
	elif [[ $ref == refs/tags/* ]]; then
		die "tag ${ref#refs/tags/} isn't vX.Y.Z"
	fi
	count=$(git rev-list --count HEAD)

	for a in "${args_files[@]}"; do
		args=() base=""
		while IFS= read -r line || [ -n "$line" ]; do args+=("$line"); done <"$a"
		for i in "${!args[@]}"; do [ "${args[i]}" != --version ] || base=${args[i + 1]:-}; done
		if [ -n "$tag_version" ]; then
			version=$tag_version
		else
			# MAJOR.MINOR from the package's own version (npk.toml), the build from the commit count
			[[ $base =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]] || die "$a: --version '$base' isn't MAJOR.MINOR.BUILD"
			version=${BASH_REMATCH[1]}.$count
		fi
		out=$(cd "$(dirname "$a")" && printf '%s' "$CI_KEY" |
			"$npk_pack" "${args[@]}" --version "$version" --code "$code" --seed /dev/stdin --out "$tmp/out") ||
			die "$a: npk-pack failed"
		npks+=("$(head -n1 <<<"$out")")
	done
fi

# --- authorisation (decision 1) ---
if [ -n "$TOKEN" ]; then
	bearer=$TOKEN
else
	[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] ||
		die "no OIDC token: give the job 'permissions: id-token: write', or use the token input"
	aud=$(jq -rn --arg a "$store" '$a | @uri')
	bearer=$(printf 'header = "Authorization: Bearer %s"\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" |
		curl -fsS --retry 3 --config - "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$aud" | jq -r '.value // empty')
	[ -n "$bearer" ] || die "GitHub gave no OIDC token"
	echo "::add-mask::$bearer"
fi

# --- release notes (decision 9) ---
notes=$NOTES
if [ -z "$notes" ]; then
	if [ "${GITHUB_EVENT_NAME:-}" = release ] && [ -f "${GITHUB_EVENT_PATH:-}" ]; then
		notes=$(jq -r '.release.body // ""' "$GITHUB_EVENT_PATH")
	elif [[ $ref == refs/tags/* ]]; then
		t=${ref#refs/tags/}
		# actions/checkout may leave the tag lightweight; fetch the annotated object
		git fetch -q --force origin "refs/tags/$t:refs/tags/$t" 2>/dev/null || true
		if [ "$(git cat-file -t "refs/tags/$t" 2>/dev/null)" = tag ]; then
			notes=$(git for-each-ref --format='%(contents:subject)%0a%0a%(contents:body)' "refs/tags/$t")
		fi
	fi
fi
if [ "$(printf '%s' "$notes" | wc -c)" -gt 4096 ]; then
	echo "::warning::publish-action: release notes cut to 4 KB"
	notes=$(printf '%s' "$notes" | head -c 4096 | iconv -c -f UTF-8 -t UTF-8)
fi
notes_b64=$(printf '%s' "$notes" | base64 -w0)

# --- upload ---
source_hdr=()
# only an API token upload may name its source; with OIDC the server takes it from the claims
[ -z "$TOKEN" ] || source_hdr=(-H "X-Neo-Source: ${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-}/tree/${GITHUB_SHA:-}")
summary=${GITHUB_STEP_SUMMARY:-/dev/null}
printf '### NeoStore\n\n| App | Version | Code | Channel | State | Release |\n|---|---|---|---|---|---|\n' >>"$summary"
failed=0
for npk in "${npks[@]}"; do
	reply=$tmp/reply.json
	rm -f "$reply"
	if printf 'header = "Authorization: Bearer %s"\n' "$bearer" |
		curl -sS --fail-with-body --config - -o "$reply" --data-binary @"$npk" \
			-H "Content-Type: application/octet-stream" ${notes_b64:+-H "X-Neo-Notes: $notes_b64"} "${source_hdr[@]}" \
			"$store/v1/ci/releases?channel=$channel"; then
		jq -r '"\(.app) \(.version) code \(.code) \(.channel): \(.state) \(.url)"' "$reply" ||
			die "$npk: the store's reply isn't JSON: $(cat "$reply")"
		jq -r '"| \(.app) | \(.version) | \(.code) | \(.channel) | \(.state) | \(.url) |"' "$reply" >>"$summary"
	else
		echo "::error::publish-action: $(basename "$npk") refused:"
		cat "$reply" 2>/dev/null || true
		echo
		echo "| $(basename "$npk") | | | $channel | **refused** | |" >>"$summary"
		failed=1
	fi
done
exit $failed
