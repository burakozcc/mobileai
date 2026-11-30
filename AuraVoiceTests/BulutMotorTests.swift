//
//  BulutMotorTests.swift
//  AuraVoiceTests
//
//  Bulut motorunun bu dalgada düzeltilen davranışları: 402 kota hatası,
//  iptalin yutulmaması, yedek notlarının doğruluğu ve görünürlüğü, iş kimliği
//  başlıkları, proxy URL'sinin tam biçimi, yeniden deneme döngüsü, ilerleme
//  bildirimi, Whisper dil adları ve parça sınırında konuşma kaybı.
//
//  Ağa dokunan testler KENDİ URLProtocol'ünü kullanıyor (`BulutURLProtocol`):
//  `MockURLProtocol`ün işleyicisi tek bir statik değişken ve onu kullanan
//  başka paketler paralel koşuyor; ortak işleyici paylaşılsaydı paketler
//  birbirinin yanıtını alabilirdi. Ağa dokunan bütün testler tek bir
//  `.serialized` pakette.
//

import Testing
import Foundation
@testable import AuraVoice

// MARK: - Sahte ağ katmanı

final class BulutURLProtocol: URLProtocol {

    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var storedHandler: Handler?

    static func setHandler(_ handler: Handler?) {
        lock.lock(); defer { lock.unlock() }
        storedHandler = handler
    }

    static var handler: Handler? {
        lock.lock(); defer { lock.unlock() }
        return storedHandler
    }

    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BulutURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func bulutResponse(_ status: Int, for request: URLRequest, headers: [String: String] = [:]) -> HTTPURLResponse {
    HTTPURLResponse(
        url: request.url ?? URL(string: "https://proxy.test")!,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: headers
    )!
}

// MARK: - Yardımcılar

/// Kilitli kayıt kutusu. Kilit yalnız EŞZAMANLI metotlarda alınıyor; async
/// bağlamdan doğrudan `lock()` çağırmak Swift 6'da yasak.
private final class BulutRecorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Value] = []

    func append(_ item: Value) {
        lock.lock(); defer { lock.unlock() }
        items.append(item)
    }

    var values: [Value] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}

private final class BulutCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock(); defer { lock.unlock() }
        value += 1
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

private struct StageEvent: Sendable, Equatable {
    let stage: ProcessingStage
    let value: Double
}

/// Sahte bulut/cihaz motoru.
private struct BulutFakeEngine: ProcessingEngineProtocol {

    /// `any Error` yerine somut seçenekler: protokol `Sendable`.
    enum Failure: Sendable {
        case aura(AuraError)
        /// `URLError.Code` ham değeri.
        case transport(Int)
    }

    let summary: String
    var failure: Failure?
    var calls = BulutCounter()

    func process(request: ProcessingRequest) async throws -> ProcessingResult {
        calls.increment()
        if let failure {
            switch failure {
            case let .aura(error):
                throw error
            case let .transport(code):
                throw URLError(URLError.Code(rawValue: code))
            }
        }
        return ProcessingResult(
            rawTranscript: "metin",
            summaryMarkdown: summary,
            detectedLanguage: "tr",
            usedMinutes: 0,
            processingTimeSeconds: 0
        )
    }
}

/// Çağrıldığını sayan, ses dosyasına hiç dokunmayan hazırlayıcı.
private final class CountingPreparer: AudioUploadPreparing, @unchecked Sendable {
    let calls = BulutCounter()

    func prepare(audioURL: URL, limitBytes: Int) async throws -> PreparedUpload {
        calls.increment()
        return PreparedUpload(parts: [
            PreparedUpload.Part(
                chunk: AudioUploadChunk(index: 0, startSeconds: 0, durationSeconds: 0),
                fileURL: audioURL,
                mimeType: "audio/wav"
            )
        ])
    }
}

/// İki bindirmeli parça döndüren hazırlayıcı: 0-100 sn ve 98,5-198,5 sn.
private struct TwoPartPreparer: AudioUploadPreparing {
    let first: URL
    let second: URL

    func prepare(audioURL: URL, limitBytes: Int) async throws -> PreparedUpload {
        PreparedUpload(parts: [
            PreparedUpload.Part(
                chunk: AudioUploadChunk(index: 0, startSeconds: 0, durationSeconds: 100),
                fileURL: first,
                mimeType: "audio/wav"
            ),
            PreparedUpload.Part(
                chunk: AudioUploadChunk(index: 1, startSeconds: 98.5, durationSeconds: 100),
                fileURL: second,
                mimeType: "audio/wav"
            )
        ])
    }
}

/// Çağrıldığını sayan yedek özetleyici.
private final class CountingSummarizer: LocalSummarizer, @unchecked Sendable {
    let calls = BulutCounter()

    func summarize(_ input: SummarizationInput) async throws -> String {
        calls.increment()
        return "### Yedek\n**Ana Başlıklar**\n- yedek madde"
    }
}

