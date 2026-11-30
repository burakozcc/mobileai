//
//  FaturalamaTekillestirmeTests.swift
//  AuraVoiceTests
//
//  Aynı kaydın iki kez faturalanmaması.
//
//  Senaryo: router sonucu üretip dakikayı düşüyor, not kalıcılaşmadan
//  uygulama ölüyor; açılış kurtarması notu `.failed` yapıyor ve kullanıcı
//  yeniden işliyor. Eskiden aynı kayıt için dakika İKİNCİ KEZ düşüyordu.
//
//  Ürün kararı: yalnızca aynı kaydın İKİNCİ BAŞARILI faturalanması engelleniyor.
//  Başarısız ilk denemeden sonraki tekrar zaten faturalanmamıştı ve normal
//  faturalanmalı.
//
//  Beklenen değerler elle hesaplandı: 10 saniyelik kayıt 6 saniyelik artışa
//  yukarı yuvarlanınca 12 saniye düşüyor.
//

import Testing
import Foundation
@testable import AuraVoice

// MARK: - Yardımcılar

/// Çıktısı varsa onu döner, yoksa hata fırlatır.
private struct TekilStubEngine: ProcessingEngineProtocol {
    let output: ProcessingResult?
    var error: AuraError = .engineFailure("stub başarısız")

    func process(request: ProcessingRequest) async throws -> ProcessingResult {
        guard let output else { throw error }
        return output
    }
}

private func stubResult(_ transcript: String = "transkript") -> ProcessingResult {
    ProcessingResult(
        rawTranscript: transcript,
        summaryMarkdown: "### Özet\n- Madde",
        detectedLanguage: "tr",
        usedMinutes: 0,
        processingTimeSeconds: 0
    )
}

/// Gerçek kayıtların adlandırmasıyla (`rec_<UUID>.wav`) aynı biçimde bir istek.
private func recording(
    _ fileName: String,
    mode: ProcessingMode = .offlineZeroCloud,
    seconds: Double = 10
) -> ProcessingRequest {
    ProcessingRequest(
        audioFileURL: URL(fileURLWithPath: "/tmp/Recordings/\(fileName)"),
        durationSeconds: seconds,
        mode: mode,
        summaryTemplate: .meetingNotes
    )
}

private func makeQuota(
    offlineSeconds: Double = 600,
    onlineSeconds: Double = 600,
    ledger: (any BilledNoteLedgerStorage)? = InMemoryBilledNoteLedgerStorage()
) -> QuotaManager {
    QuotaManager(
        storage: InMemoryQuotaStorage(
            offlineSeconds: offlineSeconds,
            onlineSeconds: onlineSeconds,
            bootstrapped: true
        ),
        billingLedger: ledger
    )
}

private func makeRouter(
    quota: QuotaManager,
    offline: TekilStubEngine = TekilStubEngine(output: stubResult("cihaz içi")),
    online: TekilStubEngine = TekilStubEngine(output: stubResult("bulut"))
) -> ProcessingRouter {
    ProcessingRouter(
        offlineEngine: offline,
        onlineEngine: online,
        quotaManager: quota,
        isOfflineUsable: { true },
        isNetworkOffline: { false }
    )
}

// MARK: - Yönlendirici üzerinden

@Suite("Faturalama tekilleştirmesi")
struct FaturalamaTekillestirmeTests {

    @Test("Aynı kayıt ikinci kez başarıyla işlenince dakika ikinci kez düşmez")
    func secondSuccessfulRunIsNotBilled() async throws {
        let quota = makeQuota()
        let router = makeRouter(quota: quota)

        let first = try await router.execute(request: recording("rec_A.wav"))
        #expect(abs(quota.getRemainingSeconds(.offline) - 588) < 0.001)
        #expect(abs(first.usedMinutes - 0.2) < 0.0001)

        // Uygulama not yazılmadan öldü; kullanıcı aynı kaydı yeniden işliyor.
        let second = try await router.execute(request: recording("rec_A.wav"))
        #expect(second.rawTranscript == "cihaz içi")
        #expect(abs(quota.getRemainingSeconds(.offline) - 588) < 0.001)
        // Sonuç "bu işlem için düşülen dakika"yı dürüstçe sıfır gösteriyor.
        #expect(second.usedMinutes == 0)
        // Sunucuya bildirilecek tüketim de bir kez ilerledi.
        #expect(abs(quota.consumedTotalSeconds(.offline) - 12) < 0.001)
    }

    @Test("Başarısız ilk denemeden sonraki tekrar bir kez faturalanır")
    func retryAfterFailureIsBilledOnce() async throws {
        let quota = makeQuota()
        let failing = makeRouter(quota: quota, offline: TekilStubEngine(output: nil))
        let working = makeRouter(quota: quota)

        await #expect(throws: AuraError.engineFailure("stub başarısız")) {
            _ = try await failing.execute(request: recording("rec_B.wav"))
        }
        // Başarısız deneme ne bakiyeye ne deftere dokundu.
        #expect(abs(quota.getRemainingSeconds(.offline) - 600) < 0.001)
        #expect(!quota.hasBilled("audio:rec_B.wav"))

