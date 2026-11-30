//
//  KayitOturumTests.swift
//  AuraVoiceTests
//
//  Kayıt ekranının akışı (`RecordingSessionModel`): durdurma tek seferlik mi,
//  silme süren işlemeyi iptal ediyor mu, başlamayan kayıt "işlenemedi" gibi
//  sunuluyor mu. Mikrofon, model ve ağ YOK: kaydı durduran kapanış ve işleme
//  motoru sahte.
//

import Foundation
import Testing
@testable import AuraVoice

// MARK: - Sahteler

/// Sahte işlemcinin ne gördüğünü kaydeder. `Processor` `@Sendable` olduğu
/// için durum bir aktörde.
private actor KayitIslemciSondasi {
    private(set) var requests: [ProcessingRequest] = []
    private(set) var started = false
    private(set) var released = false
    private(set) var sawCancellation = false
    private(set) var callCount = 0

    func begin(_ request: ProcessingRequest) {
        requests.append(request)
        started = true
        callCount += 1
    }

    func release() { released = true }

    func noteCancellation(_ cancelled: Bool) { sawCancellation = cancelled }
}

/// `onFinish` çağrılarının kaydı.
@MainActor
private final class KayitBitisKaydi {
    var outcomes: [RecordingOutcome?] = []
}

private func kayitSonucu() -> ProcessingResult {
    ProcessingResult(
        rawTranscript: "deşifre",
        summaryMarkdown: "özet",
        detectedLanguage: "tr",
        usedMinutes: 1,
        processingTimeSeconds: 0
    )
}

