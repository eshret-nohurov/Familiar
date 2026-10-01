#!/bin/bash
# Пересобирает Familiar.app (Release) и упаковывает в dist/Familiar.dmg.
# Требует: xcodegen (brew install xcodegen), Xcode.
set -euo pipefail
cd "$(dirname "$0")"

# .noindex — Spotlight не индексирует: иначе собранная копия видна рядом с установленной.
APP="build.noindex/Build/Products/Release/Familiar.app"
STAGE="dist/stage"

# Постоянная подпись личным сертификатом: TCC привязывает права (Accessibility,
# Автоматизация) к сертификату, а не к хэшу — они переживают пересборку. Без
# сертификата (чистый клон) — ad-hoc, и права слетают после каждой сборки.
CERT="Familiar Local Signing"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$CERT\""; then
  IDENTITY="$CERT"
else
  IDENTITY="-"
fi

echo "▸ Генерация проекта…"
xcodegen generate >/dev/null

echo "▸ Сборка Release (подпись: $IDENTITY)…"
rm -rf build.noindex
xcodebuild -project Familiar.xcodeproj -scheme Familiar -configuration Release \
  -derivedDataPath build.noindex \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" OTHER_CODE_SIGN_FLAGS="--timestamp=none" \
  CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES \
  build >/dev/null

echo "▸ Упаковка .dmg…"
rm -rf "$STAGE" dist/Familiar.dmg
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp "dist/Как установить Familiar.txt" "$STAGE/"
hdiutil create -volname "Familiar" -srcfolder "$STAGE" -ov -format UDZO "dist/Familiar.dmg" >/dev/null
rm -rf "$STAGE"

echo "✓ Готово: dist/Familiar.dmg"