        _ = try await working.execute(request: recording("rec_B.wav"))
        #expect(abs(quota.getRemainingSeconds(.offline) - 588) < 0.001)
        #expect(quota.hasBilled("audio:rec_B.wav"))

        // Ardından gelen ikinci BAŞARILI işleme artık faturalanmıyor.
        _ = try await working.execute(request: recording("rec_B.wav"))
        #expect(abs(quota.getRemainingSeconds(.offline) - 588) < 0.001)
    }

    @Test("Farklı kayıtlar ayrı ayrı faturalanır")
    func distinctRecordingsAreBilledSeparately() async throws {
        let quota = makeQuota()
        let router = makeRouter(quota: quota)

        _ = try await router.execute(request: recording("rec_C1.wav"))
        _ = try await router.execute(request: recording("rec_C2.wav"))

        #expect(abs(quota.getRemainingSeconds(.offline) - 576) < 0.001)
    }

    @Test("Faturalanmış kaydın yeniden işlenmesi bakiye bitmişken de reddedilmez")
    func alreadyBilledRecordingBypassesQuotaGate() async throws {
        // 12 saniyelik bakiye tam bir kayda yetiyor ve sonra sıfırlanıyor.
        let quota = makeQuota(offlineSeconds: 12)
        let router = makeRouter(quota: quota)

        _ = try await router.execute(request: recording("rec_D.wav"))
        #expect(quota.getRemainingSeconds(.offline) == 0)

        // Dakikası ödenmiş kayıt "dakikan yetmiyor" ile reddedilmiyor.
        let again = try await router.execute(request: recording("rec_D.wav"))
        #expect(again.rawTranscript == "cihaz içi")
        #expect(quota.getRemainingSeconds(.offline) == 0)

        // Yeni bir kayıt için kapı olduğu gibi duruyor.
        await #expect(throws: AuraError.insufficientQuota(
            requiredSeconds: 10, availableSeconds: 0, lane: .offline
        )) {
            _ = try await router.execute(request: recording("rec_E.wav"))
        }
    }

    @Test("Cihaz içinde ödenmiş kayıt bulutta yeniden işlenince bulut dakikası düşmez")
    func billingIsLaneIndependent() async throws {
        let quota = makeQuota()
        let router = makeRouter(quota: quota)

        _ = try await router.execute(request: recording("rec_F.wav", mode: .offlineZeroCloud))
        let cloud = try await router.execute(request: recording("rec_F.wav", mode: .onlineCloudFast))

        #expect(cloud.rawTranscript == "bulut")
        #expect(abs(quota.getRemainingSeconds(.offline) - 588) < 0.001)
        #expect(abs(quota.getRemainingSeconds(.online) - 600) < 0.001)
    }

    @Test("Defter okunamıyorsa eski davranış: her başarılı işleme faturalanır")
    func unreadableLedgerFallsBackToBilling() async throws {
        // Okunamayan defteri "zaten ödendi" saymak, kanıtı olmayan bedava
        // işleme olurdu.
        let ledger = InMemoryBilledNoteLedgerStorage(readsFail: true)
        let quota = makeQuota(ledger: ledger)
        let router = makeRouter(quota: quota)

        _ = try await router.execute(request: recording("rec_G.wav"))
        _ = try await router.execute(request: recording("rec_G.wav"))

        #expect(abs(quota.getRemainingSeconds(.offline) - 576) < 0.001)
    }

    @Test("Okunamayan defterin üzerine boş defter yazılmaz")
    func unreadableLedgerIsNotOverwritten() async throws {
        let ledger = InMemoryBilledNoteLedgerStorage()
        let quota = makeQuota(ledger: ledger)
        let router = makeRouter(quota: quota)

        _ = try await router.execute(request: recording("rec_H1.wav"))

        // Keychain geçici olarak okunamıyor (kilitli cihaz) ve bu sırada başka
        // bir kayıt işleniyor. Defterin üzerine yazılsaydı rec_H1 kaybolurdu.
        ledger.setReadsFail(true)
        _ = try await router.execute(request: recording("rec_H2.wav"))
        ledger.setReadsFail(false)

        #expect(quota.hasBilled("audio:rec_H1.wav"))
        _ = try await router.execute(request: recording("rec_H1.wav"))
        #expect(abs(quota.getRemainingSeconds(.offline) - 576) < 0.001)
    }

    @Test("Defter bağlı değilse tekilleştirme yapılmaz")
    func noLedgerMeansNoDeduplication() async throws {
        // Defter yalnızca `QuotaManager.shared`a bağlı. Enjekte edilmemiş
        // yöneticide davranış bu sürümden öncekiyle aynı kalmalı.
        let quota = makeQuota(ledger: nil)
        let router = makeRouter(quota: quota)

        _ = try await router.execute(request: recording("rec_I.wav"))
        _ = try await router.execute(request: recording("rec_I.wav"))

        #expect(abs(quota.getRemainingSeconds(.offline) - 576) < 0.001)
        #expect(!quota.hasBilled("audio:rec_I.wav"))
    }

    @Test("Anahtar klasörden bağımsız, yalnızca ses dosyasının adı")
    func billingKeyUsesFileNameOnly() {
        // Uygulama kapsayıcısının yolu güncellemeyle değişebiliyor; aynı not
        // farklı bir klasör yoluyla gelse de aynı anahtarı üretmeli.
        let old = ProcessingRequest(
            audioFileURL: URL(fileURLWithPath: "/eski/kapsayici/Recordings/rec_J.wav"),
            durationSeconds: 10,
            mode: .offlineZeroCloud,
            summaryTemplate: .meetingNotes
        )
        let new = ProcessingRequest(
            audioFileURL: URL(fileURLWithPath: "/yeni/kapsayici/Recordings/rec_J.wav"),
            durationSeconds: 10,
            mode: .onlineCloudFast,
            summaryTemplate: .quickNotes
        )

        #expect(ProcessingRouter.billingKey(for: old) == "audio:rec_J.wav")
        #expect(ProcessingRouter.billingKey(for: new) == "audio:rec_J.wav")
    }
}

