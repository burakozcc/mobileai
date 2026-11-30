#!/usr/bin/env bash
#
# Tools/fetch-llama.sh
#
# llama.cpp xcframework'unu indirir ve Vendor/ altina yerlestirir.
#
# NEDEN HAZIR ARTIFACT'I OLDUGU GIBI KULLANMIYORUZ: llama.cpp'nin GUNCEL
# release'lerinde iOS SIMULATOR DILIMI YOK (PR #27252, 2026-08-17 -- release
# is akisi artik yalnizca "macos ios-device" deriyor). AuraVoiceTests
# simulatorde kostugu ve uygulamanin tamamini linkledigi icin guncel artifact
# ile derleme "no library for this platform" ile patlar.
#
# Bu yuzden PR oncesi son surume (b10456) pinlendik; o zip ios-arm64 VE
# ios-arm64_x86_64-simulator dilimlerini iceriyor. Dogrulandi: zip'in merkezi
# dizini okunarak.
#
# Xcode DISINDA calisir (build phase degil), boylece
# ENABLE_USER_SCRIPT_SANDBOXING: YES ayarina dokunmuyoruz.
#
# BUTUNLUK PINI: bu zip'ten cikan llama.framework uygulamaya GOMULUYOR ve
# imzalaniyor (project.yml: embed + codeSign). Bayt sayisi butunluk kaniti
# degil: ayni boyutta baska bir dosya ondan gecer. Bu yuzden sha256 ZORUNLU;
# degeri bilinmeyen bir zip acilmadan reddediliyor.
#
# Pinin kaynagi: GitHub release API'sinin `digest` alani
#   GET /repos/ggml-org/llama.cpp/releases/tags/b10456
#   -> llama-b10456-xcframework.zip, size 286349259,
#      digest sha256:0223bedd...88cc02   (okundugu tarih: 2026-12-01)
# Boyut asagidaki PINNED_BYTES ile birebir ayni. Pin gercek indirmede
# SINANDI: dalga-1'in ilk CI kosusu (run 46525953588, 2026-11-30) onbellegi
# iskaladi, zip'i indirdi ve "sha256 dogrulandi" yazdi. Tutmasaydi betik
# dururdu -- sessizce gecmez.
#
# Cihaz dilimi (ios-arm64) da asagidaki python blogunda ZORUNLU: eksikse betik
# duruyor. CI'daki "Build (iOS device, Release)" isi bu dilime linkleniyor.
#
set -euo pipefail

PINNED_TAG="b10456"
PINNED_BYTES=286349259
PINNED_SHA256="0223bedd0a01232399d943dcb72bc227882bc90df98e29d7a92343531a88cc02"

TAG="${LLAMA_TAG:-$PINNED_TAG}"

if [ "$TAG" = "$PINNED_TAG" ]; then
  # Pinli etikette ortam degiskeni pini EZEMEZ: ezebilseydi CI'da yanlis
  # ayarlanmis tek bir degisken dogrulamayi fiilen kapatirdi.
  EXPECTED_BYTES="$PINNED_BYTES"
  EXPECTED_SHA256="$PINNED_SHA256"
else
  # Baska etiket denemek serbest, ama dogrulamasiz degil: yukaridaki pinler
  # o etikete ait olmadigi icin ozet disaridan verilmek zorunda.
  if [ -z "${LLAMA_SHA256:-}" ]; then
    echo "HATA: LLAMA_TAG=$TAG pinli etiket ($PINNED_TAG) degil; LLAMA_SHA256 verilmeden indirilmez." >&2
    exit 1
  fi
  EXPECTED_BYTES=""
  EXPECTED_SHA256="$(printf '%s' "$LLAMA_SHA256" | tr 'A-F' 'a-f')"
fi

URL="https://github.com/ggml-org/llama.cpp/releases/download/${TAG}/llama-${TAG}-xcframework.zip"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$ROOT/Vendor"
FRAMEWORK="$DEST/llama.xcframework"

