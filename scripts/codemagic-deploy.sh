#!/usr/bin/env bash
# Codemagic build -> Diawi install link, for the fork (no Mac needed).
#   1. start the Codemagic workflow on a branch (default: current branch)
#   2. wait for it to finish
#   3. download the .ipa artifact
#   4. upload it to Diawi and print the install link and the version the app shows
#
# Tokens: $CODEMAGIC_TOKEN / $DIAWI_TOKEN, or the files
# ~/.config/codemagic.token and ~/.config/diawi.token (never printed).
# Overrides: CODEMAGIC_APP_ID, CODEMAGIC_WORKFLOW, BRANCH, OUT_DIR.
set -euo pipefail

APP_ID="${CODEMAGIC_APP_ID:-6b3180bf859d634be1a06b23}"
WORKFLOW="${CODEMAGIC_WORKFLOW:-herdrm-ios-adhoc}"
BRANCH="${BRANCH:-$(git rev-parse --abbrev-ref HEAD)}"
OUT_DIR="${OUT_DIR:-build-ios}"
API="https://api.codemagic.io"

token() { # token VAR FILE
  local v="${!1:-}"
  if [ -z "$v" ] && [ -r "$2" ]; then v=$(tr -d '[:space:]' < "$2"); fi
  [ -n "$v" ] || { echo "missing $1 (env var or $2)" >&2; exit 1; }
  printf '%s' "$v"
}
CM=$(token CODEMAGIC_TOKEN "$HOME/.config/codemagic.token")
DW=$(token DIAWI_TOKEN "$HOME/.config/diawi.token")

cm() { curl -fsS -H "x-auth-token: $CM" "$@"; }
json() { python3 -c "import sys,json;d=json.load(sys.stdin);$1"; }

# The build runs from the pushed branch, not from the working tree.
if git rev-parse --verify -q "origin/$BRANCH" >/dev/null; then
  [ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$BRANCH")" ] ||
    echo "warning: local $BRANCH differs from origin/$BRANCH; Codemagic builds the pushed one" >&2
fi

echo "==> starting $WORKFLOW on $BRANCH"
BUILD=$(cm -X POST -H 'Content-Type: application/json' \
  -d "{\"appId\":\"$APP_ID\",\"workflowId\":\"$WORKFLOW\",\"branch\":\"$BRANCH\"}" \
  "$API/builds" | json "print(d['buildId'])")
echo "    build $BUILD  https://codemagic.io/app/$APP_ID/build/$BUILD"

echo "==> waiting for the build"
last=""
while :; do
  R=$(cm "$API/builds/$BUILD")
  ST=$(echo "$R" | json "print(d['build']['status'])")
  [ "$ST" = "$last" ] || { echo "    $ST"; last=$ST; }
  case "$ST" in
    finished) break ;;
    failed|canceled|timeout|skipped)
      echo "$R" | json "print(d['build'].get('message') or '')" >&2
      echo "build $ST; see https://codemagic.io/app/$APP_ID/build/$BUILD" >&2
      exit 1 ;;
  esac
  sleep 30
done

URL=$(echo "$R" | json "
a=[x['url'] for x in d['build'].get('artefacts',[]) if x['name'].endswith('.ipa')]
print(a[0] if a else '')")
[ -n "$URL" ] || { echo "build finished but has no .ipa artifact" >&2; exit 1; }

# What the app will show on its main screen, so the build on the phone can be told apart.
INDEX=$(echo "$R" | json "print(d['build'].get('index','?'))")
COMMIT=$(echo "$R" | json "
c=d['build'].get('commit')
print((c.get('hash','') if isinstance(c,dict) else str(c or ''))[:7] or '?')")
VERSION=$(grep -h 'MARKETING_VERSION' project.yml | tail -1 | grep -o '[0-9][0-9.]*' | head -1)
VERSION="${VERSION:-?}"

mkdir -p "$OUT_DIR"
IPA="$OUT_DIR/Herdrm-$BUILD.ipa"
echo "==> downloading $IPA"
cm -L -o "$IPA" "$URL"

# Over-the-air feed: the app on the phone checks latest.json and offers the update.
# Served by `tailscale serve --https=10050` from OTA_DIR (see the herdrm-ota systemd unit).
publish_ota() {
  local dir="${OTA_DIR:-$HOME/herdrm-ota}" port="${OTA_PORT:-10050}" bundle="${OTA_BUNDLE_ID:-com.aura88.herdrm-ios}"
  local host base
  host=$(tailscale status --json | json "print(d['Self']['DNSName'].rstrip('.'))") || return 1
  base="https://$host:$port"
  mkdir -p "$dir"
  cp "$IPA" "$dir/Herdrm-$INDEX.ipa"
  cat > "$dir/manifest.plist.tmp" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>items</key><array><dict>
<key>assets</key><array><dict><key>kind</key><string>software-package</string><key>url</key><string>$base/Herdrm-$INDEX.ipa</string></dict></array>
<key>metadata</key><dict><key>bundle-identifier</key><string>$bundle</string><key>bundle-version</key><string>$VERSION</string><key>kind</key><string>software</string><key>title</key><string>Herdrm</string></dict>
</dict></array></dict></plist>
PLIST
  mv "$dir/manifest.plist.tmp" "$dir/manifest.plist"
  printf '{"build":%s,"version":"%s","commit":"%s","manifest":"%s/manifest.plist"}\n' \
    "$INDEX" "$VERSION" "$COMMIT" "$base" > "$dir/latest.json.tmp"
  mv "$dir/latest.json.tmp" "$dir/latest.json"   # last: the app only sees a complete build
  ls -1t "$dir"/Herdrm-*.ipa | tail -n +4 | xargs -r rm -f
  echo "==> published build $INDEX for the app's update check ($base/latest.json)"
}
publish_ota || echo "warning: could not publish the over-the-air update" >&2

echo "==> uploading to Diawi"
JOB=$(curl -fsS https://upload.diawi.com/ -F "token=$DW" -F "file=@$IPA" \
  -F "find_by_udid=0" -F "wall_of_apps=0" | json "print(d['job'])")
for _ in $(seq 1 60); do
  S=$(curl -fsS "https://upload.diawi.com/status?token=$DW&job=$JOB")
  CODE=$(echo "$S" | json "print(d.get('status'))")
  case "$CODE" in
    2000) LINK=$(echo "$S" | json "print(d['link'])")
          echo; echo "Install (open in Safari on the iPhone): $LINK"
          echo "Shown in the app as: Herdrm $VERSION (build $INDEX), commit $COMMIT"
          exit 0 ;;
    2001) sleep 4 ;;
    *) echo "Diawi error: $S" >&2; exit 1 ;;
  esac
done
echo "Diawi processing timed out" >&2; exit 1
