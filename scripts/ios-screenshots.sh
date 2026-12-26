#!/bin/bash
# ==============================================================================
# Captures App Store screenshots at true device resolution using the iOS
# Simulator, which is the only way to hit Apple's exact required pixel sizes.
#
#   iPhone 6.9"  -> 1320x2868 or 1290x2796  (this slot covers 6.5/6.7/6.9)
#   iPad 13"     -> 2048x2732 or 2064x2752   (required because the app is universal)
#
# The app is built once for the simulator; for each screen the bundled
# index.html is patched to open on that page, then reinstalled and captured.
# ==============================================================================
set -euo pipefail

WORK="${GITHUB_WORKSPACE:-$(pwd)}"
OUT="$WORK/appstore-screenshots"
IOS_DIR="$WORK/ios/App"
mkdir -p "$OUT"

cd "$IOS_DIR"
if [ -e App.xcworkspace ]; then XCPROJ=(-workspace App.xcworkspace); else XCPROJ=(-project App.xcodeproj); fi

echo "--- building for the simulator (no signing needed) ---"
xcodebuild "${XCPROJ[@]}" -scheme App -configuration Release \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build build \
  CODE_SIGNING_ALLOWED=NO 2>&1 | tail -15

APP="$(find build/Build/Products -maxdepth 2 -name 'App.app' | head -1)"
[ -n "$APP" ] || { echo "::error::simulator build produced no App.app"; exit 1; }
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")"
echo "Built $APP  ($BUNDLE_ID)"

# ---------------------------------------------------------- device selection --
pick_device_type() {   # $1 = node filter expression over the name
  xcrun simctl list devicetypes -j | node -e "
    let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
      const types=JSON.parse(d).devicetypes.filter(t=>$1);
      if(!types.length){console.log('');return;}
      const num=n=>parseInt((n.match(/\\d+/)||[0])[0],10);
      types.sort((a,b)=>num(b.name)-num(a.name));
      console.log(types[0].identifier+'|'+types[0].name);
    })"
}
LATEST_RUNTIME="$(xcrun simctl list runtimes -j | node -e "
  let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
    const r=JSON.parse(d).runtimes.filter(r=>r.isAvailable&&/iOS/.test(r.name));
    r.sort((a,b)=>parseFloat(b.version)-parseFloat(a.version));
    console.log(r.length?r[0].identifier:'');
  })")"
[ -n "$LATEST_RUNTIME" ] || { echo "::error::no iOS simulator runtime available"; exit 1; }
echo "Runtime: $LATEST_RUNTIME"

# Apple enforces exact dimensions; resize if the device's native size is not
# one of the accepted values for that slot.
normalise() {             # $1 file  $2 accepted sizes  $3 fallback target
  local w h cur
  w="$(sips -g pixelWidth "$1" | awk '/pixelWidth/{print $2}')"
  h="$(sips -g pixelHeight "$1" | awk '/pixelHeight/{print $2}')"
  cur="${w}x${h}"
  case " $2 " in *" $cur "*) echo "$cur"; return;; esac
  sips -z "${3#*x}" "${3%x*}" "$1" --out "$1" >/dev/null 2>&1
  echo "$cur -> $3"
}

# A screenshot job that never asks whether the app is still running cannot
# tell a working screen from a crashed one - it captures a black PNG and goes
# green. Apple rejected 1.0 (28) for crashing after launch and this job passed
# on the same commit. So check, and when the app is gone hand back the
# simulator's own crash report instead of a colour. This is the substitute for
# the physical device we do not have.
CRASH_DIR="$HOME/Library/Logs/DiagnosticReports"
assert_alive() {                      # $1 udid   $2 what, for the message
  local udid="$1" what="$2" newest services
  services="$(xcrun simctl spawn "$udid" launchctl list 2>/dev/null || true)"
  # If the query itself gave nothing back we cannot tell running from crashed.
  # Say so and carry on: a check that fails the build when it is the check
  # that broke would be worse than no check at all.
  if [ -z "$services" ]; then
    echo "  (could not read the simulator process list - liveness unverified on $what)"
    return 0
  fi
  case "$services" in *"$BUNDLE_ID"*) return 0 ;; esac
  echo "::error::PulseRoom was gone within seconds of launching on $what - this is the crash App Review reports"
  newest="$(ls -t "$CRASH_DIR"/*.ips 2>/dev/null | head -1 || true)"
  if [ -n "$newest" ]; then
    echo "--- $(basename "$newest") ---"
    head -60 "$newest"
  else
    echo "(no crash report found under $CRASH_DIR)"
  fi
  return 1
}

