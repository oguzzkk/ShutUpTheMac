#!/bin/bash
# Yeni sürüm çıkarır.
#
#   ./release.sh 1.2.0             hazırla: derle, imzala, DMG ve imzalı appcast (hiçbir şey yayınlamaz)
#   ./release.sh 1.2.0 --publish   yayınla: sürüm commit'i + etiket, GitHub sürümü, en son appcast
#
# Yayın yarıda kalırsa (ağ, gh oturumu…) --publish yeniden çalıştırılabilir; yapılmış adımları atlar.
#
# Güncellemeler Sparkle ile dağıtılıyor. Kurulu kopyalar appcast.xml'i depodan okur ve hem
# appcast'in hem DMG'nin EdDSA imzasını kendi içlerindeki açık anahtarla doğrular. Özel anahtar
# depoda değil; kaybolursa kurulu kopyalar bir daha güncellenemez.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:?kullanım: ./release.sh <sürüm> [--publish]}"
MODE="${2:-}"
REPO="oguzzkk/ShutUpTheMac"
KEY="$HOME/Library/Application Support/ShutUpTheMac/signing/sparkle-ed25519.key"
SPARKLE_BIN=".build/artifacts/sparkle/Sparkle/bin"
APP="build/Shut Up The Mac.app"
DMG_NAME="ShutUpTheMac-$VERSION.dmg"
DMG="dist/$DMG_NAME"
FEED="dist/appcast-$VERSION.xml"     # hazırlanan appcast; canlı appcast.xml'e yalnızca yayında kopyalanır
STAMP="dist/release-$VERSION.env"    # hazırlığın hangi commit'ten ve hangi dosyalarla yapıldığı
DOWNLOAD_PREFIX="https://github.com/$REPO/releases/download/v$VERSION/"
# Kurulu kopyaların sistem sesi izni bu sertifikaya bağlı.
EXPECTED_REQUIREMENT='certificate root = H"a7841de15a42210a789f11ab541eeed02e708406"'

fail() { echo "❌ $*" >&2; exit 1; }
sha() { if [ -f "$1" ]; then shasum -a 256 "$1" | awk '{print $1}'; else echo none; fi; }
clean_except_version() { [ -z "$(git status --porcelain -- . ':!VERSION')" ]; }

# appcast'teki en yüksek sürüm (dosya ya da öğe yoksa boş).
newest_in_feed() {
    [ -f appcast.xml ] || return 0
    python3 - appcast.xml <<'PY'
import sys, xml.etree.ElementTree as ET
ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
found = [i.findtext("sparkle:version", namespaces=ns) for i in ET.parse(sys.argv[1]).getroot().iter("item")]
found = [v for v in found if v]
print(max(found, key=lambda v: tuple(int(x) for x in v.split("."))) if found else "")
PY
}
version_greater() {
    python3 -c 'import sys; a, b = (tuple(int(x) for x in v.split(".")) for v in sys.argv[1:3]); sys.exit(0 if a > b else 1)' "$1" "$2"
}

# Bu sürümün appcast öğesi: adres, boyut ve DMG imzası (her biri ayrı satırda).
# (Heredoc fonksiyonun içinde: macOS'teki bash 3.2, $(...) içindeki heredoc'larda tırnakları
# yanlış ayrıştırabiliyor.)
feed_enclosure() {
    python3 - "$FEED" "$VERSION" <<'PY'
import sys, xml.etree.ElementTree as ET
ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
attr = "{http://www.andymatuschak.org/xml-namespaces/sparkle}edSignature"
items = [i for i in ET.parse(sys.argv[1]).getroot().iter("item")
         if i.findtext("sparkle:version", namespaces=ns) == sys.argv[2]]
if len(items) != 1:
    sys.exit("appcast: %s icin %d oge var" % (sys.argv[2], len(items)))
enclosure = items[0].find("enclosure")
print(enclosure.get("url", ""), enclosure.get("length", ""), enclosure.get(attr, ""), sep="\n")
PY
}

