#!/bin/bash
#
# release-resume.sh — finish a release pipeline that was interrupted at
# notarize-wait time. Skips re-build + re-submit and goes straight to
# staple → DMG → DMG-notarize → tag → push → GitHub release.
#
# Usage:
#   ./Scripts/release-resume.sh <accepted-app-submission-id>
#
# Prereq: $1 must already be Accepted in `xcrun notarytool history`.
# We staple the build/Shunt.app that's currently on disk, package it into
# a fresh DMG, and submit the DMG for its own notarization (DMG notary is
# a separate submission). The tag/push/release-create steps are idempotent
# with the sister script Scripts/release.sh.

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$PROJECT_DIR/build"
APP_NAME="Shunt"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
DMG_PATH="$BUILD_DIR/$APP_NAME.dmg"
DMG_VOL_NAME="Shunt"

TEAM_ID="6NSZVJU6BP"
SIGN_IDENTITY="Developer ID Application: CESAR RAUL ARAQUE BLANCO ($TEAM_ID)"
NOTARY_PROFILE="ShuntNotary"
GH_REPO="craraque/shunt"

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <accepted-app-submission-id>"
    exit 2
fi
APP_SUBMISSION_ID="$1"

[[ -d "$APP_BUNDLE" ]] || { echo "ERROR: $APP_BUNDLE missing — run Scripts/build.sh first"; exit 1; }

# Sanity: confirm the submission is actually Accepted before stapling.
echo "▸ Verifying app submission $APP_SUBMISSION_ID is Accepted"
STATUS=$(xcrun notarytool info "$APP_SUBMISSION_ID" \
    --keychain-profile "$NOTARY_PROFILE" 2>&1 | awk '/^[[:space:]]*status:/{print $2}' | head -1)
if [[ "$STATUS" != "Accepted" ]]; then
    echo "ERROR: submission status is '$STATUS', not Accepted — refusing to staple"
    exit 1
fi

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_BUNDLE/Contents/Info.plist")
BUILD_NUMBER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_BUNDLE/Contents/Info.plist")
TAG="v$VERSION"
echo "▸ Resuming release for $TAG (build $BUILD_NUMBER)"

# Staple ticket onto the .app on disk (notary keeps the ticket server-side
# for ~10 d before requiring re-submit; staple inlines it so offline
# verification works).
echo "▸ Stapling .app"
xcrun stapler staple "$APP_BUNDLE"
xcrun stapler validate "$APP_BUNDLE"

# Build DMG
echo "▸ Building DMG"
DMG_STAGING="$BUILD_DIR/dmg-staging"
rm -rf "$DMG_STAGING" "$DMG_PATH"
mkdir -p "$DMG_STAGING"
cp -R "$APP_BUNDLE" "$DMG_STAGING/$APP_NAME.app"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create \
    -volname "$DMG_VOL_NAME" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDZO \
    -fs HFS+ \
    "$DMG_PATH"
rm -rf "$DMG_STAGING"

echo "▸ Signing DMG"
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"

echo "▸ Submitting DMG to Apple notary service"
xcrun notarytool submit "$DMG_PATH" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait

echo "▸ Stapling DMG"
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

# Tag (idempotent)
if git rev-parse "$TAG" >/dev/null 2>&1; then
    echo "▸ Tag $TAG already exists locally — skipping retag"
else
    echo "▸ Tagging $TAG"
    git tag -a "$TAG" -m "Shunt $TAG (build $BUILD_NUMBER)"
fi

if git ls-remote --tags origin "refs/tags/$TAG" | grep -q "$TAG"; then
    echo "▸ Tag $TAG already on origin — skipping push"
else
    echo "▸ Pushing $TAG to origin"
    git push origin "$TAG"
fi

DMG_FILENAME="Shunt-$TAG.dmg"
DMG_RENAMED="$BUILD_DIR/$DMG_FILENAME"
cp "$DMG_PATH" "$DMG_RENAMED"

if gh release view "$TAG" --repo "$GH_REPO" >/dev/null 2>&1; then
    echo "▸ Release $TAG exists — uploading asset (clobbering)"
    gh release upload "$TAG" "$DMG_RENAMED" --repo "$GH_REPO" --clobber
else
    echo "▸ Creating release $TAG"
    gh release create "$TAG" "$DMG_RENAMED" \
        --repo "$GH_REPO" \
        --title "Shunt $TAG" \
        --generate-notes
fi

echo
echo "✓ Resumed release published: https://github.com/$GH_REPO/releases/tag/$TAG"
