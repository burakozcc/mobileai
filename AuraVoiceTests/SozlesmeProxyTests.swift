//
//  SozlesmeProxyTests.swift
//  AuraVoiceTests
//
//  PROXY-SOZLESMESI.md'deki her yol, başlık ve gövde alanı burada koda
//  sabitleniyor. Sunucu henüz yok; sözleşmenin tek koruyucusu bu testler.
//
//  Kural: beklenen her değer BELGEDEN elle yazıldı. Bir test kırmızıya
//  dönerse iki ihtimal var — kod sözleşmeyi bozdu ya da sözleşme bilerek
//  değişti. İkincisiyse önce belge, sonra test değişir; ikisi aynı anda.
//
//  İstekler `URLProtocol`de yakalanıyor (`SozlesmeAg`): sunucunun göreceği
//  şey URLSession'dan geçmiş istek, istek kurucusunun çıktısı değil.
//

import Testing
import Foundation
@testable import AuraVoice

private let sozlesmeJeton = "oturum-jetonu"

private func sozlesmeKimlik() -> InMemoryCredentialStore {
    InMemoryCredentialStore(sessionToken: sozlesmeJeton)
}

// MARK: - §3.1 Groq deşifre geçişi

@Suite("Sözleşme §3.1 — Groq deşifre geçişi")
struct SozlesmeGroqTests {

    private static let desifreJSON = """
    {"text":"Merhaba dünya","language":"turkish",
     "segments":[{"start":0,"end":2,"text":"Merhaba dünya"}]}
    """

    private struct Kosu {
        let istek: SozlesmeIstek
        let base: String
        let sesBaytlari: Data

        func alan(_ ad: String) -> SozlesmeMultipartAlan? {
            istek.multipartAlanlari().first { $0.name == ad }
        }
    }

    /// Tek parçalı bir kaydı proxy rotasından gönderir ve sunucuya ulaşanı döner.
    private func gonder(
        model: CloudASRClient.Model = .whisperLargeV3,
        languageHint: String?
    ) async throws -> Kosu {
        let dizin = try sozlesmeGeciciDizin()
        defer { try? FileManager.default.removeItem(at: dizin) }

        // Dosya adı sabit: `file` alanının `filename`ini sınayabilmek için.
        let ses = dizin.appendingPathComponent("kayit.wav")
        let sesBaytlari = Data("RIFF-sahte-ses-baytlari".utf8)
        try sesBaytlari.write(to: ses)

        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let ag = SozlesmeAg { request in
            yakalanan.append(SozlesmeIstek(request))
            return (sozlesmeYanit(200, request), Data(Self.desifreJSON.utf8))
        }
        defer { ag.kapat() }

        let client = CloudASRClient(
            builder: CloudRequestBuilder(route: .proxy(baseURL: ag.baseURL), store: sozlesmeKimlik()),
            model: model,
            session: ag.session,
            // Sahte baytlar AVFoundation'a girmesin; tek parça yolu yeterli.
            preparer: PassthroughUploadPreparer(),
            retrySleep: { _ in }
        )
        let output = try await client.transcribe(audioURL: ses, languageHint: languageHint, jobID: "is-42")

        // Yanıt Groq'un verbose_json biçiminde olduğu gibi çözülüyor (§3.1).
        #expect(output.language == "tr")
        #expect(output.segments.map(\.text) == ["Merhaba dünya"])

        #expect(yakalanan.values.count == 1)
        let istek = try #require(yakalanan.values.first)
        return Kosu(istek: istek, base: ag.base, sesBaytlari: sesBaytlari)
    }

