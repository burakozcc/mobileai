//
//  SozlesmeYenidenDenemeTests.swift
//  AuraVoiceTests
//
//  `CloudHTTP.perform` yeniden deneme döngüsünün sözleşmesi (PROXY-SOZLESMESI.md
//  §2.1 ve §7): hangi kod kaç kez deneniyor, aradaki bekleme ne kadar,
//  `Retry-After` nasıl okunuyor, hangi taşıma hatası tekrar ediliyor.
//
//  NEDEN ÖNEMLİ: sözleşmenin iki maddesi doğrudan bu döngüye dayanıyor.
//  Sunucu "her geçiş idempotent olmalı" kuralını üç denemeye göre, "kota
//  tükenmesi 402 ile bildirilmeli" kuralını da 402'nin DENENMEDİĞİNE göre
//  kuruyor. Döngü sessizce değişirse sunucu yanlış varsayımla yazılmış olur.
//
//  Bekleme enjekte ediliyor (`sleep:`): döngünün istediği süreler gerçekten
//  uyumadan kaydediliyor. Beklenen değerler sözleşme metninden elle yazıldı;
//  `backoffSeconds` formülü burada tekrar edilmiyor.
//
//  Bu dosyada OLMAYANLAR (zaten başka yerde): 503'ün üç denemesi ve 1/2 sn
//  beklemesi, 402'nin tek denemesi, `X-Aura-Attempt` artışı ve taşıma
//  katmanındaki iptal — `BulutMotorTests.BulutNetworkTests`.
//

import Testing
import Foundation
@testable import AuraVoice

@Suite("Sözleşme §2.1 — yeniden deneme döngüsü")
struct SozlesmeYenidenDenemeTests {

