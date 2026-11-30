#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Dakika bileti (aura.ticket.v2) için ÇAPRAZ DİL test vektörlerini üretir.

NEDEN VAR: Bileti sunucu imzalıyor, uygulama doğruluyor. İki taraf farklı
dillerde yazılacak ve kanonik gövdedeki tek bir bayt farkı (ondalık ayraç,
alan sırası, yuvarlama) her bileti "imza geçersiz" yapar — üstelik ancak
gerçek bir sunucu gelince görülür. Bu vektörler o farkı BUGÜN yakalamak için:
sunucu testi aynı gövdeyi üretip aynı imzayı doğrulamalı, uygulama testi
(`KotaBiletVektorTests.swift`) aynı dosyayı `TicketVerifier` ile doğruluyor.

ANAHTAR YALNIZCA TEST İÇİNDİR. Tohum herkesin görebileceği bir metinden
türetiliyor; üretimde (`AuraTicketPublicKey`) ASLA kullanılmamalı.

İMZA: RFC 8032 Ed25519, saf Python başvuru uygulaması — hiçbir bağımlılık
gerektirmiyor, sunucuyu yazacak kişi her ortamda koşturabilir. Ed25519 imzası
RFC 8032'de BELİRLENİMCİ; aynı anahtar + aynı gövde her dilde aynı 64 baytı
verir. (Apple CryptoKit kendi imzalarına rastgelelik katıyor; onun ürettiği
imza baytları farklı olabilir ama bu vektörleri doğrular — test de bunu
sınıyor.) `cryptography` paketi kuruluysa her imza onunla da çapraz
doğrulanıyor.

Kullanım:
    python3 Tools/ticket-vectors/generate.py            # vectors.json'u yazar
    python3 Tools/ticket-vectors/generate.py --check    # dosya güncel mi
