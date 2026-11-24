#!/usr/bin/env bash
# Upload one build to JavHub's update channel: upload-update.sh <platform> <file>
# (env URL, TOKEN, VERSION, BUILD; the release notes in notes.txt)
#
# JavHub is behind Cloudflare, which stops waiting for an answer after 100 s (524) while JavHub
# goes on receiving the file. So a failed try is not sent again straight away: wait while JavHub
# is still receiving, and send the file again only when it is not there and nothing is coming in.
# (A re-run of the job skips a file the channel already holds.)
set -u
platform=$1 file=$2
sha=$(sha256sum "$file" | cut -d' ' -f1)
PY=${PYTHON:-python3}

# the channel now: yes (holds exactly this file), receiving (an upload is still coming in), or no
state() {
  curl -sS --max-time 60 -H "Authorization: Bearer $TOKEN" "$URL/api/updates/upload" 2>/dev/null |
    "$PY" -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:  # not reachable, or a JavHub without this
    d = None
if not isinstance(d, dict):
    print("no"); sys.exit()
b = (d.get("builds") or {}).get(sys.argv[1]) or {}
if b.get("sha256") == sys.argv[2] and str(b.get("build")) == sys.argv[3]:
    print("yes")
elif any(x.get("idle", 1e9) < 90 for x in d.get("receiving") or []):
    print("receiving")
else:
    print("no")
' "$platform" "$sha" "$BUILD"
}

for try in 1 2 3 4; do
  s=$(state)
  for _ in $(seq 40); do  # up to 20 minutes for what is still coming in
    [ "$s" = receiving ] || break
    echo "$platform: JavHub is still receiving an upload, waiting"
    sleep 30
    s=$(state)
  done
  if [ "$s" = yes ]; then
    echo "$platform: $file ($sha) is on the update channel"
    exit 0
  fi
  [ "$try" = 1 ] || echo "$platform: not on the channel, sending it again (try $try)"
  if curl -sS --fail-with-body --http1.1 --max-time 900 -H "Authorization: Bearer $TOKEN" \
      -F platform="$platform" -F version="$VERSION" -F build="$BUILD" -F notes="<notes.txt" -F file=@"$file" \
      "$URL/api/updates/upload"; then
    echo
    echo "$platform: uploaded"
    exit 0
  fi
  echo
  sleep 10
done
echo "::error::$platform: $file did not reach the update channel"
exit 1