private func makeTempFile(bytes: Int = 512) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("aura-bulut-\(UUID().uuidString).wav")
    try Data(repeating: 0x41, count: bytes).write(to: url)
    return url
}

private func makeRequest(mode: ProcessingMode = .onlineCloudFast) -> ProcessingRequest {
    ProcessingRequest(
        audioFileURL: URL(fileURLWithPath: "/tmp/aura-bulut.wav"),
        durationSeconds: 300,
        mode: mode,
        summaryTemplate: .meetingNotes
    )
}

private let proxyBase = URL(string: "https://proxy.test")!

private let transcriptionJSON = """
{"text":"Lansman tarihinin öne çekilmesine karar verildi.","language":"turkish",
 "segments":[{"start":0,"end":5,"text":"Lansman tarihinin öne çekilmesine karar verildi."}]}
"""

private let messagesJSON = """
{"id":"msg_1","stop_reason":"end_turn",
 "content":[{"type":"text","text":"### Toplantı Özeti\\n**Ana Başlıklar**\\n- Lansman öne çekildi"}]}
"""

/// Gerçek bekleme yerine anında dönen bekleme.
private let noSleep: CloudHTTP.Sleeper = { _ in }

// MARK: - 402 ve hata sınıflandırma (saf)

@Suite("Bulut kota hatası (402)")
struct BulutQuotaErrorTests {

    @Test("402 kota tükenmesine eşleniyor")
    func maps402() {
        let error = CloudHTTP.mapError(status: 402, data: Data(), provider: "Groq")
        #expect(error == .cloudQuotaExhausted)
    }

    @Test("402 yeniden denenen kodlardan biri değil")
    func notRetryable() {
        // Sunucu aynı reddi iki kez daha verirdi; kullanıcı boşuna beklerdi.
        #expect(!CloudHTTP.retryableStatusCodes.contains(402))
    }

    @Test("Kota tükenmesi cihaz içi motora yedeklenmiyor")
    func notRecoverable() {
        #expect(!ProcessingRouter.isRecoverableCloudFailure(AuraError.cloudQuotaExhausted))
    }

    @Test("Kota metni olmayan bir satın alma yolunu vaat etmiyor")
    func messageIsHonest() {
        #expect(AuraError.cloudQuotaExhausted.errorDescription
                == "Bulut dakikan bitti. Offline mod bu kotadan bağımsız çalışır.")
    }

    @Test("Eksik kimlik metni var olmayan bir 'oturum aç' ekranına göndermiyor")
    func missingCredentialsMessageHasNoSignIn() {
        let text = AuraError.cloudCredentialsMissing(provider: "groq").errorDescription ?? ""
        #expect(!text.contains("oturum aç"))
        #expect(text.contains("Offline"))
    }

    @Test("Taşıma katmanındaki iptal yedeklenebilir bir arıza sayılmıyor")
    func transportCancellationIsNotRecoverable() {
        #expect(!ProcessingRouter.isRecoverableCloudFailure(URLError(.cancelled)))
        // Gerçek bir ağ arızası yedeklenebilir kalmalı.
        #expect(ProcessingRouter.isRecoverableCloudFailure(URLError(.timedOut)))
    }
}

// MARK: - Hata gövdesi (saf)

@Suite("Bulut hata gövdesi")
struct BulutErrorBodyTests {