# Hazırlanan appcast'te bu sürümün öğesi DMG ile birebir eşleşiyor mu, appcast'in imzası geçerli mi?
# generate_appcast anahtar uygulamadakiyle eşleşmezse imzasız öğe yazıp yine başarıyla çıkıyor.
verify_feed() {
    local fields url length signature
    fields="$(feed_enclosure)" || fail "appcast okunamadı: $FEED"
    url="$(sed -n 1p <<<"$fields")"
    length="$(sed -n 2p <<<"$fields")"
    signature="$(sed -n 3p <<<"$fields")"
    [ "$url" = "$DOWNLOAD_PREFIX$DMG_NAME" ] || fail "appcast'teki indirme adresi beklenen değil: $url"
    [ "$length" = "$(stat -f%z "$DMG")" ] || fail "appcast'teki boyut DMG ile uyuşmuyor"
    [ -n "$signature" ] || fail "DMG imzasız (imza anahtarı uygulamadaki açık anahtarla eşleşmiyor olabilir)"
    "$SPARKLE_BIN/sign_update" --verify --ed-key-file "$KEY" "$DMG" "$signature" >/dev/null 2>&1 \
        || fail "DMG'nin imzası doğrulanamadı"
    "$SPARKLE_BIN/sign_update" --verify --ed-key-file "$KEY" "$FEED" >/dev/null 2>&1 \
        || fail "appcast'in imzası doğrulanamadı"
}

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "sürüm X.Y.Z biçiminde olmalı: $VERSION"
[ -f "$KEY" ] || fail "güncelleme imza anahtarı yok: $KEY"

# =============================================================================================
if [ "$MODE" = "--publish" ]; then
    [ "$(git rev-parse --abbrev-ref HEAD)" = "main" ] || fail "yayın main dalından yapılır"
    [ -f "$STAMP" ] && [ -f "$DMG" ] && [ -f "$FEED" ] || fail "önce hazırla: ./release.sh $VERSION"
    # shellcheck source=/dev/null
    source "$STAMP"    # PREPARED_HEAD, DMG_SHA256, BASE_FEED_SHA256
    [ "$(sha "$DMG")" = "$DMG_SHA256" ] || fail "DMG hazırlıktan sonra değişmiş; yeniden hazırla"
    verify_feed

    # Yalnızca hazırlanan commit'ten yayınlanır. Yarıda kalmış bir yayında HEAD, onun üstündeki
    # sürüm commit'idir.
    if [ "$(git rev-parse HEAD)" = "$PREPARED_HEAD" ]; then
        clean_except_version || fail "commit'lenmemiş değişiklik var"
        [ "$(tr -d '[:space:]' < VERSION)" = "$VERSION" ] || fail "VERSION dosyası $VERSION değil"
        [ "$(sha appcast.xml)" = "$BASE_FEED_SHA256" ] || fail "appcast.xml hazırlıktan sonra değişmiş; yeniden hazırla"
    elif [ "$(git rev-parse HEAD^)" = "$PREPARED_HEAD" ] && [ "$(git log -1 --format=%s)" = "Release $VERSION" ]; then
        [ -z "$(git status --porcelain)" ] || fail "commit'lenmemiş değişiklik var"
        [ "$(sha appcast.xml)" = "$(sha "$FEED")" ] || fail "sürüm commit'indeki appcast hazırlanandan farklı"
        echo "↻ yarıda kalan yayın sürdürülüyor"
    else
        fail "HEAD hazırlanan commit değil; yeniden hazırla: ./release.sh $VERSION"
    fi

    gh auth status >/dev/null 2>&1 || fail "gh oturumu yok: gh auth login"
    git fetch --quiet origin main
    git merge-base --is-ancestor origin/main HEAD \
        || fail "origin/main yerelde olmayan commit'ler içeriyor; önce birleştir, sonra yeniden hazırla"

    # 1) Sürüm commit'i: VERSION ve yeni appcast.
    if [ "$(git rev-parse HEAD)" = "$PREPARED_HEAD" ]; then
        cp "$FEED" appcast.xml
        git add VERSION appcast.xml
        git diff --cached --quiet || git commit --quiet -m "Release $VERSION"
    fi

    # 2) Etiket: varsa bu commit'i göstermeli.
    if git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null; then
        [ "$(git rev-parse "v$VERSION^{commit}")" = "$(git rev-parse HEAD)" ] \
            || fail "v$VERSION etiketi başka bir commit'i gösteriyor"
    else
        git tag "v$VERSION"
    fi
    REMOTE_TAG="$(git ls-remote --tags origin "refs/tags/v$VERSION" | awk '{print $1}')"
    if [ -z "$REMOTE_TAG" ]; then
        git push --quiet origin "refs/tags/v$VERSION"
    else
        [ "$REMOTE_TAG" = "$(git rev-parse HEAD)" ] || fail "GitHub'daki v$VERSION etiketi başka bir commit'i gösteriyor"
    fi

    # 3) GitHub sürümü ve DMG. Yeniden çalıştırmada DMG üzerine yazılır; yüklenen dosya her
    #    seferinde hazırlıktaki, imzası doğrulanmış DMG'nin aynısı.
    #    Sürüm notu: dist/notes-X.Y.Z.md varsa o, yoksa GitHub'ın commit listesi.
    NOTES=(--generate-notes)
    if [ -f "dist/notes-$VERSION.md" ]; then NOTES=(--notes-file "dist/notes-$VERSION.md"); fi
    if gh release view "v$VERSION" --repo "$REPO" >/dev/null 2>&1; then
        gh release upload "v$VERSION" "$DMG" --repo "$REPO" --clobber
    else
        gh release create "v$VERSION" "$DMG" --repo "$REPO" --verify-tag \
            --title "Shut Up The Mac $VERSION" "${NOTES[@]}"
    fi

    # 4) En son appcast'i taşıyan main. Daha önce itilseydi uygulamalar henüz yüklenmemiş bir
    #    dosyayı indirmeye çalışırdı.
    git push --quiet origin HEAD:main
    echo "✅ yayınlandı: https://github.com/$REPO/releases/tag/v$VERSION"
    exit 0