"""

import argparse
import base64
import hashlib
import json
import math
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "vectors.json")

# --- RFC 8032 Ed25519 (başvuru uygulaması, bölüm 6) -------------------------

P = 2**255 - 19
L = 2**252 + 27742317777372353535851937790883648493


def _inv(x):
    return pow(x, P - 2, P)


D = -121665 * _inv(121666) % P
SQRT_M1 = pow(2, (P - 1) // 4, P)


def _sha512(data):
    return hashlib.sha512(data).digest()


def _sha512_modq(data):
    return int.from_bytes(_sha512(data), "little") % L


def _add(p1, p2):
    a = (p1[1] - p1[0]) * (p2[1] - p2[0]) % P
    b = (p1[1] + p1[0]) * (p2[1] + p2[0]) % P
    c = 2 * p1[3] * p2[3] * D % P
    d = 2 * p1[2] * p2[2] % P
    e, f, g, h = b - a, d - c, d + c, b + a
    return (e * f % P, g * h % P, f * g % P, e * h % P)


def _mul(s, point):
    q = (0, 1, 1, 0)
    while s > 0:
        if s & 1:
            q = _add(q, point)
        point = _add(point, point)
        s >>= 1
    return q


def _equal(p1, p2):
    if (p1[0] * p2[2] - p2[0] * p1[2]) % P != 0:
        return False
    return (p1[1] * p2[2] - p2[1] * p1[2]) % P == 0


def _recover_x(y, sign):
    if y >= P:
        return None
    x2 = (y * y - 1) * _inv(D * y * y + 1)
    if x2 == 0:
        return None if sign else 0
    x = pow(x2, (P + 3) // 8, P)
    if (x * x - x2) % P != 0:
        x = x * SQRT_M1 % P
    if (x * x - x2) % P != 0:
        return None
    if (x & 1) != sign:
        x = P - x
    return x


_GY = 4 * _inv(5) % P
_GX = _recover_x(_GY, 0)
G = (_GX, _GY, 1, _GX * _GY % P)


def _compress(point):
    zinv = _inv(point[2])
    x = point[0] * zinv % P
    y = point[1] * zinv % P
    return int.to_bytes(y | ((x & 1) << 255), 32, "little")


def _decompress(data):
    if len(data) != 32:
        return None
    y = int.from_bytes(data, "little")
    sign = y >> 255
    y &= (1 << 255) - 1
    x = _recover_x(y, sign)
    if x is None:
        return None
    return (x, y, 1, x * y % P)


def _expand(secret):
    h = _sha512(secret)
    a = int.from_bytes(h[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    return a, h[32:]


def public_key(secret):
    a, _ = _expand(secret)
    return _compress(_mul(a, G))


def sign(secret, message):
    a, prefix = _expand(secret)
    pub = _compress(_mul(a, G))
    r = _sha512_modq(prefix + message)
    r_enc = _compress(_mul(r, G))
    h = _sha512_modq(r_enc + pub + message)
    s = (r + h * a) % L
    return r_enc + int.to_bytes(s, 32, "little")


def verify(pub, message, signature):
    if len(pub) != 32 or len(signature) != 64:
        return False
    a_point = _decompress(pub)
    r_point = _decompress(signature[:32])
    if a_point is None or r_point is None:
        return False
    s = int.from_bytes(signature[32:], "little")
    if s >= L:
        return False
    h = _sha512_modq(signature[:32] + pub + message)
    return _equal(_mul(s, G), _add(r_point, _mul(h, a_point)))


def _self_test():
    """RFC 8032 §7.1 TEST 1 — uygulamanın kendisi doğru mu."""
    secret = bytes.fromhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
    expected_pub = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
    expected_sig = (
        "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155"
        "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
    )
    assert public_key(secret).hex() == expected_pub, "RFC 8032 açık anahtar tutmadı"
    assert sign(secret, b"").hex() == expected_sig, "RFC 8032 imza tutmadı"
    assert verify(public_key(secret), b"", bytes.fromhex(expected_sig))


# --- Bilet ------------------------------------------------------------------

VERSION = "aura.ticket.v2"

# TEST ANAHTARI. Tohum, açık bir metnin SHA-256 özeti: herkes yeniden üretebilir,
# yani hiçbir gizliliği yok — tam da istenen bu.
TEST_SEED_TEXT = "AuraVoice aura.ticket.v2 TEST VECTOR KEY - NOT FOR PRODUCTION"
TEST_SEED = hashlib.sha256(TEST_SEED_TEXT.encode("utf-8")).digest()

# Sabit zamanlar (UTC, epoch'tan beri ms).
ISSUED_2026_01_01 = 1767225600000
EXPIRES_2026_02_01 = 1769904000000
EXPIRES_2026_01_08 = 1767830400000
VERIFY_NOW_2026_01_15 = 1768435200000


def milli_minutes(minutes):
    """Swift: Int64((minutes * 1000).rounded()) — `rounded()` sıfırdan uzağa yuvarlar."""
    scaled = minutes * 1000
    # Python'un round()'u bankacı yuvarlaması yapıyor (2.5 -> 2); Swift'in
    # `rounded()`ı ise .5'i sıfırdan uzağa yuvarlıyor (2.5 -> 3).
    magnitude = math.floor(abs(scaled) + 0.5)
    return int(magnitude) if scaled >= 0 else -int(magnitude)


def canonical(ticket):
    return "|".join([
        VERSION,
        ticket["id"],
        ticket["subject"],
        ticket["plan"],
        ticket["lane"],
        str(milli_minutes(ticket["minutes"])),
        str(ticket["issuedAtMs"]),
        str(ticket["expiresAtMs"]),
    ])


def _ticket(id_, subject, lane, minutes, issued, expires, plan="pro"):
    # Alan sırası `MinuteTicket.encode(to:)` ile aynı; JSON'da sıra anlamsız
    # ama dosyayı okuyan insan için tutarlı olsun.
    return {
        "id": id_,
        "subject": subject,
        "plan": plan,
        "lane": lane,
        "minutes": minutes,
        "issuedAtMs": issued,
        "expiresAtMs": expires,
    }


def build():
    _self_test()
    pub = public_key(TEST_SEED)

    def signed(ticket, signed_over=None):
        body = canonical(signed_over or ticket)
        signature = sign(TEST_SEED, body.encode("utf-8"))
        assert verify(pub, body.encode("utf-8"), signature)
        return {"ticket": ticket, "signature": base64.b64encode(signature).decode("ascii")}, body

    vectors = []

    t = _ticket("vec-0001", "test-device-A", "offline", 45, ISSUED_2026_01_01, EXPIRES_2026_02_01)
    st, _ = signed(t)
    vectors.append({
        "name": "gecerli",
        "description": "Geçerli bilet: doğru cihaz, süresi dolmamış.",
        "signedTicket": st,
        "canonicalPayload": canonical(t),
        "verifySubject": "test-device-A",
        "verifyNowMs": VERIFY_NOW_2026_01_15,
        "expected": "valid",
    })

    t = _ticket("vec-0002", "*", "online", 12.5, ISSUED_2026_01_01, EXPIRES_2026_02_01, plan="dev")
    st, _ = signed(t)
    vectors.append({
        "name": "gecerli-joker-kesirli",
        "description": "Geçerli bilet: '*' konusu (yalnızca geliştirme) ve kesirli dakika (12.5 -> 12500).",
        "signedTicket": st,
        "canonicalPayload": canonical(t),
        "verifySubject": "test-device-A",
        "verifyNowMs": VERIFY_NOW_2026_01_15,
        "expected": "valid",
    })

    t = _ticket("vec-0003", "test-device-A", "offline", 30, ISSUED_2026_01_01, EXPIRES_2026_01_08)
    st, _ = signed(t)
    vectors.append({
        "name": "suresi-dolmus",
        "description": "İmza geçerli ama doğrulama anında (2026-01-15) süresi dolmuş (2026-01-08).",
        "signedTicket": st,
        "canonicalPayload": canonical(t),
        "verifySubject": "test-device-A",
        "verifyNowMs": VERIFY_NOW_2026_01_15,
        "expected": "expired",
    })

    t = _ticket("vec-0004", "test-device-B", "offline", 45, ISSUED_2026_01_01, EXPIRES_2026_02_01)
    st, _ = signed(t)
    vectors.append({
        "name": "yanlis-cihaz",
        "description": "İmza geçerli ama bilet test-device-B için; doğrulayan test-device-A.",
        "signedTicket": st,
        "canonicalPayload": canonical(t),
        "verifySubject": "test-device-A",
        "verifyNowMs": VERIFY_NOW_2026_01_15,
        "expected": "wrongDevice",
    })

    original = _ticket("vec-0005", "test-device-A", "online", 30, ISSUED_2026_01_01, EXPIRES_2026_02_01)
    tampered = dict(original, lane="offline")
    st, signed_body = signed(tampered, signed_over=original)
    assert not verify(pub, canonical(tampered).encode("utf-8"), base64.b64decode(st["signature"]))
    vectors.append({
        "name": "kurcalanmis-lane",
        "description": "Sunucu 'online' için imzaladı; metinde lane 'offline'a çevrildi, imza aynı bırakıldı.",
        "signedTicket": st,
        "canonicalPayload": canonical(tampered),
        "originallySignedPayload": signed_body,
        "verifySubject": "test-device-A",
        "verifyNowMs": VERIFY_NOW_2026_01_15,
        "expected": "invalidSignature",
    })

    _cross_check(pub, vectors)

    return {
        "format": "aura.ticket.v2 test vectors 1",
        "warning": "TEST ANAHTARI - URETIMDE ASLA KULLANILMAZ. Tohum herkese acik bir metinden turetildi.",
        "testKey": {
            "seedText": TEST_SEED_TEXT,
            "seedDerivation": "SHA-256(UTF-8(seedText)) = 32 baytlik Ed25519 tohumu (RFC 8032 gizli anahtar)",
            "seedBase64": base64.b64encode(TEST_SEED).decode("ascii"),
            "publicKeyBase64": base64.b64encode(pub).decode("ascii"),
        },
        "vectors": vectors,
    }


def _cross_check(pub, vectors):
    """`cryptography` kuruluysa imzaları bağımsız bir uygulamayla da doğrula."""
    try:
        from cryptography.hazmat.primitives.asymmetric.ed25519 import (
            Ed25519PrivateKey, Ed25519PublicKey,
        )
        from cryptography.exceptions import InvalidSignature
        from cryptography.hazmat.primitives import serialization
    except ImportError:
        print("Not: 'cryptography' yok; çapraz doğrulama atlandı.", file=sys.stderr)
        return

    key = Ed25519PrivateKey.from_private_bytes(TEST_SEED)
    raw_pub = key.public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw
    )
    assert raw_pub == pub, "cryptography farklı açık anahtar üretti"
    verifier = Ed25519PublicKey.from_public_bytes(pub)
    for vector in vectors:
        sig = base64.b64decode(vector["signedTicket"]["signature"])
        body = vector["canonicalPayload"].encode("utf-8")
        expect_ok = vector["expected"] != "invalidSignature"
        try:
            verifier.verify(sig, body)
            ok = True
        except InvalidSignature:
            ok = False
        assert ok == expect_ok, "cryptography uyuşmadı: " + vector["name"]
        if expect_ok:
            # Ed25519 belirlenimci: bağımsız uygulama aynı baytları üretmeli.
            assert key.sign(body) == sig, "imza baytları uyuşmadı: " + vector["name"]


def render(data):
    return json.dumps(data, ensure_ascii=False, indent=2) + "\n"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true", help="dosya güncel değilse 1 ile çık")
    args = parser.parse_args()

    text = render(build())
    if args.check:
        with open(OUT, encoding="utf-8") as handle:
            current = handle.read().replace("\r\n", "\n")
        if current != text:
            print("vectors.json üreticinin çıktısıyla aynı değil.", file=sys.stderr)
            return 1
        print("vectors.json güncel.")
        return 0

    with open(OUT, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)
    print("yazıldı: " + OUT)
    return 0


if __name__ == "__main__":
    sys.exit(main())