// MARK: - Yönetici ve defter

@Suite("Faturalanmış kayıt defteri")
struct FaturalanmisKayitDefteriTests {

    @Test("Düşüm başarısız olursa defter girdisi geri alınır")
    func failedDeductionRollsBackLedgerEntry() {
        let quota = makeQuota(offlineSeconds: 10)

        #expect(throws: AuraError.insufficientQuota(
            requiredSeconds: 30, availableSeconds: 10, lane: .offline
        )) {
            try quota.deductUsageOnce(durationSeconds: 30, lane: .offline, billingKey: "audio:rec_K.wav")
        }

        // Sonuç kullanıcıya verilmedi; bir sonraki deneme faturalanabilmeli.
        #expect(!quota.hasBilled("audio:rec_K.wav"))
        #expect(quota.getRemainingSeconds(.offline) == 10)
    }

    @Test("İkinci çağrı hiçbir şeye dokunmadan false döner")
    func secondCallReturnsFalse() throws {
        let quota = makeQuota()

        let first = try quota.deductUsageOnce(durationSeconds: 60, lane: .online, billingKey: "audio:rec_L.wav")
        let second = try quota.deductUsageOnce(durationSeconds: 60, lane: .online, billingKey: "audio:rec_L.wav")

        #expect(first)
        #expect(!second)
        #expect(abs(quota.getRemainingSeconds(.online) - 540) < 0.001)
        #expect(abs(quota.consumedTotalSeconds(.online) - 60) < 0.001)
    }

    @Test("Defter yazılamıyorsa düşüm yine yapılır")
    func ledgerWriteFailureStillBills() throws {
        // Defter yazılamadı diye faturalamayı atlamak, Keychain arızasında
        // her kaydı bedava yapmak olurdu.
        let ledger = InMemoryBilledNoteLedgerStorage(writesFail: true)
        let quota = makeQuota(ledger: ledger)

        let charged = try quota.deductUsageOnce(durationSeconds: 60, lane: .offline, billingKey: "audio:rec_M.wav")

        #expect(charged)
        #expect(abs(quota.getRemainingSeconds(.offline) - 540) < 0.001)
    }

    @Test("Sınır aşılınca en eski girdi düşer")
    func ledgerEvictsOldestBeyondCapacity() {
        let ledger = BilledNoteLedger()
            .recording("k1", capacity: 3)
            .recording("k2", capacity: 3)
            .recording("k3", capacity: 3)
            .recording("k4", capacity: 3)

        #expect(ledger.keys == ["k2", "k3", "k4"])
        #expect(!ledger.contains("k1"))
    }

    @Test("Var olan anahtar ikinci kez eklenmez, sıra korunur")
    func recordingExistingKeyIsNoOp() {
        let ledger = BilledNoteLedger(keys: ["k1", "k2"]).recording("k1")
        #expect(ledger.keys == ["k1", "k2"])
    }

    @Test("Sıfır sınır yeni anahtarı silmez")
    func zeroCapacityKeepsNewestKey() {
        let ledger = BilledNoteLedger(keys: ["k1"]).recording("k2", capacity: 0)
        #expect(ledger.keys == ["k2"])
    }

    @Test("Varsayılan sınır 500 girdi")
    func defaultCapacityIs500() {
        var ledger = BilledNoteLedger()
        for index in 0..<501 {
            ledger = ledger.recording("k\(index)")
        }
        #expect(ledger.keys.count == 500)
        #expect(ledger.keys.first == "k1")
        #expect(ledger.keys.last == "k500")
    }
}