    @Test("Yol, yöntem, kimlik ve iş başlıkları")
    func pathMethodAndHeaders() async throws {
        let kosu = try await gonder(languageHint: "tr")

        #expect(kosu.istek.url == kosu.base + "/v1/proxy/groq/v1/audio/transcriptions")
        #expect(kosu.istek.method == "POST")
        #expect(kosu.istek.header("Authorization") == "Bearer oturum-jetonu")
        #expect(kosu.istek.header("X-Aura-Job-Id") == "is-42")
        #expect(kosu.istek.header("X-Aura-Part") == "1/1")
        #expect(kosu.istek.header("X-Aura-Attempt") == "1")
        // Groq geçişinde Anthropic başlığı ve sağlayıcı anahtarı yok: gerçek
        // anahtarı yalnız sunucu biliyor (§3.3).
        #expect(kosu.istek.header("anthropic-version") == nil)
        #expect(kosu.istek.header("x-api-key") == nil)
    }

    @Test("Content-Type multipart ve sınır 'AuraVoice-<UUID>'")
    func multipartContentType() async throws {
        let kosu = try await gonder(languageHint: nil)

        let contentType = try #require(kosu.istek.header("Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary=AuraVoice-"))
        let boundary = try #require(SozlesmeMultipart.boundary(fromContentType: contentType))
        #expect(UUID(uuidString: String(boundary.dropFirst("AuraVoice-".count))) != nil)
    }

    @Test("Multipart alanları: model, response_format, language, file")
    func multipartFields() async throws {
        let kosu = try await gonder(languageHint: "tr")

        let adlar = kosu.istek.multipartAlanlari().map(\.name).sorted()
        #expect(adlar == ["file", "language", "model", "response_format"])
        #expect(kosu.alan("model")?.text == "whisper-large-v3")
        #expect(kosu.alan("response_format")?.text == "verbose_json")
        #expect(kosu.alan("language")?.text == "tr")
        // Metin alanları dosya gibi işaretlenmiyor.
        #expect(kosu.alan("model")?.filename == nil)

        let dosya = try #require(kosu.alan("file"))
        #expect(dosya.filename == "kayit.wav")
        #expect(dosya.contentType == "audio/wav")
        #expect(dosya.content == kosu.sesBaytlari)
    }

    @Test("Dil ipucu yoksa ya da boşsa language alanı hiç gönderilmiyor", arguments: [nil, ""] as [String?])
    func languageIsOptional(hint: String?) async throws {
        let kosu = try await gonder(languageHint: hint)

        let adlar = kosu.istek.multipartAlanlari().map(\.name).sorted()
        #expect(adlar == ["file", "model", "response_format"])
    }

    @Test("Turbo model kimliği 'whisper-large-v3-turbo'")
    func turboModelID() async throws {
        let kosu = try await gonder(model: .whisperLargeV3Turbo, languageHint: nil)
        #expect(kosu.alan("model")?.text == "whisper-large-v3-turbo")
    }
}

// MARK: - §3.2 Anthropic özet geçişi

@Suite("Sözleşme §3.2 — Anthropic özet geçişi")
struct SozlesmeAnthropicTests {

    private static let mesajJSON = """
    {"id":"msg_1","stop_reason":"end_turn",
     "content":[{"type":"text","text":"### Toplantı Özeti\\n**Ana Başlıklar**\\n- Lansman öne çekildi"}]}
    """

    private func gonder(
        model: AnthropicModel = .sonnet5,
        effort: AnthropicEffort = .medium
    ) async throws -> (istek: SozlesmeIstek, base: String) {
        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let ag = SozlesmeAg { request in
            yakalanan.append(SozlesmeIstek(request))
            return (sozlesmeYanit(200, request), Data(Self.mesajJSON.utf8))
        }
        defer { ag.kapat() }

        let client = CloudLLMClient(
            builder: CloudRequestBuilder(route: .proxy(baseURL: ag.baseURL), store: sozlesmeKimlik()),
            model: model,
            effort: effort,
            session: ag.session,
            retrySleep: { _ in }
        )
        let ozet = try await client.summarize(
            transcript: "Lansman tarihi konuşuldu.",
            template: .meetingNotes,
            language: "tr",
            durationSeconds: 600,
            jobID: "is-42"
        )
        // Sunucu gövdeyi değiştirmeden geçiriyor; istemci onu çözüyor (§3.3).
        #expect(ozet.contains("Lansman öne çekildi"))

        #expect(yakalanan.values.count == 1)
        let istek = try #require(yakalanan.values.first)
        return (istek, ag.base)
    }

