#!/bin/zsh
# Builds Decibel and publishes it as THE beta: one GitHub pre-release tagged "beta", replaced each time,
# so betas never pile up as versions. Only Macs with `defaults write local.hearing.app betaUpdates -bool true`
# are offered it; everyone else (and the website) stays on the latest finished version.
# Usage: scripts/beta.sh 3.2 "What changed"
set -euo pipefail
cd "$(dirname "$0")/.."

NEXT=${1:?usage: scripts/beta.sh <next version> [notes]}
[[ "$NEXT" =~ '^[0-9]+(\.[0-9]+)*$' ]] || { echo "Version must look like 3.2"; exit 1; }
VERSION="$NEXT-beta"
NOTES=${2:-"Decibel $NEXT beta"}
BUILD=$(git rev-list --count HEAD)

[[ -z "$(git status --porcelain)" ]] || { echo "Commit your changes first."; exit 1; }

# The version goes in through the build, not the project file, so main keeps the finished version.
xcodebuild -project Decibel.xcodeproj -scheme Decibel -configuration Release \
  -derivedDataPath build/DerivedData MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
  clean build | grep -E "error|BUILD" || true
APP=build/DerivedData/Build/Products/Release/Decibel.app
"$APP/Contents/MacOS/Decibel" --selftest | tail -1

rm -f build/Decibel.zip build/version.txt
ditto -c -k --keepParent "$APP" build/Decibel.zip
echo "$VERSION $BUILD" > build/version.txt

git push -q origin HEAD
gh release delete beta --cleanup-tag -y 2>/dev/null || true
git tag -d beta 2>/dev/null || true
gh release create beta build/Decibel.zip build/version.txt --prerelease --target "$(git rev-parse HEAD)" \
  --title "Decibel $NEXT beta (build $BUILD)" --notes "$NOTES"
echo "Released Decibel $NEXT beta, build $BUILD"
