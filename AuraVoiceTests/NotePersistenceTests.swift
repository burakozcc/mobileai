//
//  NotePersistenceTests.swift
//  AuraVoiceTests
//
//  Kaydın işleme başarısız olduğunda kaybolmaması.
//
//  Eskiden ses dosyası "kullanıcı tekrar denesin diye" korunuyordu ama hiçbir
//  NoteEntity onu referans etmediği için bir sonraki açılışta yetim temizliği
//  siliyordu. Uçakta işleme patlayan kullanıcı uygulamayı kapatıp açtığında
//  kaydını bulamıyordu.
//

import Testing
import Foundation
import SwiftData
@testable import AuraVoice

// MARK: - Yalıtım

/// Kendi geçici ses dizini olan, ortak "aktif kayıt" işaretine bakmayan depo.
///
/// Bu dosyadaki paketler eskiden GERÇEK `Documents/Recordings` dizinini ve
/// App Group'taki ortak işareti kullanıyordu. Swift Testing paketleri paralel
/// koşturduğu için birinin temizliği diğerinin dosyasını siliyor, biri
/// diğerinin işaretini eziyordu — kodla ilgisi olmayan kırmızı CI.
private func makeIsolatedManager(
    activeRecording: @escaping @Sendable () -> String? = { nil }
) async throws -> (manager: DatabaseManager, directory: URL) {
    let manager = DatabaseManager(modelContainer: try AuraModelContainer.inMemory())
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("NotePersistence-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    await manager.useIsolatedEnvironment(
        recordingsDirectory: directory,
        activeRecording: activeRecording
    )
    return (manager, directory)
}

// MARK: - İşleme durumu

@Suite("Not işleme durumu")
struct NoteProcessingStateTests {

    private func note(
        state: NoteProcessingState,
        reason: String? = nil,
        summary: String = "### Başlık\n- Gerçek özet maddesi"
    ) -> NoteSummary {
        NoteSummary(
            title: "Toplantı",
            durationSeconds: 600,
            mode: .offlineZeroCloud,
            template: .meetingNotes,
            summaryMarkdown: summary,
            rawTranscript: "metin",
            processingState: state,
            failureReason: reason
        )
    }

    @Test("Yalnızca hazır not tamamlanmış sayılır", arguments: zip(
        [NoteProcessingState.processing, .failed, .ready],
        [true, true, false]
    ))
    func pendingFlag(state: NoteProcessingState, isPending: Bool) {
        #expect(state.isPending == isPending)
    }

    @Test("İşlenen notun önizlemesi durumu anlatıyor")
    func processingPreview() {
        #expect(note(state: .processing).previewLine.contains("hazırlanıyor"))
    }

    @Test("Başarısız notun önizlemesi sebebi gösteriyor")
    func failedPreviewShowsReason() {
        let preview = note(state: .failed, reason: "Cihaz içi model indirilmemiş").previewLine
        #expect(preview == "Cihaz içi model indirilmemiş")
    }

    @Test("Sebep yoksa yine de eyleme dönük bir metin var")
    func failedPreviewFallsBack() {
        #expect(!note(state: .failed).previewLine.isEmpty)
    }

    @Test("Hazır notun önizlemesi özetten geliyor")
    func readyPreviewUsesSummary() {
        // Boş özet metnine düşmemeli: durum alanı önizlemeyi ele geçirmiyor.
        #expect(note(state: .ready).previewLine == "Gerçek özet maddesi")
    }

    @Test("Varsayılan durum hazır — eski çağrı noktaları bozulmuyor")
    func defaultStateIsReady() {
        let legacy = NoteSummary(
            title: "Eski not",
            durationSeconds: 60,
            mode: .onlineCloudFast,
            template: .quickNotes,
            summaryMarkdown: "### X\n- y",
            rawTranscript: "z"
        )
        #expect(legacy.processingState == .ready)
        #expect(legacy.failureReason == nil)
    }
}

// MARK: - Kalıcılık

@Suite("Durum kalıcılığı", .serialized)
struct NoteStatePersistenceTests {

    private func makeManager() throws -> DatabaseManager {
        DatabaseManager(modelContainer: try AuraModelContainer.inMemory())
    }

    private func pendingNote(fileName: String) -> NoteSummary {
        NoteSummary(
            title: "Yarım kalan toplantı",
            durationSeconds: 2_700,
            mode: .offlineZeroCloud,
            template: .meetingNotes,
            summaryMarkdown: "",
            rawTranscript: "",
            audioFileName: fileName,
            processingState: .processing
        )
    }

