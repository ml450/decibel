#!/bin/zsh
# Builds Decibel, runs the self-test, and publishes Decibel.zip as a GitHub release.
# Usage: scripts/release.sh 1.1 "What changed"
#        scripts/release.sh 2.8-beta.1 "What changed"   → a pre-release, offered only to Macs with
#        "Beta versions" on (the website and everyone else stay on the latest finished version)
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=${1:?usage: scripts/release.sh <version> [notes]}
NOTES=${2:-"Decibel $VERSION"}
BUILD=$(git rev-list --count HEAD)

[[ -z "$(git status --porcelain)" ]] || { echo "Commit your changes first."; exit 1; }

[[ "$VERSION" =~ '^[0-9]+(\.[0-9]+)*(-beta\.[0-9]+)?$' ]] || { echo "Version must look like 2.8 or 2.8-beta.1"; exit 1; }
BETA=()
TITLE="Decibel $VERSION"
if [[ "$VERSION" == *-beta.* ]]; then
  BETA=(--prerelease)
  TITLE="Decibel ${VERSION/-beta./ beta }"
fi

sed -i '' -E "s/MARKETING_VERSION = [^;]+;/MARKETING_VERSION = \"$VERSION\";/; s/CURRENT_PROJECT_VERSION = [^;]+;/CURRENT_PROJECT_VERSION = $BUILD;/" Decibel.xcodeproj/project.pbxproj

xcodebuild -project Decibel.xcodeproj -scheme Decibel -configuration Release \
  -derivedDataPath build/DerivedData clean build | grep -E "error|BUILD" || true
APP=build/DerivedData/Build/Products/Release/Decibel.app
"$APP/Contents/MacOS/Decibel" --selftest | tail -1

rm -f build/Decibel.zip
ditto -c -k --keepParent "$APP" build/Decibel.zip

git diff --quiet || git commit -qam "Release $VERSION"
git tag "v$VERSION"
git push -q origin HEAD "v$VERSION"
# A finished version takes over from the beta.
[[ ${#BETA} -eq 0 ]] && { gh release delete beta --cleanup-tag -y 2>/dev/null || true; git tag -d beta 2>/dev/null || true; }
gh release create "v$VERSION" build/Decibel.zip --title "$TITLE" --notes "$NOTES" "${BETA[@]}"
echo "Released $TITLE"
