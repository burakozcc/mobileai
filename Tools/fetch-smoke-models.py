#!/usr/bin/env python3
#
# Tools/fetch-smoke-models.py
#
# Cihaz içi duman testlerinin (AuraVoiceTests/DumanTestleri.swift) ihtiyaç
# duyduğu iki GERÇEK modeli indirir:
#
#   1. WhisperKit tiny (Core ML, ~77 MB) -- argmaxinc/whisperkit-coreml
#      deposunun `openai_whisper-tiny/` klasörü. Uygulamanın kullanıcıya
#      indirdiği klasörle aynı yerden, aynı yerleşimle.
#   2. SmolLM2-135M-Instruct Q4_K_M (GGUF, ~105 MB) -- bartowski deposu.
#      NEDEN BU MODEL: uygulamanın gerçek modeli (Qwen3.5-2B, 1,28 GB) CI için
#      çok büyük. SmolLM2 küçük, Q4_K_M (üretimdekiyle aynı kuantizasyon
#      ailesi) ve ChatML şablonu kullanıyor -- `LlamaTextGenerator.chatML`
#      sarmalayıcısı ona da anlamlı geliyor. Amaç özet KALİTESİ değil; llama
#      adaptörünün (yükleme, dilimli decode, GBNF gramer) hiç koşmamış C
#      sınırını gerçekten koşturmak.
#
# Kullanım:
#   python3 Tools/fetch-smoke-models.py <hedef-klasor>
#
# Sonuç yerleşimi (test dosyası bu adları bekliyor):
#   <hedef>/openai_whisper-tiny/...                 (Core ML klasörü)
#   <hedef>/SmolLM2-135M-Instruct-Q4_K_M.gguf
#
# BÜTÜNLÜK: her iki depo da bir COMMIT'e sabitlendi (dal adına değil), yani
# aynı URL her zaman aynı baytları veriyor. Her dosya indirildikten sonra
# Hugging Face ağaç API'sinin bildirdiği özetle karşılaştırılıyor:
#   - LFS dosyaları (ağırlıklar): sha256 == lfs.oid
#   - küçük dosyalar (json, mil): git blob sha1 == oid
# GGUF'un sha256'sı ve boyutu ayrıca aşağıda sabit; Whisper klasörünün dosya
# sayısı ve toplam boyutu da sabit, böylece ağaç listesi beklenenden farklı
# gelirse (dosya eksik/fazla) betik durur.
#
# Değerlerin kaynağı (okunduğu tarih: 2026-12-01):
#   GET https://huggingface.co/api/models/argmaxinc/whisperkit-coreml/revision/main
#   GET https://huggingface.co/api/models/argmaxinc/whisperkit-coreml/tree/<sha>/openai_whisper-tiny?recursive=true
#   GET https://huggingface.co/api/models/bartowski/SmolLM2-135M-Instruct-GGUF/revision/main
#   GET https://huggingface.co/api/models/bartowski/SmolLM2-135M-Instruct-GGUF/tree/<sha>
#
# Yalnız standart kütüphane: runner'da pip / sanal ortam kurmaya gerek yok.
# Zaten doğru özetli bir dosya varsa yeniden indirilmiyor.
#
import hashlib
import json
import os
import sys
import time
import urllib.parse
import urllib.request

HF = "https://huggingface.co"

WHISPER_REPO = "argmaxinc/whisperkit-coreml"
WHISPER_REVISION = "0f63a7800b00dd0226abd051b906c246e1907482"
# `WhisperKitEngine.Variant.tiny.rawValue` ile AYNI olmak zorunda.
WHISPER_FOLDER = "openai_whisper-tiny"
WHISPER_FILE_COUNT = 19
WHISPER_TOTAL_BYTES = 76635397

GGUF_REPO = "bartowski/SmolLM2-135M-Instruct-GGUF"
GGUF_REVISION = "09816acd5d99df7be770d85ea30822623dab342c"
GGUF_FILE = "SmolLM2-135M-Instruct-Q4_K_M.gguf"
GGUF_BYTES = 105454432
GGUF_SHA256 = "2e8040ceae7815abe0dcb3540b9995eaa1fa0d2ca9e797d0a635ae4433c68c2d"

ATTEMPTS = 3
CHUNK = 1 << 20


def fail(message):
    print("HATA: " + message, file=sys.stderr)
    sys.exit(1)


def resolve_url(repo, revision, path):
    return "%s/%s/resolve/%s/%s" % (HF, repo, revision, urllib.parse.quote(path))


def fetch_json(url):
    last = None
    for attempt in range(1, ATTEMPTS + 1):
        try:
            with urllib.request.urlopen(url, timeout=60) as response:
                return json.load(response)
        except Exception as error:  # ağ hatası: yeniden dene
            last = error
            print("  deneme %d/%d basarisiz: %s" % (attempt, ATTEMPTS, error))
            time.sleep(2 * attempt)
    fail("%s okunamadi: %s" % (url, last))