    @Test("İşleme durumu ve sebebi diskten geri okunuyor")
    func stateSurvivesRoundTrip() async throws {
        let manager = try makeManager()
        var note = pendingNote(fileName: "rec_a.wav")
        note.processingState = .failed
        note.failureReason = "Bağlantı yok"

        _ = try await manager.insert(note)
        let stored = try await manager.all().first

        #expect(stored?.processingState == .failed)
        #expect(stored?.failureReason == "Bağlantı yok")
    }

    @Test("Aynı kimlikle ikinci yazma yeni not üretmiyor")
    func retryUpsertsRatherThanDuplicating() async throws {
        // Kayıt ekranı notu önce `.processing` olarak yazıyor, sonra sonucu
        // aynı kimlikle üzerine yazıyor. Bu upsert olmasaydı her kayıt iki not
        // bırakırdı.
        let manager = try makeManager()
        var note = pendingNote(fileName: "rec_b.wav")

        _ = try await manager.insert(note)
        note.processingState = .ready
        note.summaryMarkdown = "### Özet\n- madde"
        _ = try await manager.insert(note)

        let all = try await manager.all()
        #expect(all.count == 1)
        #expect(all.first?.processingState == .ready)
    }

    @Test("Bekleyen notun sesi yetim sayılmıyor")
    func pendingNoteProtectsItsAudio() async throws {
        let (manager, directory) = try await makeIsolatedManager()
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileName = "rec_pending_\(UUID().uuidString).wav"
        let url = directory.appendingPathComponent(fileName)
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: url)

        _ = try await manager.insert(pendingNote(fileName: fileName))
        _ = try await manager.pruneOrphanedRecordings(allowEphemeralStore: true, minimumAge: 0)

        // İşleme henüz bitmedi ama not var: dosya durmalı.
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Yazılmakta olan dosya temizlikten korunuyor")
    func activeRecordingSurvivesPrune() async throws {
        // Widget/Siri yolunda kayıt, açılıştaki temizlikten birkaç yüz ms
        // sonra başlıyor. Dosya kayıt başlar başlamaz oluşuyor, notu ise ancak
        // kayıt bitince yazılıyor — aradaki pencerede temizlik onu siliyordu.
        let fileName = "rec_active_\(UUID().uuidString).wav"
        let (manager, directory) = try await makeIsolatedManager(activeRecording: { fileName })
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent(fileName)
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: url)

        // Veritabanı boş olsaydı boş-store koruması dosyayı zaten kurtarırdı;
        // korumanın "aktif kayıt" kuralından geldiğini görmek için bir not var.
        _ = try await manager.insert(pendingNote(fileName: "rec_baska.wav"))
        _ = try await manager.pruneOrphanedRecordings(allowEphemeralStore: true, minimumAge: 0)

        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Bellek içi konteynerde temizlik hiç çalışmıyor")
    func ephemeralStoreNeverPrunes() async throws {
        // Kalıcı store açılamadığında veritabanı BOŞ oluyor ve diskteki her
        // dosya yetim görünüyor. Koruma olmasaydı tek bir açılış kullanıcının
        // bütün kayıtlarını silerdi. (Diğer testler `allowEphemeralStore: true`
        // ile temizlik mantığının kendisini sınıyor; bu test korumayı sınıyor.)
        let (manager, directory) = try await makeIsolatedManager()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("rec_guard_\(UUID().uuidString).wav")
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: url)
        _ = try await manager.insert(pendingNote(fileName: "rec_baska.wav"))

        let removed = try await manager.pruneOrphanedRecordings(minimumAge: 0)

        #expect(removed == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Gerçek yetim dosya hâlâ siliniyor")
    func genuineOrphanIsStillRemoved() async throws {
        let (manager, directory) = try await makeIsolatedManager()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("rec_orphan_\(UUID().uuidString).wav")
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: url)
        _ = try await manager.insert(pendingNote(fileName: "rec_baska.wav"))

        let removed = try await manager.pruneOrphanedRecordings(allowEphemeralStore: true, minimumAge: 0)

        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}

// MARK: - Yarım kalmış işleme kurtarma

@Suite("Yarım kalmış işleme", .serialized)
struct InterruptedProcessingTests {

    private func makeManager() throws -> DatabaseManager {
        DatabaseManager(modelContainer: try AuraModelContainer.inMemory())
    }

    private func note(state: NoteProcessingState, title: String) -> NoteSummary {
        NoteSummary(
            title: title,
            durationSeconds: 900,
            mode: .offlineZeroCloud,
            template: .meetingNotes,
            summaryMarkdown: state == .ready ? "### X\n- y" : "",
            rawTranscript: "",
            processingState: state
        )
    }

