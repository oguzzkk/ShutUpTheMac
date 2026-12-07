#!/bin/bash
# Xcode olmadan .app paketi üretir: SwiftPM derler, paket elle kurulur ve imzalanır.
#
#   ./make-app.sh              derle, ./build içine paketle
#   ./make-app.sh --install    ayrıca /Applications'a kur ve başlat
#   ./make-app.sh --release    dağıtım derlemesi: Apple Silicon + Intel, sabit imza şart
#
# Sürüm numarası VERSION dosyasından gelir; yeni sürümü release.sh hazırlar.
set -euo pipefail
cd "$(dirname "$0")"

INSTALL=0
RELEASE=0
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
        --release) RELEASE=1 ;;
        *) echo "bilinmeyen seçenek: $arg" >&2; exit 2 ;;
    esac
done

VERSION="$(tr -d '[:space:]' < VERSION)"
APP="build/Shut Up The Mac.app"
IDENTITY_NAME="Shut Up The Mac Dev"
# Dağıtılan kopyaların imzası bu sertifikaya bağlı (SHA-1 parmak izi). macOS verilen sistem sesi
# iznini imzaya bağlıyor: bu sertifika değişirse güncelleyen herkes izni yeniden vermek zorunda.
RELEASE_IDENTITY_SHA1="A7841DE15A42210A789F11AB541EEED02E708406"
FEED_URL="https://raw.githubusercontent.com/oguzzkk/ShutUpTheMac/main/appcast.xml"
# Güncellemeleri doğrulayan açık anahtar. Özel anahtar depoda değil:
# ~/Library/Application Support/ShutUpTheMac/signing/sparkle-ed25519.key
SPARKLE_PUBLIC_KEY="Y0P+14agr07ErlmMZA0OKFrDezx43IbOGreSBj2eLJs="
SPARKLE_FRAMEWORK=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"

# İmza kimliği: önce dağıtım sertifikası (parmak iziyle; aynı adlı başka bir sertifika karışmasın).
# Kaynaktan derleyenler kendi "Shut Up The Mac Dev" sertifikalarını kullanabilir; o da yoksa
# ad-hoc. Dağıtım derlemesi ise yalnızca dağıtım sertifikasıyla imzalanır.
IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
if grep -q "$RELEASE_IDENTITY_SHA1" <<<"$IDENTITIES"; then
    SIGN_ID="$RELEASE_IDENTITY_SHA1"
elif [ "$RELEASE" = 1 ]; then
    echo "❌ dağıtım sertifikası ($RELEASE_IDENTITY_SHA1) bulunamadı; dağıtım derlemesi başka imzayla çıkamaz." >&2
    exit 1
else
    SIGN_ID="$(awk -v name="\"$IDENTITY_NAME\"" 'index($0, name) { print $2; exit }' <<<"$IDENTITIES")"
    if [ -z "$SIGN_ID" ]; then
        SIGN_ID="-"
        echo "⚠️  '$IDENTITY_NAME' kimliği yok: ad-hoc imzalanıyor (her derlemede ses izni yeniden istenir)."
    fi
fi

# Hardened runtime açık: başka bir sürecin uygulamayı DYLD_INSERT_LIBRARIES ile başlatıp içine kod
# sokmasını ve onun ses iznini kullanmasını engelliyor. Sertifikamızda Apple ekip kimliği (Team ID)
# olmadığı için kütüphane doğrulaması yetkiyle kapatılıyor, yoksa Sparkle.framework yüklenemezdi
# (bkz. ShutUpTheMac.entitlements).
sign() { codesign --force --sign "$SIGN_ID" --timestamp=none --options runtime "$@"; }

# --- Derleme ----------------------------------------------------------------------------
swift build -c release
BIN="$(swift build -c release --show-bin-path)"
if [ "$RELEASE" = 1 ]; then
    if [ "$(uname -m)" != "arm64" ]; then
        echo "❌ dağıtım derlemesi Apple Silicon bir Mac'te yapılmalı (Intel kısmı ayrıca derleniyor)." >&2
        exit 1
    fi
    # Intel için ayrı derleyip lipo ile birleştiriyoruz: tek komutta iki mimari Xcode istiyor.
    swift build -c release --triple x86_64-apple-macosx15.0 --scratch-path .build/x86_64
    INTEL_BIN="$(swift build -c release --triple x86_64-apple-macosx15.0 --scratch-path .build/x86_64 --show-bin-path)"
    mkdir -p .build/universal
    for product in ShutUpApp shutup; do
        lipo -create "$BIN/$product" "$INTEL_BIN/$product" -output ".build/universal/$product"
    done
    BIN=".build/universal"
fi