    @Test("Yol, yöntem ve başlıklar")
    func pathMethodAndHeaders() async throws {
        let (istek, base) = try await gonder()

        #expect(istek.url == base + "/v1/proxy/anthropic/v1/messages")
        #expect(istek.method == "POST")
        #expect(istek.header("Authorization") == "Bearer oturum-jetonu")
        // Sürümü istemci gönderiyor; sunucu ezmemeli, uydurmamalı (§3).
        #expect(istek.header("anthropic-version") == "2023-06-01")
        #expect(istek.header("Content-Type") == "application/json")
        // Özet isteği deşifreyle AYNI iş kimliğini ve "summary" parçasını taşıyor.
        #expect(istek.header("X-Aura-Job-Id") == "is-42")
        #expect(istek.header("X-Aura-Part") == "summary")
        #expect(istek.header("X-Aura-Attempt") == "1")
        // Anahtarı sunucu `x-api-key` olarak koyuyor; istemci asla.
        #expect(istek.header("x-api-key") == nil)
    }

    @Test("Gövde: model, max_tokens, system, messages, thinking, output_config")
    func bodyFields() async throws {
        let (istek, _) = try await gonder()
        let govde = try #require(istek.json())

        #expect(Set(govde.keys) == ["model", "max_tokens", "system", "messages", "thinking", "output_config"])
        #expect(govde["model"] as? String == "claude-sonnet-5")
        #expect(govde["max_tokens"] as? Int == 16_000)
        #expect((govde["system"] as? String)?.isEmpty == false)

        let mesajlar = try #require(govde["messages"] as? [[String: Any]])
        #expect(mesajlar.count == 1)
        let mesaj = try #require(mesajlar.first)
        #expect(Set(mesaj.keys) == ["role", "content"])
        #expect(mesaj["role"] as? String == "user")
        #expect((mesaj["content"] as? String)?.contains("Lansman tarihi konuşuldu.") == true)

        let thinking = try #require(govde["thinking"] as? [String: Any])
        #expect(Set(thinking.keys) == ["type"])
        #expect(thinking["type"] as? String == "adaptive")

        let outputConfig = try #require(govde["output_config"] as? [String: Any])
        #expect(Set(outputConfig.keys) == ["effort"])
        #expect(outputConfig["effort"] as? String == "medium")
    }

    @Test("Model ve effort seçimi gövdeye yazılıyor")
    func modelAndEffortChoices() async throws {
        let (opus, _) = try await gonder(model: .opus5, effort: .high)
        let (haiku, _) = try await gonder(model: .haiku45, effort: .low)

        #expect(opus.json()?["model"] as? String == "claude-opus-5")
        #expect((opus.json()?["output_config"] as? [String: Any])?["effort"] as? String == "high")
        #expect(haiku.json()?["model"] as? String == "claude-haiku-4-5")
        #expect((haiku.json()?["output_config"] as? [String: Any])?["effort"] as? String == "low")
    }

    @Test("Sunucunun izin listesi için model kimlikleri tam bu üçü")
    func modelAllowList() {
        // Sözleşme: "Sunucu bir izin listesi tutacaksa bu üçü olmalı." Yeni
        // bir model eklenirse sunucunun listesi de güncellenmeli.
        #expect(Set(AnthropicModel.allCases.map(\.rawValue))
                == ["claude-sonnet-5", "claude-opus-5", "claude-haiku-4-5"])
        #expect([AnthropicEffort.low, .medium, .high].map(\.rawValue) == ["low", "medium", "high"])
    }
}

// MARK: - §4 Kurumsal uç noktalar

@Suite("Sözleşme §4 — kurumsal anahtar uç noktaları")
struct SozlesmeKurumsalTests {

