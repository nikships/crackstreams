#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -gt 1 ]]; then
    echo "Usage: $0 [Samsung signing profile]" >&2
    exit 2
fi

repo="$(cd "$(dirname "$0")/.." && pwd)"
out="$repo/dist/tv"
mkdir -p "$out"
stage="$(mktemp -d "$out/package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
token="$(openssl rand -hex 32)"
# Tizen can keep the previous relay listening after an update, with its old token.
port=$((49152 + RANDOM % 16384))
service="CrackTV001.Media$port"
origin="http://127.0.0.1:$port"
mkdir -p "$stage/widget/service"
sed "s|__RELAY_ORIGIN__|$origin|g" "$repo/tv/app/index.html" > "$stage/widget/index.html"
sed -e "s|__TV_TOKEN__|$token|g" -e "s|__TV_PORT__|$port|g" "$repo/tv/app/service.js" > "$stage/widget/service/index.js"
config=( -e "s|__RELAY_ORIGIN__|$origin|g" -e "s|__SERVICE_ID__|$service|g" )
if [[ -n "${VERSION:-}" ]]; then
    config+=( -e "s|version=\"[^\"]*\" viewmodes=|version=\"$VERSION\" viewmodes=|" )
fi
sed "${config[@]}" "$repo/tv/app/config.xml" > "$stage/widget/config.xml"
cp "$repo/tv/app/"{app.js,styles.css} "$stage/widget/"
sips -Z 128 "$repo/Assets/AppIcon.png" --out "$stage/widget/icon.png" >/dev/null
printf 'window.crackstreamsTV = {origin:"%s",token:"%s",service:"%s"};\n' "$origin" "$token" "$service" > "$stage/widget/settings.js"

if [[ $# -eq 1 ]]; then
    tizen="${TIZEN_SDK:-$HOME/tizen-studio}/tools/ide/bin/tizen"
    "$tizen" package -t wgt -s "$1" -o "$stage" -- "$stage/widget"
else
    (cd "$stage/widget" && zip -q -X -r "$stage/Crackstreams.wgt" ./*)
fi
mv "$stage"/Crackstreams.wgt "$out/Crackstreams.wgt"
printf '\nTV package: %s\n' "$out/Crackstreams.wgt"
