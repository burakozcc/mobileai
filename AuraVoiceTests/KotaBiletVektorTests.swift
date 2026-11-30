//
//  KotaBiletVektorTests.swift
//  AuraVoiceTests
//
//  Sunucu ile uygulama arasındaki ÇAPRAZ DİL bilet vektörleri.
//
//  NEDEN VAR: Bileti sunucu (başka bir dilde) imzalayacak, uygulama
//  doğrulayacak. Kanonik gövdede tek bir bayt farkı (ondalık ayraç, alan
//  sırası, yuvarlama) her bileti "imza geçersiz" yapar ve bu ancak gerçek
//  sunucu gelince görülürdü. Vektörler RFC 8032 Ed25519 ile CryptoKit DIŞINDA
//  (Tools/ticket-vectors/generate.py, saf Python) üretildi; burada
//  `TicketVerifier` ile doğrulanıyor. Sunucunun testi de aynı dosyayı
//  (Tools/ticket-vectors/vectors.json) kullanmalı. Kurallar ve örnekler:
//  KOTA-TEST-VEKTORLERI.md.
//
//  ANAHTAR YALNIZCA TEST İÇİNDİR. Tohum herkese açık bir metinden türetildi;
//  üretimde (`AuraTicketPublicKey`) ASLA kullanılmamalı.
//
//  NEDEN GÖMÜLÜ: simülatörde koşan test paketi depo dizinini göremiyor. JSON
//  aşağıda ham dizgi olarak da duruyor ve Tools/ticket-vectors/check-embedded.py
//  iki kopyanın BİREBİR aynı olduğunu denetliyor — dosya ile kod ayrışamasın.
//  Vektör eklenecekse: generate.py'yi düzenle, koştur, çıkan vectors.json'u
//  aşağıya olduğu gibi yapıştır, bu dosyadaki elle yazılı beklentileri güncelle.
//

import Testing
import Foundation
import CryptoKit
@testable import AuraVoice

// MARK: - Dosya biçimi

private struct TicketVectorFile: Decodable {

    struct TestKey: Decodable {
        let seedBase64: String
        let publicKeyBase64: String
    }

    struct Vector: Decodable {
        let name: String
        let signedTicket: SignedTicket
        let canonicalPayload: String
        let verifySubject: String
        let verifyNowMs: Int64
        let expected: String
    }

    let format: String
    let testKey: TestKey
    let vectors: [Vector]
}

private func loadVectorFile() throws -> TicketVectorFile {
    try JSONDecoder().decode(TicketVectorFile.self, from: Data(ticketVectorsJSON.utf8))
}

private func loadVector(_ name: String) throws -> TicketVectorFile.Vector {
    let file = try loadVectorFile()
    return try #require(file.vectors.first(where: { $0.name == name }))
}

private func fileVerifier() throws -> TicketVerifier {
    try TicketVerifier(base64PublicKey: loadVectorFile().testKey.publicKeyBase64)
}

/// Doğrulamanın sonucunu vektör dosyasındaki adlarla ifade eder.
private func verificationOutcome(_ vector: TicketVectorFile.Vector, verifier: TicketVerifier) -> String {
    do {
        _ = try verifier.verify(
            vector.signedTicket,
            subject: vector.verifySubject,
            now: MinuteTicket.date(fromMillis: vector.verifyNowMs)
        )
        return "valid"
    } catch let error as TicketError {
        switch error {
        case .invalidSignature: return "invalidSignature"
        case .wrongDevice: return "wrongDevice"
        case .expired: return "expired"
        default: return "ticketError(\(error))"
        }
    } catch {
        return "other(\(error))"
    }
}

// MARK: - Testler

@Suite("Çapraz dil bilet vektörleri")
struct KotaBiletVektorTests {

