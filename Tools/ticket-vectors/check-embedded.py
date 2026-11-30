#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Swift testine gömülü bilet vektörleri `vectors.json` ile BİREBİR aynı mı?

NEDEN VAR: Test, JSON'u kaynak ağacından okuyamıyor (simülatörde koşan test
paketi depo dizinini görmüyor) ve dosyayı pakete kaynak olarak eklemek proje
yapılandırmasını değiştirmek demekti. Bu yüzden vektörler
`AuraVoiceTests/KotaBiletVektorTests.swift` içinde ham dizgi olarak da duruyor.
İki kopya ayrışırsa sunucunun kullandığı dosya ile uygulamanın sınadığı baytlar
farklılaşır ve vektörlerin bütün anlamı kaybolur. Bu betik o ayrışmayı
derlemeden önce, iki saniyede yakalıyor.

Ayrıca `vectors.json`un üreticinin (`generate.py`) çıktısıyla aynı olduğunu da
denetliyor: elle düzenlenmiş bir imza ya da gövde burada kırmızıya döner.

Kullanım:
    python3 Tools/ticket-vectors/check-embedded.py
Çıkış kodu: 0 = aynı, 1 = ayrışmış.
"""

import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
JSON_PATH = os.path.join(HERE, "vectors.json")
SWIFT_PATH = os.path.join(ROOT, "AuraVoiceTests", "KotaBiletVektorTests.swift")

OPEN = 'let ticketVectorsJSON = #"""'
CLOSE = '"""#'


def embedded_json(swift_text):
    lines = swift_text.split("\n")
    start = None
    for index, line in enumerate(lines):
        if line.rstrip().endswith(OPEN):
            start = index + 1
            break
    if start is None:
        raise SystemExit("Gömülü JSON başlangıcı bulunamadı: " + OPEN)
    for end in range(start, len(lines)):
        if lines[end].strip() == CLOSE:
            # Kapanış sütun 0'da olmalı: değilse Swift o kadar girintiyi her
            # satırdan siler ve karşılaştırdığımız metin derlenen metin olmaz.
            if lines[end] != CLOSE:
                raise SystemExit("Kapanış ayracı sütun 0'da değil.")
            return "\n".join(lines[start:end]) + "\n"
    raise SystemExit("Gömülü JSON kapanışı bulunamadı: " + CLOSE)


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read().replace("\r\n", "\n")


def main():
    failures = 0

    file_text = read(JSON_PATH)
    swift_text = embedded_json(read(SWIFT_PATH))
    if file_text != swift_text:
        failures += 1
        print("HATA: KotaBiletVektorTests.swift içindeki gömülü JSON vectors.json ile aynı değil.")
        for number, (a, b) in enumerate(zip(file_text.split("\n"), swift_text.split("\n")), 1):
            if a != b:
                print("  ilk fark, satır %d:\n    dosya: %s\n    test : %s" % (number, a, b))
                break
        else:
            print("  satır sayıları farklı.")
    else:
        print("Gömülü JSON vectors.json ile aynı.")

    generator = os.path.join(HERE, "generate.py")
    result = subprocess.run([sys.executable, generator, "--check"])
    if result.returncode != 0:
        failures += 1

    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