/// Koşul doğru olana kadar kısa aralıklarla bekler (en çok ~2 sn).
private func kayitBekle(_ condition: @Sendable () async -> Bool) async {
    for _ in 0..<400 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

// MARK: - Testler

@Suite("Kayıt oturumu akışı")
@MainActor
struct KayitOturumTests {

    private func makeModel(
        repository: InMemoryNoteRepository,
        log: KayitBitisKaydi,
        processor: @escaping RecordingSessionModel.Processor
    ) -> RecordingSessionModel {
        RecordingSessionModel(
            intent: RecordingIntent(mode: .offlineZeroCloud, template: .meetingNotes),
            repository: repository,
            processor: processor,
            onFinish: { log.outcomes.append($0) }
        )
    }

    /// Diskte var olmayan ama adı benzersiz bir kayıt yolu. Model yalnızca
    /// dosya ADINI nota yazıyor; sahte işlemci dosyayı açmıyor.
    private func fakeRecordingURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("kayit_\(UUID().uuidString).wav")
    }

    @Test("İkinci durdurma yok sayılıyor; ekran bir kez, sonuçla kapanıyor")
    func secondStopIsIgnored() async {
        // Kota otomatik durdurması durdurmanın kendi süre yayınıyla yeniden
        // tetikleniyordu; ikinci çağrı "kayıt yok" dalına düşüp ekranı işleme
        // sürerken kapatıyor, iş bitince `onFinish` bir kez daha geliyordu.
        let repository = InMemoryNoteRepository()
        let log = KayitBitisKaydi()
        let probe = KayitIslemciSondasi()
        let model = makeModel(repository: repository, log: log) { request, _ in
            await probe.begin(request)
            return kayitSonucu()
        }
        model.recordingStarted()

        let url = fakeRecordingURL()
        var stopCalls = 0
        let first = model.stopAndProcess(
            template: .meetingNotes,
            title: "Toplantı",
            stopRecorder: { stopCalls += 1; return (url, 42) },
            waveformPreview: { [0.2, 0.9, 0.4] }
        )
        let second = model.stopAndProcess(
            template: .meetingNotes,
            title: "Toplantı",
            stopRecorder: { stopCalls += 1; return (nil, 0) },
            waveformPreview: { [] }
        )

        #expect(first)
        #expect(!second)
        #expect(stopCalls == 1)
        #expect(model.phase == .processing)

        await model.waitUntilIdle()

        #expect(log.outcomes.count == 1)
        let note = log.outcomes.compactMap { $0 }.first?.note
        #expect(note?.processingState == .ready)
        #expect(note?.summaryMarkdown == "özet")
        #expect(note?.durationSeconds == 42)
        #expect(note?.audioFileName == url.lastPathComponent)
        #expect(note?.waveformPreview == [0.2, 0.9, 0.4])
        #expect(await probe.callCount == 1)
        #expect(await probe.requests.first?.durationSeconds == 42)
        #expect(await probe.requests.first?.mode == .offlineZeroCloud)
        // Not işlemeden ÖNCE yazıldı: çökme olsa bile kayıt listede kalırdı.
        #expect(await repository.all().count == 1)
    }

    @Test("Bir saniyeden kısa kayıt not olmadan, bir kez kapanıyor")
    func shortRecordingClosesWithoutNote() async throws {
        let repository = InMemoryNoteRepository()
        let log = KayitBitisKaydi()
        let model = makeModel(repository: repository, log: log) { _, _ in kayitSonucu() }
        model.recordingStarted()

        let url = fakeRecordingURL()
        try Data([0, 1, 2, 3]).write(to: url)

        let started = model.stopAndProcess(
            template: .quickNotes,
            title: "Kısa",
            stopRecorder: { (url, 0.4) },
            waveformPreview: { [] }
        )
        await model.waitUntilIdle()

        #expect(started)
        #expect(model.isClosed)
        #expect(log.outcomes.count == 1)
        #expect(log.outcomes.allSatisfy { $0 == nil })
        #expect(await repository.all().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Sil ve çık, süren işlemeyi iptal ediyor; biten iş notu geri getirmiyor")
    func discardCancelsRunningProcessing() async {
        // Onay penceresi açıkken kota durdurması geldi ve işleme başladı.
        // Eskiden silme işlemeyi iptal etmiyordu: iş bitince dakika düşülüyor
        // ve Dashboard silinen notu sesi olmadan geri getiriyordu.
        let repository = InMemoryNoteRepository()
        let log = KayitBitisKaydi()
        let probe = KayitIslemciSondasi()
        let model = makeModel(repository: repository, log: log) { request, _ in
            await probe.begin(request)
            // İptali kendi hata tipine saran motorları taklit ediyor: iptali
            // görmezden gelip sonuç döndürüyor.
            while !(await probe.released) {
                try? await Task.sleep(for: .milliseconds(5))
            }
            await probe.noteCancellation(Task.isCancelled)
            return kayitSonucu()
        }
        model.recordingStarted()
        model.stopAndProcess(
            template: .meetingNotes,
            title: "Toplantı",
            stopRecorder: { (self.fakeRecordingURL(), 30) },
            waveformPreview: { [] }
        )

        await kayitBekle { await probe.started }
        #expect(await probe.started)

        model.discardAndClose()
        await probe.release()
        await model.waitUntilIdle()

        #expect(await probe.sawCancellation)
        #expect(log.outcomes.count == 1)
        #expect(log.outcomes.allSatisfy { $0 == nil })
        #expect(await repository.all().isEmpty)
        #expect(model.isClosed)
    }

    @Test("İşleme hatası notu .failed bırakıyor; tekrar dene bir kez kapanıyor")
    func failureThenRetry() async {
        let repository = InMemoryNoteRepository()
        let log = KayitBitisKaydi()
        let probe = KayitIslemciSondasi()
        let model = makeModel(repository: repository, log: log) { request, _ in
            await probe.begin(request)
            if await probe.callCount == 1 {
                throw AuraError.engineFailure("deneme")
            }
            return kayitSonucu()
        }
        model.recordingStarted()
        model.stopAndProcess(
            template: .meetingNotes,
            title: "Toplantı",
            stopRecorder: { (self.fakeRecordingURL(), 12) },
            waveformPreview: { [] }
        )
        await model.waitUntilIdle()

        guard case .processingFailed = model.phase else {
            Issue.record("Faz processingFailed olmalıydı: \(model.phase)")
            return
        }
        #expect(log.outcomes.isEmpty)
        #expect(model.pendingNote?.processingState == .failed)
        #expect(await repository.all().first?.processingState == .failed)

        // Çift dokunuş iki işleme (ve iki kota düşümü) başlatmamalı.
        model.retry()
        model.retry()
        await model.waitUntilIdle()

        #expect(await probe.callCount == 2)
        #expect(log.outcomes.count == 1)
        #expect(log.outcomes.compactMap { $0 }.first?.note.processingState == .ready)
    }

    @Test("VAZGEÇ notu .failed bırakıyor ve ekranı kapatmıyor")
    func cancelKeepsFailedNote() async {
        let repository = InMemoryNoteRepository()
        let log = KayitBitisKaydi()
        let probe = KayitIslemciSondasi()
        let model = makeModel(repository: repository, log: log) { request, _ in
            await probe.begin(request)
            try await Task.sleep(for: .seconds(60))
            return kayitSonucu()
        }
        model.recordingStarted()
        model.stopAndProcess(
            template: .meetingNotes,
            title: "Toplantı",
            stopRecorder: { (self.fakeRecordingURL(), 20) },
            waveformPreview: { [] }
        )
        await kayitBekle { await probe.started }

        model.cancelProcessing()
        await model.waitUntilIdle()

        guard case .processingFailed = model.phase else {
            Issue.record("Faz processingFailed olmalıydı: \(model.phase)")
            return
        }
        #expect(!model.isClosed)
        #expect(log.outcomes.isEmpty)
        #expect(await repository.all().first?.processingState == .failed)
    }

    @Test("Başlamayan kayıt not taşımayan ayrı bir fazda")
    func startFailureHasNoNote() {
        // Mikrofon izni reddedildiğinde ekran "kayıt notlarına kaydedildi"
        // diyordu; tek `.failed` fazı iki ayrı durumu taşıyordu.
        let log = KayitBitisKaydi()
        let model = makeModel(repository: InMemoryNoteRepository(), log: log) { _, _ in kayitSonucu() }

        model.startFailed(.microphoneDenied)

        #expect(model.phase == .couldNotStart(.microphoneDenied))
        #expect(model.pendingNote == nil)
        #expect(!model.phase.isCapturing)

        // Bu fazda durdurma ve tekrar deneme hiçbir şey yapmamalı.
        var stopCalls = 0
        let stopped = model.stopAndProcess(
            template: .meetingNotes,
            title: "x",
            stopRecorder: { stopCalls += 1; return (nil, 0) },
            waveformPreview: { [] }
        )
        model.retry()
        #expect(!stopped)
        #expect(stopCalls == 0)
        #expect(model.phase == .couldNotStart(.microphoneDenied))

        model.closeWithoutSaving()
        model.closeWithoutSaving()
        #expect(log.outcomes.count == 1)
    }

    @Test("Başlatma hatası türü hatadan doğru çıkarılıyor")
    func startFailureClassification() {
        #expect(RecordingStartFailure(error: AuraError.microphonePermissionDenied) == .microphoneDenied)

        let engine = RecordingStartFailure(error: AuraError.audioEngineFailure("rota yok"))
        guard case .engine = engine else {
            Issue.record("Motor hatası .engine olmalıydı: \(engine)")
            return
        }
        #expect(!engine.message.isEmpty)
    }

    @Test("Duraklama yalnızca canlı fazlarda faza yansıyor")
    func pauseSyncOnlyWhileCapturing() {
        let model = makeModel(repository: InMemoryNoteRepository(), log: KayitBitisKaydi()) { _, _ in kayitSonucu() }

        // Hazırlanırken gelen duraklama fazı değiştirmemeli.
        model.syncPaused(true)
        #expect(model.phase == .preparing)

        model.recordingStarted()
        model.syncPaused(true)
        #expect(model.phase == .paused)
        model.syncPaused(false)
        #expect(model.phase == .recording)

        // Durdurma servis tarafında "duraklatılmadı" yayınlıyor; işleme
        // fazındayken onu "devam etti" sanmak ekranı KAYDEDİLİYOR'a çevirirdi.
        model.stopAndProcess(
            template: .meetingNotes,
            title: "x",
            stopRecorder: { (nil, 0) },
            waveformPreview: { [] }
        )
        model.syncPaused(false)
        #expect(model.phase != .recording)
    }
}