# --- Paket ------------------------------------------------------------------------------
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN/ShutUpApp" "$APP/Contents/MacOS/ShutUpTheMac"
cp "$BIN/shutup" "$APP/Contents/Resources/shutup"
cp translations.json "$APP/Contents/Resources/translations.json"

# İkon: yoksa üret (Xcode gerekmez), sonra pakete koy
if [ ! -f build/ShutUpTheMac.icns ]; then
    swift tools/make-icon.swift
    rm -f build/ShutUpTheMac.iconset/icon_64x64.png build/ShutUpTheMac.iconset/icon_1024x1024.png
    iconutil -c icns build/ShutUpTheMac.iconset -o build/ShutUpTheMac.icns
fi
cp build/ShutUpTheMac.icns "$APP/Contents/Resources/AppIcon.icns"

# Sparkle: sandbox'sız uygulamada XPC servisleri kullanılmıyor, başlıklar yalnızca derleme için.
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
ditto "$SPARKLE_FRAMEWORK" "$FRAMEWORK"
for part in XPCServices Headers PrivateHeaders Modules; do
    rm -rf "${FRAMEWORK:?}/Versions/Current/$part" "${FRAMEWORK:?}/$part"
done
# Sparkle'ı doğrudan paketteki yerinden yükle: @rpath araması önce başka klasörlere bakıyordu
# (Contents/MacOS, derleme makinesindeki araç zinciri).
install_name_tool -change @rpath/Sparkle.framework/Versions/B/Sparkle \
    @executable_path/../Frameworks/Sparkle.framework/Versions/B/Sparkle \
    "$APP/Contents/MacOS/ShutUpTheMac" 2>/dev/null
LINKS="$(otool -L "$APP/Contents/MacOS/ShutUpTheMac")"
if ! grep -q "@executable_path/../Frameworks/Sparkle.framework/Versions/B/Sparkle" <<<"$LINKS"; then
    echo "❌ Sparkle'ın yükleme yolu değiştirilemedi (çerçeve sürümü değişmiş olabilir)." >&2
    exit 1
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Shut Up The Mac</string>
    <key>CFBundleDisplayName</key><string>Shut Up The Mac</string>
    <key>CFBundleIdentifier</key><string>com.oguzkaan.shutupthemac</string>
    <key>CFBundleExecutable</key><string>ShutUpTheMac</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>LSUIElement</key><true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Shut Up The Mac, uygulama başına ses seviyesini ayarlayabilmek için sistem ses akışını okur. Mikrofon kaydı yapmaz.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>Shut Up The Mac, uygulama başına sesi kısabilmek için ses akışlarını işaretler.</string>
    <key>SUFeedURL</key><string>$FEED_URL</string>
    <key>SUPublicEDKey</key><string>$SPARKLE_PUBLIC_KEY</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <!-- Saatte bir kontrol (Sparkle'ın izin verdiği en sık aralık): yeni sürüm en geç bir saat
         içinde bildirim olarak görünür. Her seferinde ~1 KB'lık appcast okunuyor. -->
    <key>SUScheduledCheckInterval</key><integer>3600</integer>
    <!-- Güncellemeyi yalnızca EdDSA anahtarı yetkilendirsin: DMG açılmadan imzası doğrulanır ve
         appcast'in kendisi de imzalı olmalı. Bunlar olmadan imza sertifikası tek başına (ya da
         değiştirilmiş bir appcast) güncelleme yetkilendirebiliyordu. -->
    <key>SUVerifyUpdateBeforeExtraction</key><true/>
    <key>SURequireSignedFeed</key><true/>
</dict>
</plist>
PLIST

# --- İmza: içten dışa, --deep olmadan ----------------------------------------------------
sign "$FRAMEWORK/Versions/Current/Autoupdate"
sign "$FRAMEWORK/Versions/Current/Updater.app"
sign "$FRAMEWORK"
sign --entitlements ShutUpTheMac.entitlements "$APP"
codesign --verify --deep --strict "$APP"
echo "✅ $PWD/$APP ($VERSION)"

# --install: kalıcı konuma kur ve oradan başlat. Paket yeniden imzalanmıyor: ditto imzayı ve
# çerçevedeki sembolik bağlantıları olduğu gibi taşıyor; kurulan paket derlenenle birebir aynı.
if [ "$INSTALL" = 1 ]; then
    TARGET="/Applications/Shut Up The Mac.app"
    pkill -x ShutUpTheMac 2>/dev/null || true   # -x: süreç adıyla eşleş, komut satırıyla değil (kendini öldürmesin)
    sleep 1
    rm -rf "$TARGET"
    ditto "$APP" "$TARGET"
    open "$TARGET"
    echo "✅ kuruldu ve başlatıldı: $TARGET"
fi
