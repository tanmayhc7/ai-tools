#!/bin/bash
# Builds one disk image (dist/AI-Tools.dmg) holding all five apps, with an Applications shortcut
# so installing is a drag. Uses only tools that ship with macOS (hdiutil); no Xcode needed.
#
#   ./tools/make-dmg.sh               build every app (runs each app's tests), then make the image
#   ./tools/make-dmg.sh --skip-build  reuse the apps already built in each folder's build/
#
# Installing or updating from the image only replaces the .app bundles. Your data (the KeyVault
# vault, the ChatKeep archive, settings) lives in ~/Library and is never touched.
set -euo pipefail
cd "$(dirname "$0")/.."

APPS=(keyvault:KeyVault leakguard:LeakGuard redact:Redact contextpack:ContextPack chatkeep:ChatKeep)
SKIP_BUILD=0
[ "${1:-}" = "--skip-build" ] && SKIP_BUILD=1

for entry in "${APPS[@]}"; do
  dir="${entry%%:*}"; name="${entry##*:}"
  if [ "$SKIP_BUILD" = 0 ]; then
    echo "→ Building $name"
    (cd "$dir" && ./build.sh >/dev/null)
  fi
  [ -d "$dir/build/$name.app" ] || { echo "✗ $dir/build/$name.app is missing. Run without --skip-build."; exit 1; }
done

VERSION="$(date +%Y.%m.%d)"
STAGE="$(mktemp -d)/AI Tools"
mkdir -p "$STAGE" dist
for entry in "${APPS[@]}"; do
  dir="${entry%%:*}"; name="${entry##*:}"
  cp -R "$dir/build/$name.app" "$STAGE/"
done
# Cloud-synced folders (iCloud Desktop) attach Finder metadata that breaks code signatures.
xattr -cr "$STAGE"
for entry in "${APPS[@]}"; do
  name="${entry##*:}"
  codesign --verify --deep --strict "$STAGE/$name.app" 2>/dev/null \
    || { echo "✗ $name.app failed its signature check; rebuild it."; exit 1; }
done
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/Read Me.txt" <<TXT
AI Tools $VERSION: KeyVault, LeakGuard, Redact, ContextPack, ChatKeep

Install: drag the apps you want onto Applications. Updating works the same way and
keeps your data (it lives in ~/Library, not in the apps).

First launch on another Mac: the apps are signed on the Mac that built them, not notarized by
Apple, so macOS may say it can't verify them. Open System Settings > Privacy & Security, scroll
to the message about the app, and choose Open Anyway. Once is enough. (A Mac that built the
apps itself, or got this file without downloading it, usually shows no warning.)
TXT

OUT="dist/AI-Tools-$VERSION.dmg"
rm -f "$OUT"
hdiutil create -quiet -volname "AI Tools" -srcfolder "$STAGE" -fs HFS+ -format UDZO -imagekey zlib-level=9 "$OUT"
rm -rf "$(dirname "$STAGE")"
shasum -a 256 "$OUT" | cut -d' ' -f1 > "$OUT.sha256"
echo "✓ Built $OUT ($(du -h "$OUT" | cut -f1))"
echo "  SHA-256: $(cat "$OUT.sha256")"