    @Test("Düz dizge 'error' alanı okunuyor")
    func readsPlainStringError() {
        // Kurumsal uç noktaların eski yorumu bu biçimi vaat ediyordu; çözücü
        // onu okuyamadığı için kullanıcı "HTTP 400" görüyordu.
        let body = Data(#"{"error":"Anahtar biçimi geçersiz."}"#.utf8)
        #expect(CloudHTTP.extractMessage(from: body) == "Anahtar biçimi geçersiz.")
    }

    @Test("Kanonik nesne biçimi okunuyor")
    func readsCanonicalObject() {
        let body = Data(#"{"error":{"message":"Anahtar biçimi geçersiz.","code":"invalid_key"}}"#.utf8)
        #expect(CloudHTTP.extractMessage(from: body) == "Anahtar biçimi geçersiz.")
    }

    @Test("400'de sunucunun gerekçesi kullanıcıya ulaşıyor")
    func badRequestCarriesServerText() {
        let body = Data(#"{"error":"Anahtar biçimi geçersiz."}"#.utf8)
        let error = CloudHTTP.mapError(status: 400, data: body, provider: "AuraVoice")
        #expect(error == .engineFailure("AuraVoice: Anahtar biçimi geçersiz."))
    }
}

// MARK: - İstek kurucu (saf)

@Suite("Bulut istek kurucu — proxy ve iş kimliği")
struct BulutRequestBuilderTests {

    private func proxyBuilder(token: String? = "oturum-jetonu", base: URL = proxyBase) -> CloudRequestBuilder {
        CloudRequestBuilder(
            route: .proxy(baseURL: base),
            store: InMemoryCredentialStore(sessionToken: token)
        )
    }

    @Test("Proxy URL'si sözleşmedeki tam biçimde")
    func proxyURLIsExact() throws {
        let request = try proxyBuilder(base: URL(string: "https://api.auravoice.app")!)
            .makeRequest(provider: .groq, path: "v1/audio/transcriptions", body: Data())
        #expect(request.url?.absoluteString
                == "https://api.auravoice.app/v1/proxy/groq/v1/audio/transcriptions")
    }

    @Test("Taban adresin sondaki eğik çizgisi ve alt yolu çift eğik çizgi üretmiyor")
    func proxyURLWithTrailingSlashAndSubpath() throws {
        let request = try proxyBuilder(base: URL(string: "https://api.ornek.com/aura/")!)
            .makeRequest(provider: .anthropic, path: "v1/messages", body: Data())
        #expect(request.url?.absoluteString
                == "https://api.ornek.com/aura/v1/proxy/anthropic/v1/messages")
    }

    @Test("Proxy rotasında Anthropic isteği anthropic-version taşıyor")
    func proxyAnthropicSendsVersion() throws {
        let request = try proxyBuilder()
            .makeRequest(provider: .anthropic, path: "v1/messages", body: Data())
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer oturum-jetonu")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == nil)
    }

    @Test("Proxy rotasında Groq isteği anthropic-version taşımıyor")
    func proxyGroqHasNoAnthropicVersion() throws {
        let request = try proxyBuilder()
            .makeRequest(provider: .groq, path: "v1/audio/transcriptions", body: Data())
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == nil)
    }

    @Test("İş başlıkları proxy rotasında gidiyor")
    func jobHeadersOnProxy() throws {
        let request = try proxyBuilder().makeRequest(
            provider: .groq,
            path: "v1/audio/transcriptions",
            body: Data(),
            job: CloudJobTag.audioPart(jobID: "is-1", index: 1, count: 5)
        )
        #expect(request.value(forHTTPHeaderField: "X-Aura-Job-Id") == "is-1")
        #expect(request.value(forHTTPHeaderField: "X-Aura-Part") == "2/5")
    }

    @Test("İş başlıkları doğrudan sağlayıcıya sızmıyor")
    func jobHeadersNotSentToProvider() throws {
        let builder = CloudRequestBuilder(
            route: .userProvidedKey,
            store: InMemoryCredentialStore(keys: [.anthropic: "sk-test"])
        )
        let request = try builder.makeRequest(
            provider: .anthropic,
            path: "v1/messages",
            body: Data(),
            job: CloudJobTag.summary(jobID: "is-1")
        )
        #expect(request.value(forHTTPHeaderField: "X-Aura-Job-Id") == nil)
        #expect(request.value(forHTTPHeaderField: "X-Aura-Part") == nil)
    }

    @Test("Özet etiketi 'summary', tek parça '1/1'")
    func jobTagParts() {
        #expect(CloudJobTag.summary(jobID: "x").part == "summary")
        #expect(CloudJobTag.audioPart(jobID: "x", index: 0, count: 1).part == "1/1")
    }

    @Test("Boş oturum jetonu eksik sayılıyor")
    func emptyTokenIsMissing() {
        let builder = proxyBuilder(token: "")
        #expect(!builder.hasCredentials(for: .groq))
        #expect(throws: AuraError.cloudCredentialsMissing(provider: "groq")) {
            _ = try builder.makeRequest(provider: .groq, path: "v1/audio/transcriptions", body: Data())
        }
    }

    @Test("Bulut ancak iki ayağın da kimliği varsa hazır")
    func cloudReadiness() {
        let none = CloudRequestBuilder(route: .userProvidedKey, store: InMemoryCredentialStore())
        let half = CloudRequestBuilder(
            route: .userProvidedKey,
            store: InMemoryCredentialStore(keys: [.groq: "gsk"])
        )
        let both = CloudRequestBuilder(
            route: .userProvidedKey,
            store: InMemoryCredentialStore(keys: [.groq: "gsk", .anthropic: "sk"])
        )
        #expect(!none.isCloudReady)
        #expect(!half.isCloudReady)
        #expect(both.isCloudReady)
        #expect(proxyBuilder().isCloudReady)
    }
}

// MARK: - Dil adları (saf)

@Suite("Whisper dil adları")
struct BulutLanguageNameTests {

    @Test("Uygulamanın sekiz dili ve önceden yanlış çözülen adlar doğru koda iniyor", arguments: zip(
        ["turkish", "english", "chinese", "bengali", "hindi", "spanish", "french", "arabic",
         "swedish", "greek", "czech", "polish", "Chinese", "zh-CN", "pt_BR", "jw", "cantonese"],
        ["tr", "en", "zh", "bn", "hi", "es", "fr", "ar",
         "sv", "el", "cs", "pl", "zh", "zh", "pt", "jv", "yue"]
    ))
    func mapsKnownNames(input: String, expected: String) {
        #expect(CloudASRClient.normalizeLanguage(input) == expected)
    }