def digests_of(path, size):
    """Dosyanın (sha256, git-blob-sha1) özetleri.

    git blob özeti "blob <boyut>\\0" önekiyle hesaplanıyor; Hugging Face'in
    LFS dışı dosyalar için verdiği `oid` bu.
    """
    sha256 = hashlib.sha256()
    sha1 = hashlib.sha1()
    sha1.update(b"blob %d\0" % size)
    with open(path, "rb") as handle:
        while True:
            block = handle.read(CHUNK)
            if not block:
                break
            sha256.update(block)
            sha1.update(block)
    return sha256.hexdigest(), sha1.hexdigest()


def matches(path, size, sha256=None, git_sha1=None):
    if not os.path.isfile(path) or os.path.getsize(path) != size:
        return False
    actual256, actual1 = digests_of(path, size)
    if sha256 is not None and actual256 != sha256:
        return False
    if git_sha1 is not None and actual1 != git_sha1:
        return False
    return True


def download(url, destination, size, sha256=None, git_sha1=None):
    if matches(destination, size, sha256, git_sha1):
        print("  zaten var: %s" % destination)
        return

    os.makedirs(os.path.dirname(destination), exist_ok=True)
    partial = destination + ".part"
    last = None
    for attempt in range(1, ATTEMPTS + 1):
        try:
            with urllib.request.urlopen(url, timeout=120) as response, open(partial, "wb") as out:
                while True:
                    block = response.read(CHUNK)
                    if not block:
                        break
                    out.write(block)
            break
        except Exception as error:
            last = error
            print("  deneme %d/%d basarisiz: %s" % (attempt, ATTEMPTS, error))
            time.sleep(2 * attempt)
    else:
        fail("%s indirilemedi: %s" % (url, last))

    # Özet tutmazsa dosya hedef adına HİÇ taşınmıyor: yarım ya da değişmiş
    # bir model testte "çıkarım başarısız" diye görünür ve asıl sebep
    # (bozuk indirme) gizlenirdi.
    if not matches(partial, size, sha256, git_sha1):
        got = os.path.getsize(partial) if os.path.isfile(partial) else -1
        os.remove(partial)
        fail("%s ozeti/boyutu tutmuyor (beklenen %d bayt, gelen %d)" % (url, size, got))
    os.replace(partial, destination)
    print("  dogrulandi: %s (%d bayt)" % (destination, size))


def fetch_whisper(target):
    print("WhisperKit tiny (%s @ %s)" % (WHISPER_REPO, WHISPER_REVISION[:12]))
    listing_url = "%s/api/models/%s/tree/%s/%s?recursive=true" % (
        HF, WHISPER_REPO, WHISPER_REVISION, urllib.parse.quote(WHISPER_FOLDER))
    entries = fetch_json(listing_url)
    files = [entry for entry in entries if entry.get("type") == "file"]

    total = sum(entry["size"] for entry in files)
    if len(files) != WHISPER_FILE_COUNT or total != WHISPER_TOTAL_BYTES:
        fail("Whisper klasoru beklenenden farkli: %d dosya / %d bayt (beklenen %d / %d)"
             % (len(files), total, WHISPER_FILE_COUNT, WHISPER_TOTAL_BYTES))

    for entry in files:
        path = entry["path"]
        # Ağaç API'si yolu deponun köküne göre veriyor ("openai_whisper-tiny/...").
        # Klasörün dışına yazılmasın: ".." ya da mutlak yol kabul edilmiyor.
        if not path.startswith(WHISPER_FOLDER + "/") or ".." in path.split("/"):
            fail("beklenmeyen yol: %s" % path)
        lfs = entry.get("lfs")
        download(
            resolve_url(WHISPER_REPO, WHISPER_REVISION, path),
            os.path.join(target, *path.split("/")),
            entry["size"],
            sha256=lfs["oid"] if lfs else None,
            git_sha1=None if lfs else entry["oid"],
        )


def fetch_gguf(target):
    print("GGUF (%s @ %s)" % (GGUF_REPO, GGUF_REVISION[:12]))
    download(
        resolve_url(GGUF_REPO, GGUF_REVISION, GGUF_FILE),
        os.path.join(target, GGUF_FILE),
        GGUF_BYTES,
        sha256=GGUF_SHA256,
    )


def main():
    if len(sys.argv) != 2:
        fail("kullanim: python3 Tools/fetch-smoke-models.py <hedef-klasor>")
    target = os.path.abspath(sys.argv[1])
    os.makedirs(target, exist_ok=True)
    fetch_whisper(target)
    fetch_gguf(target)
    print("Tamam: %s" % target)


if __name__ == "__main__":
    main()