    /// Sahte sunucunun tek bir yanıtı.
    private struct Cevap: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
    }

    /// Döngünün bir koşusunun dışarıdan görünen her şeyi.
    private struct Kosu {
        let istekSayisi: Int
        let beklemeler: [Double]
        let sonuc: Result<Data, Error>

        var auraHatasi: AuraError? {
            if case let .failure(error) = sonuc { return error as? AuraError }
            return nil
        }

        var islemeHatasiMi: Bool {
            if case .engineFailure? = auraHatasi { return true }
            return false
        }
    }

    /// `perform`u bir kez koşturur.
    ///
    /// - Parameters:
    ///   - cevap: Kaçıncı istek olduğunu (1'den başlar) alıp yanıtı döner ya da
    ///     taşıma hatası (`URLError`) fırlatır.
    ///   - bekleme: Verilmezse beklemeler kaydedilip anında dönülür.
    private func kos(
        maxAttempts: Int = CloudHTTP.maxAttempts,
        bekleme: CloudHTTP.Sleeper? = nil,
        cevap: @escaping @Sendable (Int) throws -> Cevap
    ) async -> Kosu {
        let sayac = SozlesmeSayac()
        let beklemeler = SozlesmeKutu<Double>()
        let ag = SozlesmeAg { request in
            let yanit = try cevap(sayac.artir())
            return (sozlesmeYanit(yanit.status, request, headers: yanit.headers), yanit.body)
        }
        defer { ag.kapat() }

        let uyku: CloudHTTP.Sleeper
        if let bekleme {
            uyku = bekleme
        } else {
            uyku = { saniye in beklemeler.append(saniye) }
        }
        let sonuc: Result<Data, Error>
        do {
            let data = try await CloudHTTP.perform(
                URLRequest(url: ag.baseURL),
                session: ag.session,
                provider: "Groq",
                maxAttempts: maxAttempts,
                sleep: uyku
            )
            sonuc = .success(data)
        } catch {
            sonuc = .failure(error)
        }
        return Kosu(istekSayisi: sayac.deger, beklemeler: beklemeler.values, sonuc: sonuc)
    }

    // MARK: Durum kodları

    @Test("Geçici kodlar ilk istek dahil üç kez deneniyor; beklemeler 1 ve 2 sn",
          arguments: [408, 409, 429, 500, 502, 503, 504, 529])
    func transientCodesAreRetried(status: Int) async {
        let kosu = await kos { _ in Cevap(status: status) }

        #expect(kosu.istekSayisi == 3)
        #expect(kosu.beklemeler == [1, 2])
        // Son yanıtın hatası çıkıyor; başarı uydurulmuyor.
        #expect(kosu.auraHatasi != nil)
    }

    @Test("Kalıcı kodlar bir kez deneniyor; Retry-After olsa da beklenmiyor",
          arguments: [400, 401, 402, 403, 404, 413, 422, 501])
    func permanentCodesAreNotRetried(status: Int) async {
        // 501 bir 5xx ama sözleşmenin tekrar listesinde yok: "uygulanmadı"
        // yanıtı iki saniye sonra da aynı olur.
        let kosu = await kos { _ in Cevap(status: status, headers: ["Retry-After": "1"]) }

        #expect(kosu.istekSayisi == 1)
        #expect(kosu.beklemeler.isEmpty)
        #expect(kosu.auraHatasi != nil)
    }

    @Test("401/403 oturum hatası, 402 kota hatası olarak ve tek istekte çıkıyor")
    func authAndQuotaErrorsSurfaceImmediately() async {
        // 402 tekrar edilseydi sunucu iki kez daha reddeder, istemci sonra
        // sessizce cihaz içi motora düşüp yanlış havuzdan faturalardı (§7.1).
        let yetkisiz = await kos { _ in Cevap(status: 401) }
        let yasak = await kos { _ in Cevap(status: 403) }
        let kota = await kos { _ in Cevap(status: 402) }

        #expect(yetkisiz.auraHatasi == .cloudAuthenticationFailed(provider: "Groq"))
        #expect(yasak.auraHatasi == .cloudAuthenticationFailed(provider: "Groq"))
        #expect(kota.auraHatasi == .cloudQuotaExhausted)
        // Üç ayrı iddia: dizi karşılaştırması `#expect` içinde derleyiciye
        // belirsiz geliyordu (CI: "ambiguous use of operator '=='").
        #expect(yetkisiz.istekSayisi == 1)
        #expect(yasak.istekSayisi == 1)
        #expect(kota.istekSayisi == 1)
    }

    @Test("Geçici hatadan sonra gelen başarı döndürülüyor")
    func recoversAfterTransientFailure() async {
        let kosu = await kos { deneme in
            deneme == 1 ? Cevap(status: 429) : Cevap(status: 200, body: Data("tamam".utf8))
        }

        #expect(kosu.istekSayisi == 2)
        #expect(kosu.beklemeler == [1])
        guard case let .success(data) = kosu.sonuc else {
            Issue.record("Başarı beklenirdi, sonuç: \(kosu.sonuc)")
            return
        }
        #expect(String(decoding: data, as: UTF8.self) == "tamam")
    }

    @Test("Üçüncü ve son denemede gelen başarı da kabul ediliyor")
    func acceptsSuccessOnLastAttempt() async {
        let kosu = await kos { deneme in
            deneme < 3 ? Cevap(status: 503) : Cevap(status: 200, body: Data("son".utf8))
        }

        #expect(kosu.istekSayisi == 3)
        #expect(kosu.beklemeler == [1, 2])
        guard case let .success(data) = kosu.sonuc else {
            Issue.record("Başarı beklenirdi, sonuç: \(kosu.sonuc)")
            return
        }
        #expect(String(decoding: data, as: UTF8.self) == "son")
    }

    // MARK: Retry-After

    /// Kod `Retry-After`ı yalnızca SANİYE olarak okuyor: pozitif bir sayıysa
    /// (ondalık dahil) ona uyuyor, 30 sn'de kırpıyor; sıfır, tarih biçimi ya
    /// da çöp değer varsayılan 1 sn / 2 sn beklemeye düşüyor. Sözleşme yalnız
    /// "saniye" diyor; tarih biçiminin yok sayıldığı burada sabitleniyor.
    @Test("Retry-After saniyesine uyuluyor, 30 sn'de kırpılıyor, tarih biçimi yok sayılıyor",
          arguments: zip(
            ["7", "1.5", "120", "0", "Wed, 21 Oct 2026 07:28:00 GMT", "yakında"],
            [[7.0, 7.0], [1.5, 1.5], [30.0, 30.0], [1.0, 2.0], [1.0, 2.0], [1.0, 2.0]]
          ))
    func honorsRetryAfterSeconds(value: String, expected: [Double]) async {
        let kosu = await kos { _ in Cevap(status: 503, headers: ["Retry-After": value]) }

        #expect(kosu.istekSayisi == 3)
        #expect(kosu.beklemeler == expected)
    }

    @Test("429'daki Retry-After yalnız o beklemeyi belirliyor")
    func retryAfterAppliesPerResponse() async {
        // İlk yanıt 4 sn istiyor, ikincisi hiçbir şey söylemiyor: ikinci
        // bekleme varsayılan sıradaki değer (2 sn) olmalı, 4 sn tekrar
        // edilmemeli.
        let kosu = await kos { deneme in
            deneme == 1
                ? Cevap(status: 429, headers: ["Retry-After": "4"])
                : Cevap(status: 429)
        }

        #expect(kosu.istekSayisi == 3)
        #expect(kosu.beklemeler == [4, 2])
        #expect(kosu.auraHatasi == .cloudRateLimited(provider: "Groq"))
    }

    // MARK: Taşıma hataları

    @Test("Zaman aşımı tekrar ediliyor ve işleme hatası olarak çıkıyor")
    func timeoutIsRetried() async {
        let kosu = await kos { _ in throw URLError(.timedOut) }

        #expect(kosu.istekSayisi == 3)
        #expect(kosu.beklemeler == [1, 2])
        #expect(kosu.islemeHatasiMi)
    }

    @Test("Bağlantı kopması tekrar ediliyor ve 'internet yok' olarak çıkıyor")
    func connectionLostIsRetried() async {
        let kosu = await kos { _ in throw URLError(.networkConnectionLost) }

        #expect(kosu.istekSayisi == 3)
        #expect(kosu.beklemeler == [1, 2])
        #expect(kosu.auraHatasi == .networkUnavailable)
    }

    @Test("Sunucuya bağlanamama tekrar ediliyor")
    func cannotConnectIsRetried() async {
        let kosu = await kos { _ in throw URLError(.cannotConnectToHost) }

        #expect(kosu.istekSayisi == 3)
        #expect(kosu.beklemeler == [1, 2])
        #expect(kosu.islemeHatasiMi)
    }

    @Test("İnternet yokken tek istek atılıyor, hiç beklenmiyor")
    func notConnectedIsNotRetried() async {
        // İki saniye sonra internet gelmeyecek; kullanıcıyı bekletmek yerine
        // router hemen cihaz içi motora düşebilsin.
        let kosu = await kos { _ in throw URLError(.notConnectedToInternet) }

        #expect(kosu.istekSayisi == 1)
        #expect(kosu.beklemeler.isEmpty)
        #expect(kosu.auraHatasi == .networkUnavailable)
    }

    @Test("Hücresel veri kapalıyken 'internet yok' deniyor ama yine de tekrar ediliyor")
    func dataNotAllowedIsRetried() async {
        // Kodun bugünkü davranışı sabitleniyor: istisna YALNIZ
        // `notConnectedToInternet`. `dataNotAllowed` kullanıcıya "internet
        // yok" diye gösterilse de üç kez deneniyor. Değiştirilecekse
        // sözleşmenin §2.1 istisna listesi de değişmeli.
        let kosu = await kos { _ in throw URLError(.dataNotAllowed) }

        #expect(kosu.istekSayisi == 3)
        #expect(kosu.beklemeler == [1, 2])
        #expect(kosu.auraHatasi == .networkUnavailable)
    }

    // MARK: Deneme tavanı ve iptal

    @Test("Tek denemeli çağrı geçici kodda da tekrar etmiyor", arguments: [1, 0])
    func singleAttemptCallsDoNotRetry(maxAttempts: Int) async {
        // Kurumsal uç noktalar ve kimlik doğrulayıcı `maxAttempts: 1` ile
        // çağırıyor (§2.1 "kurumsal uç noktalarda yeniden deneme yok").
        // Sıfır ya da eksi değer de tek deneme sayılıyor; hiç istek atmamak
        // anlamsız olurdu.
        let kosu = await kos(maxAttempts: maxAttempts) { _ in Cevap(status: 503) }

        #expect(kosu.istekSayisi == 1)
        #expect(kosu.beklemeler.isEmpty)
    }

    @Test("Varsayılan tavan ilk istek dahil üç deneme")
    func defaultCeilingIsThree() {
        // Sözleşme §2.1 bu sayıyı sunucuya söz olarak veriyor.
        #expect(CloudHTTP.maxAttempts == 3)
    }

    @Test("Bekleme sırasında gelen iptal yeni istek açtırmıyor")
    func cancellationDuringBackoffStops() async {
        // "VAZGEÇ" çoğu zaman tam bu aralıkta geliyor: ilk istek 503 almış,
        // döngü bekliyor. İptal hata gibi tekrar edilseydi kullanıcı
        // vazgeçtikten sonra iki istek daha gidip ölçülürdü.
        let kosu = await kos(bekleme: { _ in throw CancellationError() }) { _ in Cevap(status: 503) }

        #expect(kosu.istekSayisi == 1)
        guard case let .failure(error) = kosu.sonuc else {
            Issue.record("İptal beklenirdi, sonuç: \(kosu.sonuc)")
            return
        }
        #expect(error is CancellationError)
    }

    @Test("Önceden iptal edilmiş iş için hiç istek açılmıyor")
    func cancelledTaskSendsNothing() async {
        let sayac = SozlesmeSayac()
        let ag = SozlesmeAg { request in
            _ = sayac.artir()
            return (sozlesmeYanit(200, request), Data())
        }
        defer { ag.kapat() }

        let gorev = Task {
            // İptal bu bekleme sırasında (ya da başlamadan önce) geliyor;
            // her iki durumda da `perform` çağrıldığında görev iptal edilmiş.
            try? await Task.sleep(for: .seconds(30))
            return try await CloudHTTP.perform(
                URLRequest(url: ag.baseURL),
                session: ag.session,
                provider: "Groq",
                sleep: { _ in }
            )
        }
        gorev.cancel()
        let sonuc = await gorev.result

        #expect(sayac.deger == 0)
        guard case let .failure(error) = sonuc else {
            Issue.record("İptal beklenirdi, sonuç: \(sonuc)")
            return
        }
        #expect(error is CancellationError)
    }
}