    @Test("Tanınmayan ad uydurma bir kod yerine boş dönüyor", arguments: ["klingon", "elvish", "x"])
    func unknownNameIsEmpty(input: String) {
        // Eskiden ilk iki harf kod sayılıyordu: "klingon" → "kl" (Grönlandca).
        #expect(CloudASRClient.normalizeLanguage(input) == "")
    }
}

// MARK: - Not bölümü (saf)

@Suite("Özet notu bölümü")
struct BulutEngineNoteTests {

    @Test("Not gerçek bir bölüm olarak ayrıştırılıyor")
    func noteIsASection() {
        let markdown = SummaryEngineNote.appending("Özet jeton sınırına takıldı ve kısaltıldı.",
                                                   to: "### Özet\n**Ana Başlıklar**\n- madde")
        let document = SummaryDocument.parse(markdown)
        #expect(document.meta == nil)
        #expect(document.sections.last?.title == "Not")
        #expect(document.sections.last?.items.map(\.text) == ["Özet jeton sınırına takıldı ve kısaltıldı."])
    }

    @Test("İkinci not ikinci bir başlık açmıyor")
    func secondNoteJoinsSection() {
        let once = SummaryEngineNote.appending("birinci", to: "### Özet\n- madde")
        let twice = SummaryEngineNote.appending("ikinci", to: once)
        let document = SummaryDocument.parse(twice)
        #expect(document.sections.filter { $0.title == "Not" }.count == 1)
        #expect(document.sections.last?.items.map(\.text) == ["birinci", "ikinci"])
    }

    @Test("Çok satırlı not tek madde kalıyor")
    func multilineNoteIsOneBullet() {
        let markdown = SummaryEngineNote.appending("satır bir\nsatır iki", to: "")
        #expect(markdown == "**Not**\n- satır bir satır iki")
    }
}

// MARK: - Parça sınırı (saf)

@Suite("Parça sınırında konuşma korunuyor")
struct BulutChunkBoundaryTests {

    private func piece(index: Int, start: Double, segments: [TranscriptSegment]) -> TranscribedChunk {
        TranscribedChunk(
            chunk: AudioUploadChunk(index: index, startSeconds: start, durationSeconds: 100),
            output: TranscriptionOutput(
                text: segments.map(\.text).joined(separator: " "),
                segments: segments,
                language: "tr"
            )
        )
    }

    @Test("Bindirmede başlayıp sınırı aşan yeni konuşma atılmıyor")
    func crossingSegmentIsKept() {
        // Eski kural: [0,0 – 2,9] segmentinin orta noktası (1,45) sınırın
        // (1,5) önünde kaldığı için segment tümüyle atılıyordu; 1,5-2,9 sn
        // arasındaki konuşma hiçbir parçada kalmıyordu.
        let merged = AudioUploadPlanner.merge([
            piece(index: 0, start: 0, segments: [
                TranscriptSegment(startSeconds: 90, endSeconds: 99, text: "eski cümle bitti")
            ]),
            piece(index: 1, start: 98.5, segments: [
                TranscriptSegment(startSeconds: 0, endSeconds: 2.9, text: "yeni bir konu açalım")
            ])
        ])
        #expect(merged.segments.map(\.text) == ["eski cümle bitti", "yeni bir konu açalım"])
    }

    @Test("Sınırı aşan segmentin yalnız yinelenen başı kırpılıyor")
    func repeatedHeadIsTrimmed() {
        let merged = AudioUploadPlanner.merge([
            piece(index: 0, start: 0, segments: [
                TranscriptSegment(startSeconds: 92, endSeconds: 99.9, text: "toplantıyı yarın saat onda yapalım")
            ]),
            piece(index: 1, start: 98.5, segments: [
                TranscriptSegment(startSeconds: 0.2, endSeconds: 4, text: "saat onda yapalım ve bütçeyi konuşalım")
            ])
        ])
        #expect(merged.text == "toplantıyı yarın saat onda yapalım ve bütçeyi konuşalım")
    }

    @Test("Önceki deşifre erken bitmişse bindirmedeki kısa segment korunuyor")
    func overlapSegmentKeptWhenPreviousEndedEarly() {
        // Önceki parçanın deşifresi 99,0'da bitiyor; segment 99,8'e kadar
        // sürüyor. Önceki parça bu konuşmayı yazmamış olabilir.
        let merged = AudioUploadPlanner.merge([
            piece(index: 0, start: 0, segments: [
                TranscriptSegment(startSeconds: 80, endSeconds: 99, text: "önceki konuşma")
            ]),
            piece(index: 1, start: 98.5, segments: [
                TranscriptSegment(startSeconds: 0.2, endSeconds: 1.3, text: "kısa ek söz")
            ])
        ])
        #expect(merged.segments.map(\.text) == ["önceki konuşma", "kısa ek söz"])
    }