    @Test("Takılı kalan not tekrar denenebilir hale geliyor")
    func stuckNoteBecomesFailed() async throws {
        let manager = try makeManager()
        _ = try await manager.insert(note(state: .processing, title: "Yarım toplantı"))

        let recovered = try await manager.recoverInterruptedProcessing()

        #expect(recovered == 1)
        let stored = try await manager.all().first
        #expect(stored?.processingState == .failed)
        #expect(stored?.failureReason?.isEmpty == false)
    }

    @Test("Hazır ve başarısız notlara dokunulmuyor")
    func onlyProcessingNotesAreTouched() async throws {
        let manager = try makeManager()
        _ = try await manager.insert(note(state: .ready, title: "Tamamlanmış"))

        var failed = note(state: .failed, title: "Zaten başarısız")
        failed.failureReason = "Bağlantı yok"
        _ = try await manager.insert(failed)

        let recovered = try await manager.recoverInterruptedProcessing()

        #expect(recovered == 0)
        let states = try await manager.all().map(\.processingState)
        #expect(Set(states) == Set([.ready, .failed]))
        let reason = try await manager.all().first { $0.title == "Zaten başarısız" }?.failureReason
        #expect(reason == "Bağlantı yok")
    }

    @Test("Kurtarılacak not yoksa iş yapılmıyor")
    func noOpWhenNothingStuck() async throws {
        let manager = try makeManager()
        #expect(try await manager.recoverInterruptedProcessing() == 0)
    }

    @Test("Birden fazla takılı not birlikte kurtarılıyor")
    func recoversAllStuckNotes() async throws {
        let manager = try makeManager()
        _ = try await manager.insert(note(state: .processing, title: "Bir"))
        _ = try await manager.insert(note(state: .processing, title: "İki"))

        #expect(try await manager.recoverInterruptedProcessing() == 2)
        let states = try await manager.all().map(\.processingState)
        #expect(states.allSatisfy { $0 == .failed })
    }
}

// MARK: - Yer geri kazanma

@Suite("Ses silme", .serialized)
struct DiscardProcessedAudioTests {

    private func makeAudio(_ name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(repeating: 0x41, count: 4_096).write(to: url)
        return url
    }

    private func note(state: NoteProcessingState, fileName: String) -> NoteSummary {
        NoteSummary(
            title: "Toplantı",
            durationSeconds: 600,
            mode: .offlineZeroCloud,
            template: .meetingNotes,
            summaryMarkdown: "### X\n- madde",
            rawTranscript: "metin",
            audioFileName: fileName,
            processingState: state
        )
    }

    @Test("İşlenmiş kaydın sesi siliniyor, notu kalıyor")
    func removesAudioKeepsNote() async throws {
        let (manager, directory) = try await makeIsolatedManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "rec_ready_\(UUID().uuidString).wav"
        let url = try makeAudio(name, in: directory)

        _ = try await manager.insert(note(state: .ready, fileName: name))
        let result = try await manager.discardProcessedAudio()

        #expect(result.removedFiles == 1)
        #expect(result.freedBytes == 4_096)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        // Asıl değer transkript ve özet; onlar duruyor.
        let stored = try await manager.all().first
        #expect(stored != nil)
        #expect(stored?.rawTranscript == "metin")
        // Ölü bir dosya adı bırakmıyoruz.
        #expect(stored?.audioFileName == nil)
    }

    @Test("İşlenmeyi bekleyen kaydın sesine dokunulmuyor", arguments: [
        NoteProcessingState.processing, .failed
    ])
    func keepsAudioForPendingNotes(state: NoteProcessingState) async throws {
        // Bu notlar için ses, tekrar denemenin TEK girdisi.
        let (manager, directory) = try await makeIsolatedManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "rec_pending_\(UUID().uuidString).wav"
        let url = try makeAudio(name, in: directory)

        _ = try await manager.insert(note(state: state, fileName: name))
        let result = try await manager.discardProcessedAudio()

        #expect(result.removedFiles == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try await manager.all().first?.audioFileName == name)
    }

    @Test("Yazılmakta olan dosyaya dokunulmuyor")
    func skipsActiveRecording() async throws {
        let name = "rec_active_\(UUID().uuidString).wav"
        let (manager, directory) = try await makeIsolatedManager(activeRecording: { name })
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try makeAudio(name, in: directory)

        _ = try await manager.insert(note(state: .ready, fileName: name))

        #expect(try await manager.discardProcessedAudio().removedFiles == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Silinecek ses yoksa iş yapılmıyor")
    func noOpWhenNothingToRemove() async throws {
        let (manager, directory) = try await makeIsolatedManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = try await manager.discardProcessedAudio()
        #expect(result.removedFiles == 0)
        #expect(result.freedBytes == 0)
    }
}