    @Test("Dosya beklenen vektörleri beklenen sırada taşıyor")
    func fileListsExpectedVectors() throws {
        let file = try loadVectorFile()
        #expect(file.format == "aura.ticket.v2 test vectors 1")
        // Yeni bir vektör eklenince bu liste ve aşağıdaki tekil testler
        // güncellenmeli; sessizce sınanmayan bir vektör kalmasın.
        #expect(file.vectors.map(\.name) == [
            "gecerli",
            "gecerli-joker-kesirli",
            "suresi-dolmus",
            "yanlis-cihaz",
            "kurcalanmis-lane"
        ])
    }

    @Test("Test tohumundan TicketSigner aynı açık anahtarı üretir")
    func signerFromSeedMatchesPublicKey() throws {
        let file = try loadVectorFile()
        let seed = try #require(Data(base64Encoded: file.testKey.seedBase64))
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let signer = TicketSigner(privateKey: privateKey)

        #expect(signer.publicKeyBase64 == "c0rVIglaKv/5hgTfdgccIVQai6fIeLgn+Cuq1Gd/QOI=")
        #expect(file.testKey.publicKeyBase64 == "c0rVIglaKv/5hgTfdgccIVQai6fIeLgn+Cuq1Gd/QOI=")
    }

    @Test("Uygulamanın kanonik gövdesi dosyadakiyle bayt bayt aynı")
    func canonicalPayloadMatchesFile() throws {
        let file = try loadVectorFile()
        for vector in file.vectors {
            let produced = String(decoding: vector.signedTicket.ticket.canonicalPayload, as: UTF8.self)
            #expect(produced == vector.canonicalPayload, "vektör: \(vector.name)")
        }
    }

    @Test("Geçerli vektör doğrulanır")
    func validVectorVerifies() throws {
        let vector = try loadVector("gecerli")
        #expect(vector.canonicalPayload
            == "aura.ticket.v2|vec-0001|test-device-A|pro|offline|45000|1767225600000|1769904000000")

        let ticket = try fileVerifier().verify(
            vector.signedTicket,
            subject: "test-device-A",
            now: Date(timeIntervalSince1970: 1_768_435_200) // 2026-01-15T00:00:00Z
        )
        #expect(ticket.id == "vec-0001")
        #expect(ticket.lane == .offline)
        #expect(ticket.minutes == 45)
    }

    @Test("Joker konulu, kesirli dakikalı vektör doğrulanır")
    func wildcardFractionalVectorVerifies() throws {
        let vector = try loadVector("gecerli-joker-kesirli")
        // 12,5 dakika -> 12500 binde dakika: ondalık ayraç gövdeye hiç girmiyor.
        #expect(vector.canonicalPayload
            == "aura.ticket.v2|vec-0002|*|dev|online|12500|1767225600000|1769904000000")

        let ticket = try fileVerifier().verify(
            vector.signedTicket,
            subject: "test-device-A",
            now: Date(timeIntervalSince1970: 1_768_435_200)
        )
        #expect(ticket.lane == .online)
        #expect(ticket.minutes == 12.5)
    }

    @Test("Süresi dolmuş vektör reddedilir")
    func expiredVectorRejected() throws {
        let vector = try loadVector("suresi-dolmus")
        let verifier = try fileVerifier()

        // Bitiş 2026-01-08T00:00:00Z, doğrulama anı 2026-01-15.
        #expect(throws: TicketError.expired(at: Date(timeIntervalSince1970: 1_767_830_400))) {
            try verifier.verify(
                vector.signedTicket,
                subject: "test-device-A",
                now: Date(timeIntervalSince1970: 1_768_435_200)
            )
        }
    }

    @Test("Başka cihaza düzenlenmiş vektör reddedilir")
    func wrongDeviceVectorRejected() throws {
        let vector = try loadVector("yanlis-cihaz")
        let verifier = try fileVerifier()

        #expect(throws: TicketError.wrongDevice) {
            try verifier.verify(
                vector.signedTicket,
                subject: "test-device-A",
                now: Date(timeIntervalSince1970: 1_768_435_200)
            )
        }
    }

    @Test("Lane'i kurcalanmış vektörün imzası tutmaz")
    func tamperedLaneVectorRejected() throws {
        let vector = try loadVector("kurcalanmis-lane")
        let verifier = try fileVerifier()

        // Sunucu bulut dakikası imzaladı; metinde havuz cihaz içine çevrildi.
        #expect(vector.signedTicket.ticket.lane == .offline)
        #expect(throws: TicketError.invalidSignature) {
            try verifier.verify(
                vector.signedTicket,
                subject: "test-device-A",
                now: Date(timeIntervalSince1970: 1_768_435_200)
            )
        }
    }

    @Test("Her vektörün dosyadaki beklentisi doğrulayıcının sonucuyla aynı")
    func everyVectorMatchesItsExpectation() throws {
        let file = try loadVectorFile()
        let verifier = try fileVerifier()
        for vector in file.vectors {
            #expect(verificationOutcome(vector, verifier: verifier) == vector.expected, "vektör: \(vector.name)")
        }
    }

    @Test("TicketSigner'ın test anahtarıyla imzaladığı bilet de doğrulanır")
    func cryptoKitSignatureVerifiesWithFileKey() throws {
        // CryptoKit imzaya rastgelelik katabildiği için imza BAYTLARI
        // dosyadakinden farklı olabilir; sınanan şey, aynı anahtar ve aynı
        // gövdeyle üretilen imzanın dosyanın açık anahtarıyla geçmesi.
        let file = try loadVectorFile()
        let seed = try #require(Data(base64Encoded: file.testKey.seedBase64))
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let signer = TicketSigner(privateKey: privateKey)
        let vector = try loadVector("gecerli")

        let resigned = try signer.sign(vector.signedTicket.ticket)
        let ticket = try fileVerifier().verify(
            resigned,
            subject: "test-device-A",
            now: Date(timeIntervalSince1970: 1_768_435_200)
        )
        #expect(ticket.id == "vec-0001")
    }
}