    @Test("Tek sözcüklük tesadüfi eşleşme kırpılmıyor")
    func singleWordMatchIsNotTrimmed() {
        let result = AudioUploadPlanner.removingLeadingRepeat(of: ["tamam", "evet"], from: "Evet bunu yapalım")
        #expect(result == "Evet bunu yapalım")
    }

    @Test("Segmentin tamamı yinelenen tek sözcükse atılıyor")
    func wholeSingleWordRepeatIsRemoved() {
        #expect(AudioUploadPlanner.removingLeadingRepeat(of: ["tamam", "evet"], from: "Evet.") == "")
    }
}

// MARK: - Router (sahte motorlarla)

@Suite("Bulut yedeği — notlar, iptal ve 402")
struct BulutRouterTests {

    private func makeRouter(
        online: BulutFakeEngine,
        offline: BulutFakeEngine,
        networkOffline: Bool = false
    ) -> (ProcessingRouter, QuotaManager) {
        let quota = QuotaManager(storage: InMemoryQuotaStorage(initialSeconds: 3_600, bootstrapped: true))
        let router = ProcessingRouter(
            offlineEngine: offline,
            onlineEngine: online,
            quotaManager: quota,
            isOfflineUsable: { true },
            isNetworkOffline: { networkOffline }
        )
        return (router, quota)
    }

    @Test("Bulut denendikten sonra düşülürse 'ses cihazdan çıkmadı' YAZILMIYOR")
    func cloudFailureNoteMakesNoPrivacyClaim() async throws {
        let online = BulutFakeEngine(summary: "", failure: .aura(.cloudRateLimited(provider: "Groq")))
        let offline = BulutFakeEngine(summary: "### Cihaz\n**Ana Başlıklar**\n- madde")
        let (router, _) = makeRouter(online: online, offline: offline)

        let result = try await router.execute(request: makeRequest())
        let document = SummaryDocument.parse(result.summaryMarkdown)

        #expect(!result.summaryMarkdown.contains("cihazdan çıkmadı"))
        #expect(document.sections.last?.title == "Not")
        #expect(document.sections.last?.items.map(\.text) == [
            "Bulut işleme tamamlanamadı, bu özet cihaz içinde üretildi. Ses buluta gönderilmiş olabilir."
        ])
    }

    @Test("Ağ kesinlikle yokken gizlilik cümlesi korunuyor")
    func offlineNoteKeepsPrivacyClaim() async throws {
        let online = BulutFakeEngine(summary: "### Bulut")
        let offline = BulutFakeEngine(summary: "### Cihaz\n**Ana Başlıklar**\n- madde")
        let (router, _) = makeRouter(online: online, offline: offline, networkOffline: true)

        let result = try await router.execute(request: makeRequest())
        let document = SummaryDocument.parse(result.summaryMarkdown)

        #expect(online.calls.count == 0)
        #expect(document.sections.last?.items.map(\.text) == [
            "Buluta ulaşılamadı, bu özet cihaz içinde üretildi. Ses ve metin cihazdan çıkmadı."
        ])
    }

    @Test("402 kullanıcıya çıkıyor; cihaz içi motor çalışmıyor, dakika düşmüyor")
    func quotaExhaustionSurfaces() async {
        let online = BulutFakeEngine(summary: "", failure: .aura(.cloudQuotaExhausted))
        let offline = BulutFakeEngine(summary: "### Cihaz")
        let (router, quota) = makeRouter(online: online, offline: offline)

        await #expect(throws: AuraError.cloudQuotaExhausted) {
            _ = try await router.execute(request: makeRequest())
        }
        #expect(offline.calls.count == 0)
        #expect(quota.getRemainingSeconds(.offline) == 3_600)
        #expect(quota.getRemainingSeconds(.online) == 3_600)
    }

    @Test("Taşıma katmanından gelen iptal yedeğe düşmüyor")
    func transportCancellationIsNotFallenBack() async {
        let online = BulutFakeEngine(summary: "", failure: .transport(URLError.Code.cancelled.rawValue))
        let offline = BulutFakeEngine(summary: "### Cihaz")
        let (router, quota) = makeRouter(online: online, offline: offline)

        await #expect(throws: CancellationError.self) {
            _ = try await router.execute(request: makeRequest())
        }
        #expect(offline.calls.count == 0)
        #expect(quota.getRemainingSeconds(.offline) == 3_600)
    }
}

// MARK: - Ağa dokunan testler (tek, sıralı paket)

@Suite("Bulut motoru — ağ", .serialized)
struct BulutNetworkTests {

    // MARK: Yeniden deneme döngüsü

