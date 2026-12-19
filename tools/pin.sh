#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# tools/pin.sh v1: pins the npk-pack release npk-pack-v1 of NeoSymbian/store in npk-pack.pins. It downloads each
# binary, hashes it and checks the hash against the release's own .sha256 before writing the pin.
set -euo pipefail
v=${1:?usage: tools/pin.sh <npk-pack version, e.g. v1>}
cd "$(dirname "$0")/.."
url=https://github.com/NeoSymbian/store/releases/download/npk-pack-$v
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for t in x86_64-unknown-linux-musl aarch64-unknown-linux-musl; do
	curl -fsSL -o "$tmp/bin" "$url/npk-pack-$t"
	listed=$(curl -fsSL "$url/npk-pack-$t.sha256" | awk '{ print $1 }')
	got=$(shasum -a 256 "$tmp/bin" | awk '{ print $1 }')
	[[ $got =~ ^[0-9a-f]{64}$ && $got == "$listed" ]] || { echo "pin.sh: $t: sha256 $got, release says $listed" >&2; exit 1; }
	awk -v v="$v" -v t="$t" '!($1 == v && $2 == t)' npk-pack.pins >"$tmp/pins"
	echo "$v $t $got" >>"$tmp/pins"
	cp "$tmp/pins" npk-pack.pins
	echo "$v $t $got"
done