    private func kurucu(_ ag: SozlesmeAg, base: URL? = nil) throws -> ProxyEnterpriseProvisioner {
        try #require(ProxyEnterpriseProvisioner(
            route: .proxy(baseURL: base ?? ag.baseURL),
            store: sozlesmeKimlik(),
            session: ag.session
        ))
    }

    /// Her kurumsal istekte ortak olanlar: oturum jetonu var, iş başlığı yok.
    private func ortakBasliklar(_ istek: SozlesmeIstek) {
        #expect(istek.header("Authorization") == "Bearer oturum-jetonu")
        // §2.2: iş kimliği başlıkları kurumsal uç noktalarda gönderilmiyor.
        #expect(istek.auraHeaderNames.isEmpty)
    }

    @Test("GET /v1/org/access yetkiyi ve kurum adını okuyor")
    func accessEndpoint() async throws {
        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let ag = SozlesmeAg { request in
            yakalanan.append(SozlesmeIstek(request))
            return (sozlesmeYanit(200, request),
                    Data(#"{"canManageProviderKeys":true,"organizationName":"Acme A.Ş."}"#.utf8))
        }
        defer { ag.kapat() }

        let erisim = try await kurucu(ag).currentAccess()

        #expect(erisim == EnterpriseAccess(canManageProviderKeys: true, organizationName: "Acme A.Ş."))
        let istek = try #require(yakalanan.values.first)
        #expect(yakalanan.values.count == 1)
        #expect(istek.url == ag.base + "/v1/org/access")
        #expect(istek.method == "GET")
        #expect(istek.body.isEmpty)
        ortakBasliklar(istek)
    }

    @Test("Erişim sorgusu tekrar edilmiyor ve hata kapalı tarafa düşüyor")
    func accessFailsClosedWithoutRetry() async throws {
        let sayac = SozlesmeSayac()
        let ag = SozlesmeAg { request in
            _ = sayac.artir()
            return (sozlesmeYanit(503, request), Data())
        }
        defer { ag.kapat() }

        let erisim = try await kurucu(ag).currentAccess()

        // Ulaşılamayan sunucu = yetki yok; yüzey hiç açılmıyor (§4).
        #expect(erisim == .unauthorized)
        #expect(sayac.deger == 1)
    }

    @Test("Taban adresin alt yolu ve sondaki eğik çizgisi korunuyor")
    func baseWithSubpath() async throws {
        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let ag = SozlesmeAg { request in
            yakalanan.append(SozlesmeIstek(request))
            return (sozlesmeYanit(200, request),
                    Data(#"{"canManageProviderKeys":false}"#.utf8))
        }
        defer { ag.kapat() }

        let base = try #require(URL(string: ag.base + "/aura/"))
        _ = try await kurucu(ag, base: base).currentAccess()

        #expect(yakalanan.values.first?.url == ag.base + "/aura/v1/org/access")
    }

    @Test("POST /v1/org/credentials: anahtar gövdede, yanıtta yalnız maskeli kuyruk")
    func submitEndpoint() async throws {
        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let ag = SozlesmeAg { request in
            yakalanan.append(SozlesmeIstek(request))
            return (sozlesmeYanit(200, request), Data(#"{"masked":"…4f2a"}"#.utf8))
        }
        defer { ag.kapat() }

        let sonuc = try await kurucu(ag).submit(key: "  sk-ant-ornek-4f2a \n", provider: .anthropic)

        #expect(sonuc == .stored(maskedKey: "…4f2a"))
        let istek = try #require(yakalanan.values.first)
        #expect(istek.url == ag.base + "/v1/org/credentials")
        #expect(istek.method == "POST")
        #expect(istek.header("Content-Type") == "application/json")
        // Anahtar URL'de değil: URL sunucu ve proxy günlüklerine yazılır.
        #expect(!istek.url.contains("sk-ant"))
        ortakBasliklar(istek)

        let govde = try #require(istek.json())
        #expect(Set(govde.keys) == ["provider", "key"])
        #expect(govde["provider"] as? String == "anthropic")
        // Kenar boşlukları kırpılmış hâli gidiyor.
        #expect(govde["key"] as? String == "sk-ant-ornek-4f2a")
    }

    @Test("Groq anahtarında provider 'groq'")
    func submitGroqProvider() async throws {
        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let ag = SozlesmeAg { request in
            yakalanan.append(SozlesmeIstek(request))
            return (sozlesmeYanit(200, request), Data(#"{"masked":"…9b1c"}"#.utf8))
        }
        defer { ag.kapat() }

        let sonuc = try await kurucu(ag).submit(key: "gsk_ornek_9b1c", provider: .groq)

        #expect(sonuc == .stored(maskedKey: "…9b1c"))
        #expect(yakalanan.values.first?.json()?["provider"] as? String == "groq")
    }

    @Test("Geçersiz anahtar 422 ile gelirse sunucunun gerekçesi gösteriliyor")
    func submitRejectedWithServerReason() async throws {
        let ag = SozlesmeAg { request in
            (sozlesmeYanit(422, request),
             Data(#"{"error":{"message":"Anahtar biçimi geçersiz.","code":"invalid_key"}}"#.utf8))
        }
        defer { ag.kapat() }

        let sonuc = try await kurucu(ag).submit(key: "sk-ant-bozuk", provider: .anthropic)

        guard case let .rejected(metin) = sonuc else {
            Issue.record("Ret beklenirdi, sonuç: \(sonuc)")
            return
        }
        #expect(metin.contains("Anahtar biçimi geçersiz."))
    }

    @Test("401'de sunucunun metni değil istemcinin sabit metni gösteriliyor")
    func submitUnauthorizedShowsClientText() async throws {
        // §4: "Geçersiz anahtarı 400 ya da 422 ile bildir, 401/403 ile değil."
        // Sebebi bu test: 401'in gövdesi kullanıcıya hiç ulaşmıyor.
        let ag = SozlesmeAg { request in
            (sozlesmeYanit(401, request),
             Data(#"{"error":{"message":"sunucunun gerekçesi"}}"#.utf8))
        }
        defer { ag.kapat() }

        let sonuc = try await kurucu(ag).submit(key: "sk-ant-ornek", provider: .anthropic)

        let beklenen = AuraError.cloudAuthenticationFailed(provider: "AuraVoice").errorDescription ?? ""
        #expect(!beklenen.isEmpty)
        #expect(sonuc == .rejected(beklenen))
        if case let .rejected(metin) = sonuc {
            #expect(!metin.contains("sunucunun gerekçesi"))
        }
    }

    @Test("Anahtar gönderimi geçici hatada da tekrar edilmiyor")
    func submitIsNotRetried() async throws {
        let sayac = SozlesmeSayac()
        let ag = SozlesmeAg { request in
            _ = sayac.artir()
            return (sozlesmeYanit(503, request), Data())
        }
        defer { ag.kapat() }

        let sonuc = try await kurucu(ag).submit(key: "sk-ant-ornek", provider: .anthropic)

        #expect(sayac.deger == 1)
        guard case .rejected = sonuc else {
            Issue.record("Ret beklenirdi, sonuç: \(sonuc)")
            return
        }
    }

    @Test("GET /v1/org/credentials maskeli kuyrukları sağlayıcı adıyla okuyor")
    func installedKeysEndpoint() async throws {
        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let ag = SozlesmeAg { request in
            yakalanan.append(SozlesmeIstek(request))
            return (sozlesmeYanit(200, request), Data(#"{"anthropic":"…4f2a","groq":"…9b1c"}"#.utf8))
        }
        defer { ag.kapat() }

        let p = try kurucu(ag)
        let anthropic = await p.installedKeySuffix(provider: .anthropic)
        let groq = await p.installedKeySuffix(provider: .groq)

        #expect(anthropic == "…4f2a")
        #expect(groq == "…9b1c")
        #expect(yakalanan.values.map(\.url) == [ag.base + "/v1/org/credentials", ag.base + "/v1/org/credentials"])
        #expect(yakalanan.values.map(\.method) == ["GET", "GET"])
        for istek in yakalanan.values { ortakBasliklar(istek) }
    }

    @Test("Kurulu olmayan sağlayıcının anahtarı yanıtta hiç yoksa nil")
    func missingProviderIsNil() async throws {
        let ag = SozlesmeAg { request in
            (sozlesmeYanit(200, request), Data(#"{"anthropic":"…4f2a"}"#.utf8))
        }
        defer { ag.kapat() }

        let groq = try await kurucu(ag).installedKeySuffix(provider: .groq)
        #expect(groq == nil)
    }

    @Test("DELETE /v1/org/credentials/{provider} gövdesiz, 2xx silindi demek")
    func revokeEndpoint() async throws {
        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let ag = SozlesmeAg { request in
            yakalanan.append(SozlesmeIstek(request))
            return (sozlesmeYanit(204, request), Data())
        }
        defer { ag.kapat() }

        try await kurucu(ag).revoke(provider: .groq)

        let istek = try #require(yakalanan.values.first)
        #expect(yakalanan.values.count == 1)
        #expect(istek.url == ag.base + "/v1/org/credentials/groq")
        #expect(istek.method == "DELETE")
        #expect(istek.body.isEmpty)
        ortakBasliklar(istek)
    }

    @Test("Silme 2xx dışında hata veriyor ve tekrar edilmiyor")
    func revokeFailureThrows() async throws {
        let sayac = SozlesmeSayac()
        let ag = SozlesmeAg { request in
            _ = sayac.artir()
            return (sozlesmeYanit(503, request), Data())
        }
        defer { ag.kapat() }

        let p = try kurucu(ag)
        await #expect(throws: AuraError.self) {
            try await p.revoke(provider: .anthropic)
        }
        #expect(sayac.deger == 1)
    }
}

// MARK: - §5.3 Kota senkronu

@Suite("Sözleşme §5.3 — POST /v1/quota/sync")
struct SozlesmeKotaSenkronTests {

    private static let donemBasi = Date(timeIntervalSince1970: 1_760_000_000)

    private static let yanitJSON = """
    { "offline": { "balanceSeconds": 1110, "acceptedConsumedSeconds": 90, "planMinutes": 20 },
      "online":  { "balanceSeconds": 570, "acceptedConsumedSeconds": 30, "planMinutes": 10 },
      "periodStartMs": 1760000000000 }
    """

    /// Cihaz içinde 90 sn, bulutta 30 sn harcamış bir kota.
    private func kota() throws -> QuotaManager {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 1_200,
            onlineSeconds: 600,
            bootstrapped: true,
            periodStart: Self.donemBasi
        )
        let quota = QuotaManager(storage: storage, calendar: calendar)
        try quota.deductUsage(durationSeconds: 90, lane: .offline, now: Self.donemBasi)
        try quota.deductUsage(durationSeconds: 30, lane: .online, now: Self.donemBasi)
        return quota
    }

    private func servis(_ quota: QuotaManager, _ ag: SozlesmeAg) -> QuotaSyncService {
        QuotaSyncService(
            quota: quota,
            baseURL: ag.baseURL,
            store: sozlesmeKimlik(),
            session: ag.session,
            deviceId: "kurulum-123"
        )
    }

    @Test("Yol, yöntem, başlıklar ve gövdenin dört alanı")
    func requestShape() async throws {
        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let ag = SozlesmeAg { request in
            yakalanan.append(SozlesmeIstek(request))
            return (sozlesmeYanit(200, request), Data(Self.yanitJSON.utf8))
        }
        defer { ag.kapat() }

        let quota = try kota()
        let sonuc = await servis(quota, ag).sync(now: Self.donemBasi, force: true)

        #expect(sonuc == .synced(reportedSeconds: 120))
        let istek = try #require(yakalanan.values.first)
        #expect(yakalanan.values.count == 1)
        #expect(istek.url == ag.base + "/v1/quota/sync")
        #expect(istek.method == "POST")
        #expect(istek.header("Authorization") == "Bearer oturum-jetonu")
        #expect(istek.header("Content-Type") == "application/json")
        // Senkron bir sağlayıcı geçişi değil; iş başlığı taşımıyor.
        #expect(istek.auraHeaderNames.isEmpty)

        let govde = try #require(istek.json())
        #expect(Set(govde.keys) == ["deviceId", "offline", "online", "periodStartMs"])
        #expect(govde["deviceId"] as? String == "kurulum-123")

        let offline = try #require(govde["offline"] as? [String: Any])
        let online = try #require(govde["online"] as? [String: Any])
        #expect(Set(offline.keys) == ["consumedSeconds"])
        #expect(Set(online.keys) == ["consumedSeconds"])
        // KÜMÜLATİF sayaç, havuz başına ayrı.
        #expect(offline["consumedSeconds"] as? Double == 90)
        #expect(online["consumedSeconds"] as? Double == 30)
        // Epoch milisaniyesi, tamsayı.
        #expect((govde["periodStartMs"] as? NSNumber)?.int64Value == 1_760_000_000_000)
    }

    @Test("Senkron varsayılan döngüyü kullanıyor: geçici hatada aynı gövde tekrar gidiyor")
    func retriesWithIdenticalBody() async throws {
        // §2.1: "POST /v1/quota/sync varsayılanı kullanıyor (3 deneme);
        // kümülatif sayaç sayesinde tekrarı zararsız." Tekrar giden gövde
        // ilkinin aynısı olmalı — delta olsaydı tekrar bir harcamayı iki kez
        // düşürürdü. (Bu test gerçekten 1 sn bekliyor: servis beklemeyi
        // enjekte ettirmiyor.)
        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let sayac = SozlesmeSayac()
        let ag = SozlesmeAg { request in
            yakalanan.append(SozlesmeIstek(request))
            let status = sayac.artir() == 1 ? 503 : 200
            return (sozlesmeYanit(status, request), Data(Self.yanitJSON.utf8))
        }
        defer { ag.kapat() }

        let quota = try kota()
        let sonuc = await servis(quota, ag).sync(now: Self.donemBasi, force: true)

        #expect(sonuc == .synced(reportedSeconds: 120))
        #expect(yakalanan.values.count == 2)
        #expect(yakalanan.values.first?.body == yakalanan.values.last?.body)
        #expect(yakalanan.values.first?.body.isEmpty == false)
    }
}

// MARK: - §2 Taban adres ve zaman aşımı

/// Test paketini bulmak için işaret sınıfı.
private final class SozlesmeBundleIsareti {}

@Suite("Sözleşme §2 — taban adres ve zaman aşımı")
struct SozlesmeTabanAdresTests {

    @Test("Taban adres tanımlı değilse rota geliştirme rotası ve bulut hazır değil")
    func undefinedBaseMeansNoCloud() {
        // Test paketinin Info.plist'inde `AuraCloudProxyBaseURL` yok — bugünkü
        // uygulamanın durumu da bu (§2 "Bugünkü durum bu").
        let bundle = Bundle(for: SozlesmeBundleIsareti.self)
        #expect(CloudRoute.makeDefault(bundle: bundle) == .userProvidedKey)
        #expect(!CloudRequestBuilder.makeDefault(store: InMemoryCredentialStore(), bundle: bundle).isCloudReady)
    }

    @Test("Sağlayıcı geçişinde zaman aşımı 120 sn")
    func providerTimeoutIs120Seconds() throws {
        let builder = CloudRequestBuilder(
            route: .proxy(baseURL: URL(string: "https://api.ornek.com")!),
            store: sozlesmeKimlik()
        )
        let groq = try builder.makeRequest(provider: .groq, path: "v1/audio/transcriptions", body: Data())
        let anthropic = try builder.makeRequest(provider: .anthropic, path: "v1/messages", body: Data())

        #expect(groq.timeoutInterval == 120)
        #expect(anthropic.timeoutInterval == 120)
    }
}