    @Test("503 toplam üç kez deneniyor, beklemeler 1 ve 2 saniye")
    func retriesTransientFailures() async {
        let calls = BulutCounter()
        let sleeps = BulutRecorder<Double>()
        BulutURLProtocol.setHandler { request in
            calls.increment()
            return (bulutResponse(503, for: request), Data())
        }
        defer { BulutURLProtocol.setHandler(nil) }

        await #expect(throws: AuraError.self) {
            _ = try await CloudHTTP.perform(
                URLRequest(url: proxyBase),
                session: BulutURLProtocol.makeSession(),
                provider: "Groq",
                sleep: { seconds in sleeps.append(seconds) }
            )
        }
        #expect(calls.count == 3)
        #expect(sleeps.values == [1, 2])
    }

    @Test("402 bir kez deneniyor ve kota hatası olarak çıkıyor")
    func quotaExhaustionIsNotRetried() async {
        let calls = BulutCounter()
        BulutURLProtocol.setHandler { request in
            calls.increment()
            return (bulutResponse(402, for: request), Data(#"{"error":{"message":"kota bitti"}}"#.utf8))
        }
        defer { BulutURLProtocol.setHandler(nil) }

        await #expect(throws: AuraError.cloudQuotaExhausted) {
            _ = try await CloudHTTP.perform(
                URLRequest(url: proxyBase),
                session: BulutURLProtocol.makeSession(),
                provider: "Groq",
                sleep: noSleep
            )
        }
        #expect(calls.count == 1)
    }

    @Test("Deneme numarası iş kimliği taşıyan isteklerde artıyor")
    func attemptHeaderIncrements() async throws {
        let attempts = BulutRecorder<String>()
        BulutURLProtocol.setHandler { request in
            attempts.append(request.value(forHTTPHeaderField: "X-Aura-Attempt") ?? "yok")
            let status = attempts.values.count < 3 ? 500 : 200
            return (bulutResponse(status, for: request), Data("{}".utf8))
        }
        defer { BulutURLProtocol.setHandler(nil) }

        var request = URLRequest(url: proxyBase)
        request.setValue("is-1", forHTTPHeaderField: "X-Aura-Job-Id")
        _ = try await CloudHTTP.perform(
            request,
            session: BulutURLProtocol.makeSession(),
            provider: "Groq",
            sleep: noSleep
        )
        #expect(attempts.values == ["1", "2", "3"])
    }

    @Test("İş kimliği olmayan isteğe deneme başlığı eklenmiyor")
    func noAttemptHeaderWithoutJob() async throws {
        let attempts = BulutRecorder<String>()
        BulutURLProtocol.setHandler { request in
            attempts.append(request.value(forHTTPHeaderField: "X-Aura-Attempt") ?? "yok")
            return (bulutResponse(200, for: request), Data("{}".utf8))
        }
        defer { BulutURLProtocol.setHandler(nil) }

        _ = try await CloudHTTP.perform(
            URLRequest(url: proxyBase),
            session: BulutURLProtocol.makeSession(),
            provider: "Groq",
            sleep: noSleep
        )
        #expect(attempts.values == ["yok"])
    }

    @Test("İptal edilen istek ağ hatası sayılmıyor ve yeniden denenmiyor")
    func cancelledRequestIsCancellation() async {
        let calls = BulutCounter()
        BulutURLProtocol.setHandler { _ in
            calls.increment()
            throw URLError(.cancelled)
        }
        defer { BulutURLProtocol.setHandler(nil) }

        await #expect(throws: CancellationError.self) {
            _ = try await CloudHTTP.perform(
                URLRequest(url: proxyBase),
                session: BulutURLProtocol.makeSession(),
                provider: "Groq",
                sleep: noSleep
            )
        }
        #expect(calls.count == 1)
    }

    // MARK: Deşifre

    @Test("Kimlik yoksa ses hazırlanmadan reddediliyor")
    func missingCredentialsBeforePreparation() async throws {
        let preparer = CountingPreparer()
        let client = CloudASRClient(
            builder: CloudRequestBuilder(route: .userProvidedKey, store: InMemoryCredentialStore()),
            session: BulutURLProtocol.makeSession(),
            preparer: preparer,
            retrySleep: noSleep
        )
        BulutURLProtocol.setHandler(nil)

        await #expect(throws: AuraError.cloudCredentialsMissing(provider: "groq")) {
            _ = try await client.transcribe(audioURL: URL(fileURLWithPath: "/tmp/yok.wav"), languageHint: nil)
        }
        // Uzun bir kaydı baştan sona AAC'ye kodlamak, sonucu belli bir iş için
        // dakikalarca pil demekti.
        #expect(preparer.calls.count == 0)
    }

    @Test("Çok parçalı yükleme tek iş kimliği, sıralı parça etiketi ve ilerleme taşıyor")
    func multipartUploadCarriesJobHeaders() async throws {
        let first = try makeTempFile()
        let second = try makeTempFile()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }

        let jobIDs = BulutRecorder<String>()
        let parts = BulutRecorder<String>()
        let uploadProgress = BulutRecorder<Double>()

        BulutURLProtocol.setHandler { request in
            jobIDs.append(request.value(forHTTPHeaderField: "X-Aura-Job-Id") ?? "")
            let part = request.value(forHTTPHeaderField: "X-Aura-Part") ?? ""
            parts.append(part)
            let body = part == "1/2"
                ? #"{"text":"birinci bölüm","language":"turkish","segments":[{"start":0,"end":5,"text":"birinci bölüm"}]}"#
                : #"{"text":"ikinci bölüm","language":"turkish","segments":[{"start":10,"end":15,"text":"ikinci bölüm"}]}"#
            return (bulutResponse(200, for: request), Data(body.utf8))
        }
        defer { BulutURLProtocol.setHandler(nil) }

        let client = CloudASRClient(
            builder: CloudRequestBuilder(
                route: .proxy(baseURL: proxyBase),
                store: InMemoryCredentialStore(sessionToken: "jeton")
            ),
            session: BulutURLProtocol.makeSession(),
            preparer: TwoPartPreparer(first: first, second: second),
            retrySleep: noSleep
        )

        let output = try await client.transcribe(
            audioURL: first,
            languageHint: nil,
            jobID: "is-42",
            progress: { value in uploadProgress.append(value) }
        )

        #expect(output.text == "birinci bölüm ikinci bölüm")
        #expect(jobIDs.values == ["is-42", "is-42"])
        #expect(parts.values == ["1/2", "2/2"])
        #expect(uploadProgress.values == [0, 0.5, 1])
    }

    // MARK: Özetleme

    @Test("Jeton sınırında kesilen özet ekranda görünen bir Not bölümü taşıyor")
    func truncationNoticeIsVisible() async throws {
        BulutURLProtocol.setHandler { request in
            let body = """
            {"id":"msg_3","stop_reason":"max_tokens",
             "content":[{"type":"text","text":"### Özet\\n**Ana Başlıklar**\\n- Yarım kalan"}]}
            """
            return (bulutResponse(200, for: request), Data(body.utf8))
        }
        defer { BulutURLProtocol.setHandler(nil) }

        let client = CloudLLMClient(
            builder: CloudRequestBuilder(
                route: .userProvidedKey,
                store: InMemoryCredentialStore(keys: [.anthropic: "sk-test"])
            ),
            session: BulutURLProtocol.makeSession(),
            retrySleep: noSleep
        )
        let summary = try await client.summarize(
            transcript: "uzun bir toplantı",
            template: .meetingNotes,
            language: "tr",
            durationSeconds: 3600
        )
        let document = SummaryDocument.parse(summary)

        // Eskiden `_( … )_` meta satırıydı; `meta` hiçbir görünümde çizilmiyor.
        #expect(document.meta == nil)
        #expect(document.sections.last?.title == "Not")
        #expect(document.sections.last?.items.map(\.text) == ["Özet jeton sınırına takıldı ve kısaltıldı."])
    }

    // MARK: Boru hattı

    private func makeEngine(fallback: (any LocalSummarizer)? = ExtractiveSummarizer()) -> OnlineProcessingEngine {
        let builder = CloudRequestBuilder(
            route: .proxy(baseURL: proxyBase),
            store: InMemoryCredentialStore(sessionToken: "jeton")
        )
        let session = BulutURLProtocol.makeSession()
        return OnlineProcessingEngine(
            asr: CloudASRClient(
                builder: builder,
                session: session,
                preparer: PassthroughUploadPreparer(),
                retrySleep: noSleep
            ),
            llm: CloudLLMClient(builder: builder, session: session, retrySleep: noSleep),
            fallbackSummarizer: fallback,
            // Testte konuşmacı modeli yok; kapalı tutup belirlenimli kılıyoruz.
            speakerLabeler: SpeakerLabeler(isEnabled: false)
        )
    }

    private func onlineRequest(audioURL: URL) -> ProcessingRequest {
        ProcessingRequest(
            audioFileURL: audioURL,
            durationSeconds: 300,
            mode: .onlineCloudFast,
            summaryTemplate: .meetingNotes
        )
    }

    @Test("Bulut motoru yükleme, ayrıştırma ve özet aşamalarını sırayla bildiriyor")
    func reportsStagesInOrder() async throws {
        let audioURL = try makeTempFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        BulutURLProtocol.setHandler { request in
            let body = (request.url?.path ?? "").contains("transcriptions") ? transcriptionJSON : messagesJSON
            return (bulutResponse(200, for: request), Data(body.utf8))
        }
        defer { BulutURLProtocol.setHandler(nil) }

        let events = BulutRecorder<StageEvent>()
        _ = try await makeEngine().process(
            request: onlineRequest(audioURL: audioURL),
            progress: { stage, value in events.append(StageEvent(stage: stage, value: value)) }
        )

        let recorded = events.values
        // Eskiden hiçbir şey bildirilmiyordu ve ekran "Cihaz içi
        // transkripsiyon %0"da donuk kalıyordu.
        #expect(recorded.first == StageEvent(stage: .uploading, value: 0))
        #expect(recorded.contains(StageEvent(stage: .uploading, value: 1)))
        #expect(recorded.contains { $0.stage == .diarizing })
        #expect(recorded.last == StageEvent(stage: .summarizing, value: 1))
        #expect(!recorded.contains { $0.stage == .transcribing })

        let order: [ProcessingStage: Int] = [.uploading: 0, .diarizing: 1, .summarizing: 2]
        let ranks = recorded.compactMap { order[$0.stage] }
        #expect(ranks == ranks.sorted())
    }

    @Test("Deşifre ve özet isteği aynı iş kimliğini taşıyor")
    func summaryShareJobIDWithTranscription() async throws {
        let audioURL = try makeTempFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let jobIDs = BulutRecorder<String>()
        let parts = BulutRecorder<String>()
        BulutURLProtocol.setHandler { request in
            jobIDs.append(request.value(forHTTPHeaderField: "X-Aura-Job-Id") ?? "")
            parts.append(request.value(forHTTPHeaderField: "X-Aura-Part") ?? "")
            let body = (request.url?.path ?? "").contains("transcriptions") ? transcriptionJSON : messagesJSON
            return (bulutResponse(200, for: request), Data(body.utf8))
        }
        defer { BulutURLProtocol.setHandler(nil) }

        _ = try await makeEngine().process(request: onlineRequest(audioURL: audioURL))

        #expect(parts.values == ["1/1", "summary"])
        #expect(Set(jobIDs.values).count == 1)
        #expect(jobIDs.values.first?.isEmpty == false)
    }

    @Test("Özetleme sırasında iptal yedek özete dönüşmüyor")
    func cancellationDuringSummaryIsNotSwallowed() async throws {
        let audioURL = try makeTempFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        BulutURLProtocol.setHandler { request in
            if (request.url?.path ?? "").contains("transcriptions") {
                return (bulutResponse(200, for: request), Data(transcriptionJSON.utf8))
            }
            // "VAZGEÇ": URLSession iptal edilen isteği bu hatayla bitiriyor.
            throw URLError(.cancelled)
        }
        defer { BulutURLProtocol.setHandler(nil) }

        let fallback = CountingSummarizer()
        await #expect(throws: CancellationError.self) {
            _ = try await makeEngine(fallback: fallback).process(request: onlineRequest(audioURL: audioURL))
        }
        // Eskiden genel `catch` iptali de yakalıyor, yedek özet üretiliyor ve
        // router bulut dakikasını düşüyordu.
        #expect(fallback.calls.count == 0)
    }

    @Test("Bulut özetleme hatasında yedek not ekranda görünen bir bölüm")
    func summaryFallbackNoteIsVisible() async throws {
        let audioURL = try makeTempFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }

        BulutURLProtocol.setHandler { request in
            if (request.url?.path ?? "").contains("transcriptions") {
                return (bulutResponse(200, for: request), Data(transcriptionJSON.utf8))
            }
            return (bulutResponse(400, for: request), Data(#"{"error":{"message":"bozuk istek"}}"#.utf8))
        }
        defer { BulutURLProtocol.setHandler(nil) }

        let fallback = CountingSummarizer()
        let result = try await makeEngine(fallback: fallback).process(request: onlineRequest(audioURL: audioURL))
        let document = SummaryDocument.parse(result.summaryMarkdown)

        #expect(fallback.calls.count == 1)
        #expect(document.meta == nil)
        #expect(document.sections.last?.title == "Not")
        let note = document.sections.last?.items.first?.text ?? ""
        #expect(note.hasPrefix("Bulut özetleme başarısız oldu, cihaz içi özet kullanıldı:"))
    }

    // MARK: Kurumsal uç nokta

    @Test("Kurumsal anahtar reddinde sunucunun düz dizge gerekçesi gösteriliyor")
    func enterpriseRejectionShowsServerText() async throws {
        BulutURLProtocol.setHandler { request in
            (bulutResponse(400, for: request), Data(#"{"error":"Anahtar biçimi geçersiz."}"#.utf8))
        }
        defer { BulutURLProtocol.setHandler(nil) }

        let provisioner = try #require(ProxyEnterpriseProvisioner(
            route: .proxy(baseURL: URL(string: "https://api.auravoice.app")!),
            store: InMemoryCredentialStore(sessionToken: "oturum-jetonu"),
            session: BulutURLProtocol.makeSession()
        ))
        let result = try await provisioner.submit(key: "sk-ant-gecersiz", provider: .anthropic)

        guard case let .rejected(message) = result else {
            Issue.record("Reddedilmesi beklenirdi, sonuç: \(result)")
            return
        }
        #expect(message.contains("Anahtar biçimi geçersiz."))
        // Gerekçe yerine çıplak durum kodu gösterilmemeli.
        #expect(!message.contains("HTTP 400"))
    }
}