// MARK: - Gömülü vektörler

// Tools/ticket-vectors/vectors.json'un BİREBİR kopyası (check-embedded.py
// denetliyor). Elle düzenleme: generate.py'yi koştur ve çıktıyı yapıştır.
// Kapanış ayracı sütun 0'da kalmalı; girintilenirse Swift o girintiyi her
// satırdan siler ve denetim bunu ayrışma sayar.
private let ticketVectorsJSON = #"""
{
  "format": "aura.ticket.v2 test vectors 1",
  "warning": "TEST ANAHTARI - URETIMDE ASLA KULLANILMAZ. Tohum herkese acik bir metinden turetildi.",
  "testKey": {
    "seedText": "AuraVoice aura.ticket.v2 TEST VECTOR KEY - NOT FOR PRODUCTION",
    "seedDerivation": "SHA-256(UTF-8(seedText)) = 32 baytlik Ed25519 tohumu (RFC 8032 gizli anahtar)",
    "seedBase64": "4BmmmJy4hyJrIesL91uQWD8F5BijISuFwvUmbRlYs0Q=",
    "publicKeyBase64": "c0rVIglaKv/5hgTfdgccIVQai6fIeLgn+Cuq1Gd/QOI="
  },
  "vectors": [
    {
      "name": "gecerli",
      "description": "Geçerli bilet: doğru cihaz, süresi dolmamış.",
      "signedTicket": {
        "ticket": {
          "id": "vec-0001",
          "subject": "test-device-A",
          "plan": "pro",
          "lane": "offline",
          "minutes": 45,
          "issuedAtMs": 1767225600000,
          "expiresAtMs": 1769904000000
        },
        "signature": "SI6dC1q3Fjv6HDqFiChdEgDPrKiCieioKcW+hRCZDe4noYYSZScVRyDKOmq4xv4zaQB4vL8ooBoJGn6hPsD9Dg=="
      },
      "canonicalPayload": "aura.ticket.v2|vec-0001|test-device-A|pro|offline|45000|1767225600000|1769904000000",
      "verifySubject": "test-device-A",
      "verifyNowMs": 1768435200000,
      "expected": "valid"
    },
    {
      "name": "gecerli-joker-kesirli",
      "description": "Geçerli bilet: '*' konusu (yalnızca geliştirme) ve kesirli dakika (12.5 -> 12500).",
      "signedTicket": {
        "ticket": {
          "id": "vec-0002",
          "subject": "*",
          "plan": "dev",
          "lane": "online",
          "minutes": 12.5,
          "issuedAtMs": 1767225600000,
          "expiresAtMs": 1769904000000
        },
        "signature": "0gKnU/wWFm0Qj1EKa43uJX61/eH3hynNnKPpPfOMSca80hqKfH5wWu1WHmXLE6zhm5kIy1ilZPe+TfTR+CeSDg=="
      },
      "canonicalPayload": "aura.ticket.v2|vec-0002|*|dev|online|12500|1767225600000|1769904000000",
      "verifySubject": "test-device-A",
      "verifyNowMs": 1768435200000,
      "expected": "valid"
    },
    {
      "name": "suresi-dolmus",
      "description": "İmza geçerli ama doğrulama anında (2026-01-15) süresi dolmuş (2026-01-08).",
      "signedTicket": {
        "ticket": {
          "id": "vec-0003",
          "subject": "test-device-A",
          "plan": "pro",
          "lane": "offline",
          "minutes": 30,
          "issuedAtMs": 1767225600000,
          "expiresAtMs": 1767830400000
        },
        "signature": "c/WcJQBko1vzixKddbSX8MqZg8f5+aWc+g03Ps0vl1dlIIU3Ior0pDqRIP2ifCZh5yZUGB+BTUaYnNnwEwC8DA=="
      },
      "canonicalPayload": "aura.ticket.v2|vec-0003|test-device-A|pro|offline|30000|1767225600000|1767830400000",
      "verifySubject": "test-device-A",
      "verifyNowMs": 1768435200000,
      "expected": "expired"
    },
    {
      "name": "yanlis-cihaz",
      "description": "İmza geçerli ama bilet test-device-B için; doğrulayan test-device-A.",
      "signedTicket": {
        "ticket": {
          "id": "vec-0004",
          "subject": "test-device-B",
          "plan": "pro",
          "lane": "offline",
          "minutes": 45,
          "issuedAtMs": 1767225600000,
          "expiresAtMs": 1769904000000
        },
        "signature": "pmIJKN5Xl7JWOpcoeeIakZNxJwkQH+U+b3WiSE4h8ruxqfldDUq46bXHfDZvqO1XJBIhRsvKZTGQzmJCRnesBA=="
      },
      "canonicalPayload": "aura.ticket.v2|vec-0004|test-device-B|pro|offline|45000|1767225600000|1769904000000",
      "verifySubject": "test-device-A",
      "verifyNowMs": 1768435200000,
      "expected": "wrongDevice"
    },
    {
      "name": "kurcalanmis-lane",
      "description": "Sunucu 'online' için imzaladı; metinde lane 'offline'a çevrildi, imza aynı bırakıldı.",
      "signedTicket": {
        "ticket": {
          "id": "vec-0005",
          "subject": "test-device-A",
          "plan": "pro",
          "lane": "offline",
          "minutes": 30,
          "issuedAtMs": 1767225600000,
          "expiresAtMs": 1769904000000
        },
        "signature": "AMYZ/vLqHihothMrPnv+dIYkqFcUaTlLtB5PLb2+Yw7gPuMxd5PhbWLciYtr6rWLSI3duN8Tu13bEsZNBxamCg=="
      },
      "canonicalPayload": "aura.ticket.v2|vec-0005|test-device-A|pro|offline|30000|1767225600000|1769904000000",
      "originallySignedPayload": "aura.ticket.v2|vec-0005|test-device-A|pro|online|30000|1767225600000|1769904000000",
      "verifySubject": "test-device-A",
      "verifyNowMs": 1768435200000,
      "expected": "invalidSignature"
    }
  ]
}
"""#
