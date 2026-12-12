#!/bin/bash
# Builds DanielAvatar.app (with the DanielAvatar Camera extension) into ./build
#   ./build.sh            build only
#   ./build.sh --install  build, copy to /Applications (needed for the camera extension) and launch
#   ./build.sh --local    build signed for this Mac only, without the camera extension entitlement
#                         (everything works except installing DanielAvatar Camera; no Apple team needed)
#
# Needs Xcode and XcodeGen (brew install xcodegen). The camera extension needs a paid Apple Developer
# team; set DEVELOPMENT_TEAM=XXXXXXXXXX or the script picks the first paid team Xcode knows about.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

command -v xcodegen >/dev/null || { echo "Install XcodeGen first: brew install xcodegen"; exit 1; }
mkdir -p Resources; [ -f Resources/AppIcon.icns ] || Scripts/make_icon.sh

if [ "${1:-}" = "--local" ]; then
  xcodegen generate --quiet
  xcodebuild -project DanielAvatar.xcodeproj -target DanielAvatar -configuration Release SYMROOT="$PWD/.derived/local" \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= CODE_SIGN_ENTITLEMENTS=App/DanielAvatar-local.entitlements build -quiet
  mkdir -p build && rm -rf build/DanielAvatar.app && cp -R .derived/local/Release/DanielAvatar.app build/
  echo "Built build/DanielAvatar.app (local signing)"
  exit 0
fi

if [ -z "${DEVELOPMENT_TEAM:-}" ]; then
  DEVELOPMENT_TEAM="$(defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>/dev/null \
    | awk '/isFreeProvisioningTeam = 0/{paid=1} /teamID =/{gsub(/[;" ]/,"",$3); if(paid){print $3; exit} } /}/{paid=0}')"
fi
if [ -z "${DEVELOPMENT_TEAM:-}" ]; then
  echo "No paid Apple Developer team found in Xcode. Set DEVELOPMENT_TEAM=<your team id>."
  exit 1
fi
echo "Signing team: $DEVELOPMENT_TEAM"

xcodegen generate --quiet
xcodebuild -project DanielAvatar.xcodeproj -scheme DanielAvatar -configuration Release \
  -derivedDataPath .derived -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" CODE_SIGN_STYLE=Automatic \
  build -quiet

mkdir -p build
rm -rf build/DanielAvatar.app
cp -R .derived/Build/Products/Release/DanielAvatar.app build/
echo "Built build/DanielAvatar.app"

if [ "${1:-}" = "--install" ]; then
  pkill -x DanielAvatar 2>/dev/null || true
  rm -rf /Applications/DanielAvatar.app
  cp -R build/DanielAvatar.app /Applications/
  open /Applications/DanielAvatar.app
  echo "Installed to /Applications and launched"
fi