shoot_device() {          # $1 device-type|name   $2 label   $3.. pages
  local spec="$1"; shift
  local label="$1"; shift
  local type="${spec%%|*}" name="${spec##*|}"
  echo "--- $label: $name ---"
  local udid
  udid="$(xcrun simctl create "shot-$label" "$type" "$LATEST_RUNTIME")"
  xcrun simctl boot "$udid"
  xcrun simctl bootstatus "$udid" -b >/dev/null 2>&1 || sleep 20
  xcrun simctl status_bar "$udid" override --time "9:41" \
    --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 >/dev/null 2>&1 || true

  local n=1
  for page in "$@"; do
    # open the app on the requested page
    python3 - "$APP/public/index.html" "$page" <<'PY'
import sys, re
path, page = sys.argv[1], sys.argv[2]
html = open(path, encoding='utf-8').read()
html = re.sub(r'<script>window\.__startPage=.*?</script>\n?', '', html)
html = html.replace('<script src="app.js">',
                    '<script>window.__startPage=%r;</script>\n  <script src="app.js">' % page)
open(path, 'w', encoding='utf-8').write(html)
PY
    xcrun simctl install "$udid" "$APP"
    xcrun simctl launch "$udid" "$BUNDLE_ID" >/dev/null
    sleep 6
    assert_alive "$udid" "$label/$page" || exit 1
    local file="$OUT/${label}-${n}-${page}.png"
    xcrun simctl io "$udid" screenshot "$file" >/dev/null 2>&1
    xcrun simctl terminate "$udid" "$BUNDLE_ID" >/dev/null 2>&1 || true
    if [ "$label" = "iphone" ]; then
      SIZE="$(normalise "$file" "1320x2868 2868x1320 1290x2796 2796x1290 1260x2736 2736x1260" "1290x2796")"
    else
      SIZE="$(normalise "$file" "2064x2752 2752x2064 2048x2732 2732x2048" "2048x2732")"
    fi
    echo "  $(basename "$file")  $SIZE"
    n=$((n+1))
  done
  xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
  xcrun simctl delete "$udid" >/dev/null 2>&1 || true
}

# The Media Manager's 6.9" slot covers 6.5/6.7/6.9 and wants 1320x2868 or
# 1290x2796, so prefer models whose native resolution already matches.
IPHONE=""
for want in "iPhone 17 Pro Max" "iPhone 16 Pro Max" "iPhone 15 Pro Max" "iPhone 14 Pro Max"; do
  IPHONE="$(pick_device_type "t.name === '$want'")"
  [ -n "$IPHONE" ] && break
done
[ -n "$IPHONE" ] || IPHONE="$(pick_device_type "/iPhone/.test(t.name) && /Pro Max|Plus/.test(t.name)")"
[ -n "$IPHONE" ] || IPHONE="$(pick_device_type "/iPhone/.test(t.name)")"
IPAD="$(pick_device_type "/iPad Pro/.test(t.name) && /13-inch|12\.9/.test(t.name)")"
[ -n "$IPAD" ] || IPAD="$(pick_device_type "/iPad/.test(t.name)")"

shoot_device "$IPHONE" "iphone" delay reverb eq comp reference
shoot_device "$IPAD"   "ipad"   delay reverb eq comp reference

echo
echo "--- captured ---"
ls -la "$OUT"