fi
[ -z "$MODE" ] || fail "bilinmeyen seçenek: $MODE"

# =============================================================================================
# Hazırla. Sürüm commit'lenmiş koddan derlenmeli; canlı appcast.xml'e dokunulmaz.
clean_except_version || fail "commit'lenmemiş değişiklik var; sürüm commit'lenmiş koddan derlenmeli"
git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null && fail "v$VERSION etiketi zaten var"
[ -z "$(git ls-remote --tags origin "refs/tags/v$VERSION" 2>/dev/null)" ] || fail "v$VERSION GitHub'da zaten var"
NEWEST="$(newest_in_feed)"
if [ -n "$NEWEST" ] && ! version_greater "$VERSION" "$NEWEST"; then
    fail "$VERSION, yayındaki son sürümden ($NEWEST) büyük olmalı"
fi

printf '%s\n' "$VERSION" > VERSION
./make-app.sh --release

REQUIREMENT="$(codesign -d -r- "$APP" 2>&1)"
grep -qF "$EXPECTED_REQUIREMENT" <<<"$REQUIREMENT" || fail "paket beklenen sertifikayla imzalanmamış"
SIGNATURE_INFO="$(codesign -dv "$APP" 2>&1)"
grep -q "(runtime)" <<<"$SIGNATURE_INFO" || fail "hardened runtime kapalı"
ENTITLEMENTS="$(codesign -d --entitlements - "$APP" 2>&1)"
if grep -q "allow-dyld-environment-variables" <<<"$ENTITLEMENTS"; then
    fail "DYLD ortam değişkenlerine izin verilmemeli"
fi
ARCHS="$(lipo -archs "$APP/Contents/MacOS/ShutUpTheMac")"
for arch in arm64 x86_64; do
    grep -qw "$arch" <<<"$ARCHS" || fail "$arch eksik"
done

# DMG: uygulama + Uygulamalar kısayolu, sürükle-bırak kurulum için. İnsanlar ve Sparkle aynı
# dosyayı indiriyor.
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/dmg" "$STAGE/feed" dist
ditto "$APP" "$STAGE/dmg/Shut Up The Mac.app"
ln -s /Applications "$STAGE/dmg/Applications"
rm -f "$DMG"
hdiutil create -volname "Shut Up The Mac" -srcfolder "$STAGE/dmg" -fs APFS -format ULFO "$DMG" >/dev/null

# Appcast: generate_appcast, klasördeki her arşivin adresini verilen ön ekle yeniden yazar. Eski
# öğeler bozulmasın diye boş bir klasörde yalnızca canlı appcast'in kopyası ve yeni DMG var.
# Uygulamanın Info.plist'inde SURequireSignedFeed olduğu için appcast'i de imzalıyor.
if [ -f appcast.xml ]; then cp appcast.xml "$STAGE/feed/appcast.xml"; fi
cp "$DMG" "$STAGE/feed/"
OUTPUT="$("$SPARKLE_BIN/generate_appcast" "$STAGE/feed" \
    --ed-key-file "$KEY" \
    --download-url-prefix "$DOWNLOAD_PREFIX" \
    --link "https://github.com/$REPO/releases" \
    --maximum-deltas 0 2>&1)" || { echo "$OUTPUT" >&2; fail "generate_appcast başarısız"; }
echo "$OUTPUT"
if grep -qi "does not match" <<<"$OUTPUT"; then
    fail "imza anahtarı uygulamadaki açık anahtarla eşleşmiyor"
fi
cp "$STAGE/feed/appcast.xml" "$FEED"
verify_feed

cat > "$STAMP" <<EOF
PREPARED_HEAD=$(git rev-parse HEAD)
DMG_SHA256=$(sha "$DMG")
BASE_FEED_SHA256=$(sha appcast.xml)
EOF

echo
echo "✅ hazır: $DMG"
echo "   Denemek için DMG'yi aç ve uygulamayı Uygulamalar'a sürükle."
echo "   Yayınlamak için: ./release.sh $VERSION --publish"