if [ -d "$FRAMEWORK" ] && [ -z "${LLAMA_FORCE:-}" ]; then
  echo "llama.xcframework zaten var, atlanıyor (yeniden indirmek icin LLAMA_FORCE=1)."
  exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "Indiriliyor: $URL"
curl -fL --retry 3 -o "$WORK/llama.zip" "$URL"

# Bayt sayisi IKINCIL: yarim inen dosyayi 286 MB'i ozetlemeden, net bir
# mesajla yakaliyor. Butunlugu kanitlayan asagidaki sha256.
ACTUAL_BYTES=$(wc -c < "$WORK/llama.zip" | tr -d ' ')
if [ -n "$EXPECTED_BYTES" ] && [ "$ACTUAL_BYTES" != "$EXPECTED_BYTES" ]; then
  echo "HATA: beklenen $EXPECTED_BYTES bayt, gelen $ACTUAL_BYTES" >&2
  exit 1
fi

ACTUAL_SHA256="$(shasum -a 256 "$WORK/llama.zip" | cut -d' ' -f1)"
echo "sha256: $ACTUAL_SHA256"
if [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
  echo "HATA: sha256 tutmuyor." >&2
  echo "  beklenen: $EXPECTED_SHA256" >&2
  echo "  gelen:    $ACTUAL_SHA256" >&2
  echo "Zip ACILMADI. Pin yanlis sabitlenmis de olabilir, dosya degismis de;" >&2
  echo "hangisi oldugu anlasilmadan pini gelen degerle degistirmeyin." >&2
  exit 1
fi
echo "sha256 dogrulandi."

unzip -q "$WORK/llama.zip" -d "$WORK/x"
SRC="$WORK/x/build-apple/llama.xcframework"
[ -d "$SRC" ] || { echo "HATA: zip icinde beklenen yol yok: build-apple/llama.xcframework" >&2; exit 1; }

# Yalnizca iOS dilimleri kalsin. tvOS/xrOS/macOS ~200 MB ve uygulamaya hic
# girmiyor; Info.plist'ten de dusurulmeli, aksi halde Xcode'un
# "Process XCFramework" adimi eksik dizin icin patlar.
python3 - "$SRC" <<'PYEOF'
import os, plistlib, shutil, sys

root = sys.argv[1]
keep = {"ios-arm64", "ios-arm64_x86_64-simulator"}
plist_path = os.path.join(root, "Info.plist")

with open(plist_path, "rb") as f:
    plist = plistlib.load(f)

libraries = plist.get("AvailableLibraries", [])
kept = [lib for lib in libraries if lib.get("LibraryIdentifier") in keep]

missing = keep - {lib.get("LibraryIdentifier") for lib in kept}
if missing:
    raise SystemExit(f"HATA: xcframework'te eksik dilim(ler): {sorted(missing)}")

for lib in kept:
    # dSYM'ler dilim basina ~75 MB ve uygulamaya girmiyor.
    lib.pop("DebugSymbolsPath", None)

plist["AvailableLibraries"] = kept
with open(plist_path, "wb") as f:
    plistlib.dump(plist, f)

for entry in os.listdir(root):
    path = os.path.join(root, entry)
    if os.path.isdir(path) and entry not in keep:
        shutil.rmtree(path)
    elif os.path.isdir(path):
        dsyms = os.path.join(path, "dSYMs")
        if os.path.isdir(dsyms):
            shutil.rmtree(dsyms)

print("korunan dilimler:", sorted(keep))
PYEOF

mkdir -p "$DEST"
rm -rf "$FRAMEWORK"
cp -R "$SRC" "$FRAMEWORK"

echo "--- sonuc ---"
/usr/libexec/PlistBuddy -c "Print :AvailableLibraries" "$FRAMEWORK/Info.plist" | grep LibraryIdentifier
du -sh "$FRAMEWORK"
