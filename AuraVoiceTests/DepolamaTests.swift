//
//  DepolamaTests.swift
//  AuraVoiceTests
//
//  Depolama dalgasının düzelttiği davranışlar: yıkıcı olmaktan çıkarılan
//  yetim temizliği, yarım kalan kaydın nota bağlanması, bütün arşivde arama
//  ve sayım, alan bazlı özet güncellemesi (bayat kopya regresyonu), "işledin"
//  sayısının yalnızca işlenmiş notları sayması ve not detayından yeniden
//  işleme.
//
//  Hepsi bellek içi konteyner + her teste ayrı geçici ses dizini ile koşuyor:
//  gerçek `Documents/Recordings` dizinine ve ortak "aktif kayıt" işaretine
//  dokunulmuyor, model/ağ/mikrofon gerekmiyor.
//

import Testing
import Foundation
import SwiftData
@testable import AuraVoice

// MARK: - Ortak yardımcılar

private func makeDepolamaManager(
    activeRecording: @escaping @Sendable () -> String? = { nil }
) async throws -> (manager: DatabaseManager, directory: URL) {
    let manager = DatabaseManager(modelContainer: try AuraModelContainer.inMemory())
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("Depolama-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    await manager.useIsolatedEnvironment(
        recordingsDirectory: directory,
        activeRecording: activeRecording
    )
    return (manager, directory)
}

private func makeDepolamaNote(
    title: String = "Toplantı",
    seconds: Double = 120,
    mode: ProcessingMode = .offlineZeroCloud,
    summary: String = "### Özet\n- madde",
    transcript: String = "metin",
    audioFileName: String? = nil,
    state: NoteProcessingState = .ready,
    createdAt: Date = Date()
) -> NoteSummary {
    NoteSummary(
        title: title,
        createdAt: createdAt,
        durationSeconds: seconds,
        mode: mode,
        template: .meetingNotes,
        summaryMarkdown: summary,
        rawTranscript: transcript,
        audioFileName: audioFileName,
        processingState: state
    )
}

@discardableResult
private func writeDepolamaFile(_ name: String, in directory: URL, bytes: Int = 4_096) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try Data(repeating: 0x41, count: bytes).write(to: url)
    return url
}

// MARK: - Yetim temizliği emniyetleri

@Suite("Depolama: yetim temizliği emniyetleri")
struct DepolamaPruneSafetyTests {

    @Test("Boş veritabanında hiçbir ses dosyası silinmiyor")
    func emptyDatabaseDeletesNothing() async throws {
        // Store başka bir konumda boş açılırsa (App Group yetkisi değişti)
        // diskteki her dosya yetim görünür; tek açılış bütün sesleri silerdi.
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try writeDepolamaFile("rec_eski.wav", in: directory)

        let removed = try await manager.pruneOrphanedRecordings(allowEphemeralStore: true, minimumAge: 0)

        #expect(removed == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Yaş eşiğinden genç dosya silinmiyor, yaşlanınca siliniyor")
    func youngFileIsKeptUntilOldEnough() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try writeDepolamaFile("rec_yeni.wav", in: directory)
        _ = try await manager.insert(makeDepolamaNote(audioFileName: "rec_baska.wav"))

        let early = try await manager.pruneOrphanedRecordings(
            allowEphemeralStore: true,
            minimumAge: 3_600,
            now: Date()
        )
        #expect(early == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))

        let late = try await manager.pruneOrphanedRecordings(
            allowEphemeralStore: true,
            minimumAge: 3_600,
            now: Date().addingTimeInterval(7_200)
        )
        #expect(late == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Alt dizinlere dokunulmuyor")
    func subdirectoriesAreLeftAlone() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let subdirectory = directory.appendingPathComponent("karantina", isDirectory: true)
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: true)
        _ = try await manager.insert(makeDepolamaNote(audioFileName: "rec_baska.wav"))

        let removed = try await manager.pruneOrphanedRecordings(allowEphemeralStore: true, minimumAge: 0)

        #expect(removed == 0)
        #expect(FileManager.default.fileExists(atPath: subdirectory.path))
    }
}

// MARK: - Silme

@Suite("Depolama: silme")
struct DepolamaDeleteTests {

    @Test("Not silinince ses dosyası da gidiyor")
    func deleteRemovesNoteAndAudio() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try writeDepolamaFile("rec_sil.wav", in: directory)
        let note = makeDepolamaNote(audioFileName: "rec_sil.wav")
        _ = try await manager.insert(note)

        let remaining = try await manager.delete(id: note.id)

        #expect(remaining.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Başka notun sesine dokunulmuyor")
    func deleteKeepsOtherAudio() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_a.wav", in: directory)
        let keptURL = try writeDepolamaFile("rec_b.wav", in: directory)
        let first = makeDepolamaNote(title: "A", audioFileName: "rec_a.wav")
        let second = makeDepolamaNote(title: "B", audioFileName: "rec_b.wav")
        _ = try await manager.insert(first)
        _ = try await manager.insert(second)

        let remaining = try await manager.delete(id: first.id)

        #expect(remaining.map(\.title) == ["B"])
        #expect(FileManager.default.fileExists(atPath: keptURL.path))
    }
}

// MARK: - "Bu ay işledin"

@Suite("Depolama: aylık işlenen dakika")
struct DepolamaMonthlyMinutesTests {

    @Test("İşlenmemiş notlar 'işledin' sayısına girmiyor")
    func databaseCountsOnlyReadyNotes() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try await manager.insert(makeDepolamaNote(title: "Hazır", seconds: 120, state: .ready))
        _ = try await manager.insert(makeDepolamaNote(title: "Başarısız", seconds: 600, state: .failed))
        _ = try await manager.insert(makeDepolamaNote(title: "Bekleyen", seconds: 300, state: .processing))

        // Yalnızca 120 saniyelik hazır not: 2 dakika.
        #expect(abs(try await manager.minutesUsedThisMonth() - 2.0) < 0.001)
    }

    @Test("Bellek içi depo aynı kuralı izliyor")
    func inMemoryCountsOnlyReadyNotes() async throws {
        let repository = InMemoryNoteRepository(seed: [
            makeDepolamaNote(title: "Hazır", seconds: 120, state: .ready),
            makeDepolamaNote(title: "Başarısız", seconds: 600, state: .failed)
        ])
        #expect(abs(try await repository.minutesUsedThisMonth() - 2.0) < 0.001)
    }
}

// MARK: - Sayım, sayfa, arama

/// Yalnızca zorunlu altı üyeyi uygulayan sahte depo: protokol uzantısındaki
/// varsayılanların derlenip doğru çalıştığını gösteriyor.
private actor DepolamaMinimalRepository: NoteRepository {
    private var notes: [NoteSummary] = []

    func all() -> [NoteSummary] { notes }

    @discardableResult
    func insert(_ note: NoteSummary) -> [NoteSummary] {
        notes.removeAll { $0.id == note.id }
        notes.append(note)
        notes.sort { $0.createdAt > $1.createdAt }
        return notes
    }

    @discardableResult
    func delete(id: UUID) -> [NoteSummary] {
        notes.removeAll { $0.id == id }
        return notes
    }

    func minutesUsedThisMonth() -> Double { 0 }
    func segments(forNote noteID: UUID) -> [TranscriptSegment] { [] }
    func replaceSegments(_ segments: [TranscriptSegment], forNote noteID: UUID) {}
}

@Suite("Depolama: sayım, sayfa ve arama")
struct DepolamaQueryTests {

    /// Üç not, en yeniden eskiye: Bulut (yeni), Toplantı, Fikir (eski).
    private func seed(_ repository: any NoteRepository) async throws {
        let now = Date()
        _ = try await repository.insert(makeDepolamaNote(
            title: "Fikir listesi",
            transcript: "aklıma gelenler",
            createdAt: now.addingTimeInterval(-7_200)
        ))
        _ = try await repository.insert(makeDepolamaNote(
            title: "Haftalık Toplantı",
            transcript: "bütçe görüşüldü",
            createdAt: now.addingTimeInterval(-3_600)
        ))
        _ = try await repository.insert(makeDepolamaNote(
            title: "Bulut kaydı",
            mode: .onlineCloudFast,
            transcript: "müşteri görüşmesi",
            createdAt: now
        ))
    }

    private func checkQueries(_ repository: any NoteRepository) async throws {
        try await seed(repository)

        #expect(try await repository.count() == 3)

        let page = try await repository.page(offset: 1, limit: 1)
        #expect(page.map(\.title) == ["Haftalık Toplantı"])
        #expect(try await repository.page(offset: 0, limit: 0).isEmpty)

        // Aksan ve büyük/küçük harf duyarsız: "toplanti" → "Toplantı".
        let byTitle = try await repository.search(matching: "toplanti", mode: nil, limit: 10)
        #expect(byTitle.map(\.title) == ["Haftalık Toplantı"])

        // Transkriptte geçen kelime de bulunuyor.
        let byTranscript = try await repository.search(matching: "BÜTÇE", mode: nil, limit: 10)
        #expect(byTranscript.map(\.title) == ["Haftalık Toplantı"])

        // "görüş" iki notta geçiyor; mod süzgeci bulut notunu ayırıyor.
        let cloudOnly = try await repository.search(matching: "görüş", mode: .onlineCloudFast, limit: 10)
        #expect(cloudOnly.map(\.title) == ["Bulut kaydı"])

        // Boş sorgu + mod: o moddaki bütün notlar.
        let offline = try await repository.search(matching: "  ", mode: .offlineZeroCloud, limit: 10)
        #expect(offline.map(\.title) == ["Haftalık Toplantı", "Fikir listesi"])

        // Sınır uygulanıyor, en yeniler önce geliyor.
        let limited = try await repository.search(matching: "", mode: nil, limit: 2)
        #expect(limited.map(\.title) == ["Bulut kaydı", "Haftalık Toplantı"])
    }

    @Test("SwiftData deposu bütün arşivde arıyor ve sayıyor")
    func database() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await checkQueries(manager)
    }

    @Test("Bellek içi depo aynı sonucu veriyor")
    func inMemory() async throws {
        try await checkQueries(InMemoryNoteRepository())
    }

    @Test("Protokolün varsayılan üyeleri aynı sonucu veriyor")
    func protocolDefaults() async throws {
        try await checkQueries(DepolamaMinimalRepository())
    }
}

// MARK: - Alan bazlı özet güncellemesi

@Suite("Depolama: özet güncellemesi")
struct DepolamaSummaryUpdateTests {

    private let twoTasks = "**Aksiyonlar**\n- [ ] A\n- [ ] B"

    @Test("Bayat kopyadan yapılan ikinci işaret ilkini geri almıyor")
    func staleCopyKeepsEarlierToggle() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let note = makeDepolamaNote(summary: twoTasks)
        _ = try await manager.insert(note)

        // Detay ekranı A'yı işaretliyor...
        _ = try await manager.updateSummaryMarkdown(id: note.id) {
            SummaryDocument.toggleTask(withText: "A", in: $0)
        }
        // ...sonra listenin elindeki BAYAT kopyayla açılan ekran B'yi.
        _ = try await manager.updateSummaryMarkdown(id: note.id) {
            SummaryDocument.toggleTask(withText: "B", in: $0)
        }

        let stored = try await manager.note(id: note.id)
        #expect(stored?.summaryMarkdown == "**Aksiyonlar**\n- [x] A\n- [x] B")
    }

    @Test("Silinmiş sesin dosya adı geri yazılmıyor")
    func doesNotRestoreDiscardedAudioReference() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        var note = makeDepolamaNote(summary: twoTasks, audioFileName: "rec_x.wav")
        _ = try await manager.insert(note)

        // Arada "işlenmiş sesleri sil" referansı kaldırdı.
        note.audioFileName = nil
        _ = try await manager.insert(note)

        let updated = try await manager.updateSummaryMarkdown(id: note.id) {
            SummaryDocument.toggleTask(withText: "A", in: $0)
        }

        #expect(updated?.audioFileName == nil)
        #expect(try await manager.note(id: note.id)?.audioFileName == nil)
    }

    @Test("Olmayan not diriltilmiyor", arguments: [0, 1, 2])
    func missingNoteIsNotResurrected(kind: Int) async throws {
        let repository: any NoteRepository
        var directory: URL?
        switch kind {
        case 0:
            let made = try await makeDepolamaManager()
            repository = made.manager
            directory = made.directory
        case 1:
            repository = InMemoryNoteRepository()
        default:
            repository = DepolamaMinimalRepository()
        }
        defer { if let directory { try? FileManager.default.removeItem(at: directory) } }

        let result = try await repository.updateSummaryMarkdown(id: UUID()) { $0 + "x" }

        #expect(result == nil)
        #expect(try await repository.count() == 0)
    }
}

// MARK: - Başarısız yazmanın geri alınması

@Suite("Depolama: başarısız yazma bağlamda kalmıyor")
struct DepolamaRollbackTests {

    private let twoTasks = "**Aksiyonlar**\n- [ ] A\n- [ ] B"

    @Test("Yazılamayan görev işareti okunmuyor ve sonraki yazmayla diske inmiyor")
    func failedSummaryUpdateIsRolledBack() async throws {
        // Eskiden `save` hatası değişikliği aktörün bağlamında bırakıyordu:
        // detay ekranı hatadan sonra yeniden okuyunca İŞARETLİ hâli görüyor,
        // sonraki ilgisiz bir yazma da onu sessizce kalıcılaştırıyordu.
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let note = makeDepolamaNote(summary: twoTasks)
        _ = try await manager.insert(note)

        await manager.simulateSaveFailures(true)
        await #expect(throws: DatabaseManager.SimulatedSaveFailure.self) {
            try await manager.updateSummaryMarkdown(id: note.id) {
                SummaryDocument.toggleTask(withText: "A", in: $0)
            }
        }
        await manager.simulateSaveFailures(false)

        // Hatadan hemen sonra okunan değer ESKİ değer.
        #expect(try await manager.note(id: note.id)?.summaryMarkdown == "**Aksiyonlar**\n- [ ] A\n- [ ] B")

        // İlgisiz başarılı bir yazma bekleyen işareti diske indirmiyor.
        _ = try await manager.insert(makeDepolamaNote(title: "Başka"))
        #expect(try await manager.note(id: note.id)?.summaryMarkdown == "**Aksiyonlar**\n- [ ] A\n- [ ] B")
    }

    @Test("Yazılamayan yeni not listede görünmüyor ve sonradan dirilmiyor")
    func failedInsertIsRolledBack() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let lost = makeDepolamaNote(title: "Yazılamadı")

        await manager.simulateSaveFailures(true)
        await #expect(throws: DatabaseManager.SimulatedSaveFailure.self) {
            try await manager.insert(lost)
        }
        await manager.simulateSaveFailures(false)

        #expect(try await manager.count() == 0)
        #expect(try await manager.note(id: lost.id) == nil)

        _ = try await manager.insert(makeDepolamaNote(title: "Sonraki"))
        #expect(try await manager.count() == 1)
        #expect(try await manager.note(id: lost.id) == nil)
    }

    @Test("Var olan notun yazılamayan güncellemesi eski hâline dönüyor")
    func failedUpsertRestoresStoredValues() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        var note = makeDepolamaNote(title: "Eski başlık", state: .processing)
        _ = try await manager.insert(note)

        note.title = "Yeni başlık"
        note.processingState = .ready
        await manager.simulateSaveFailures(true)
        await #expect(throws: DatabaseManager.SimulatedSaveFailure.self) {
            try await manager.insert(note)
        }
        await manager.simulateSaveFailures(false)

        let stored = try await manager.note(id: note.id)
        #expect(stored?.title == "Eski başlık")
        #expect(stored?.processingState == .processing)
    }

    @Test("Silinemeyen not yerinde kalıyor ve sonraki yazmayla silinmiyor")
    func failedDeleteIsRolledBack() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try writeDepolamaFile("rec_kalan.wav", in: directory)
        let note = makeDepolamaNote(audioFileName: "rec_kalan.wav")
        _ = try await manager.insert(note)

        await manager.simulateSaveFailures(true)
        await #expect(throws: DatabaseManager.SimulatedSaveFailure.self) {
            try await manager.delete(id: note.id)
        }
        await manager.simulateSaveFailures(false)

        _ = try await manager.insert(makeDepolamaNote(title: "Sonraki"))
        #expect(try await manager.note(id: note.id) != nil)
        // Veritabanı yazılamadıysa ses de silinmemeli.
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor
    @Test("Detay ekranı yazılamayan işareti geri alıyor ve depo da eski değeri veriyor")
    func detailToggleFailureShowsStoredValue() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let note = makeDepolamaNote(summary: "- [ ] A")
        _ = try await manager.insert(note)

        let viewModel = NoteDetailViewModel(
            note: note,
            repository: manager,
            center: NoteReprocessingCenter()
        )
        await manager.simulateSaveFailures(true)
        await viewModel.toggleTask("A")
        await manager.simulateSaveFailures(false)

        // Eskiden `reload` bağlamda bekleyen işaretli hâli ("- [x] A") geri
        // getiriyordu; kullanıcı "kaydedilemedi" uyarısının yanında işaretli
        // kutu görüyordu.
        #expect(viewModel.note.summaryMarkdown == "- [ ] A")
        #expect(viewModel.errorMessage != nil)
        #expect(try await manager.note(id: note.id)?.summaryMarkdown == "- [ ] A")
    }
}

// MARK: - Yarım kalan kayıt

@Suite("Depolama: yarım kalan kayıt")
struct DepolamaInterruptedRecordingTests {

    @Test("Notu yazılamamış kayıt kendi mod, şablon ve nötr gerekçesiyle bağlanıyor")
    func unsavedRecordingKeepsModeAndTemplate() async throws {
        // Kayıt düzgün bitmişti, yalnızca not yazılamamıştı. Eskiden açılış
        // bunu çökmüş kayıt sanıyordu: "uygulama kayıt sürerken kapandı" ve
        // zorla cihaz içi mod — bulut kaydında yalan bir Zero-Cloud rozeti.
        let createdAt = Date(timeIntervalSince1970: 1_800_000_000)
        let info = UnsavedRecordingNote(
            fileName: "rec_notsuz.wav",
            title: "Müşteri görüşmesi",
            createdAt: createdAt,
            mode: .onlineCloudFast,
            template: .meetingNotes,
            sourceTrigger: .calendar
        )
        let manager = DatabaseManager(modelContainer: try AuraModelContainer.inMemory())
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Depolama-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        await manager.useIsolatedEnvironment(
            recordingsDirectory: directory,
            unsavedRecording: { name in name == "rec_notsuz.wav" ? info : nil }
        )
        try writeDepolamaFile("rec_notsuz.wav", in: directory)

        let outcome = try await manager.adoptInterruptedRecording(
            fileName: "rec_notsuz.wav",
            durationSeconds: 42,
            allowEphemeralStore: true
        )

        guard case let .adopted(note) = outcome else {
            Issue.record("Beklenen .adopted: \(outcome)")
            return
        }
        #expect(note.mode == .onlineCloudFast)
        #expect(note.template == .meetingNotes)
        #expect(note.title == "Müşteri görüşmesi")
        #expect(note.createdAt == createdAt)
        #expect(note.sourceTrigger == .calendar)
        #expect(note.durationSeconds == 42)
        #expect(note.processingState == .failed)
        #expect(note.audioFileName == "rec_notsuz.wav")
        #expect(note.failureReason == DatabaseManager.unsavedNoteReason)
        #expect(note.failureReason?.contains("sürerken kapandı") == false)

        // Kalıcı: yeniden okunan not da aynı modda.
        #expect(try await manager.note(id: note.id)?.mode == .onlineCloudFast)
    }

    @Test("Başka dosyanın kaydı yarım kalan kayda taşınmıyor")
    func unsavedRecordingForOtherFileIsIgnored() async throws {
        let info = UnsavedRecordingNote(
            fileName: "rec_baska.wav",
            title: "Bulut",
            createdAt: Date(),
            mode: .onlineCloudFast,
            template: .meetingNotes,
            sourceTrigger: .manual
        )
        let manager = DatabaseManager(modelContainer: try AuraModelContainer.inMemory())
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Depolama-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Bozuk bir arama her ada aynı kaydı döndürse bile ad tutmuyorsa
        // çökmüş kayıt varsayımı (cihaz içi) sürmeli.
        await manager.useIsolatedEnvironment(
            recordingsDirectory: directory,
            unsavedRecording: { _ in info }
        )
        try writeDepolamaFile("rec_coken.wav", in: directory)

        let outcome = try await manager.adoptInterruptedRecording(
            fileName: "rec_coken.wav",
            durationSeconds: 30,
            allowEphemeralStore: true
        )

        guard case let .adopted(note) = outcome else {
            Issue.record("Beklenen .adopted: \(outcome)")
            return
        }
        #expect(note.mode == .offlineZeroCloud)
        #expect(note.template == .quickNotes)
        #expect(note.failureReason != DatabaseManager.unsavedNoteReason)
    }

    @Test("Yazılamayan bağlama geri alınıyor; ikinci deneme tek not yazıyor")
    func failedAdoptionIsRolledBack() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_tekrar.wav", in: directory)

        await manager.simulateSaveFailures(true)
        await #expect(throws: DatabaseManager.SimulatedSaveFailure.self) {
            try await manager.adoptInterruptedRecording(
                fileName: "rec_tekrar.wav",
                durationSeconds: 30,
                allowEphemeralStore: true
            )
        }
        await manager.simulateSaveFailures(false)
        #expect(try await manager.count() == 0)

        // Açılış işareti bıraktığı için bir sonraki deneme yine geliyor;
        // bekleyen ekleme bağlamda kalsaydı burada "zaten bağlı" denirdi.
        let outcome = try await manager.adoptInterruptedRecording(
            fileName: "rec_tekrar.wav",
            durationSeconds: 30,
            allowEphemeralStore: true
        )
        guard case .adopted = outcome else {
            Issue.record("Beklenen .adopted: \(outcome)")
            return
        }
        #expect(try await manager.count() == 1)
    }

    @Test("Yarım kalan dosya başarısız bir nota bağlanıyor")
    func adoptsFileAsFailedNote() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_yarim.wav", in: directory)

        let outcome = try await manager.adoptInterruptedRecording(
            fileName: "rec_yarim.wav",
            durationSeconds: 75,
            allowEphemeralStore: true
        )

        guard case let .adopted(note) = outcome else {
            Issue.record("Beklenen .adopted")
            return
        }
        #expect(note.processingState == .failed)
        #expect(note.durationSeconds == 75)
        #expect(note.audioFileName == "rec_yarim.wav")
        // Ses cihazdan hiç çıkmadı; kullanıcıya sormadan bulut varsayılamaz.
        #expect(note.mode == .offlineZeroCloud)
        #expect(note.failureReason?.isEmpty == false)
        #expect(try await manager.count() == 1)
    }

    @Test("Süre verilmezse dosya boyutundan kestiriliyor")
    func estimatesDurationFromFileSize() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        // 44 bayt başlık + 64.000 bayt ses = 16 kHz · 16 bit · mono'da 2 saniye.
        try writeDepolamaFile("rec_boyut.wav", in: directory, bytes: 44 + 64_000)

        let outcome = try await manager.adoptInterruptedRecording(
            fileName: "rec_boyut.wav",
            allowEphemeralStore: true
        )

        guard case let .adopted(note) = outcome else {
            Issue.record("Beklenen .adopted")
            return
        }
        #expect(abs(note.durationSeconds - 2.0) < 0.001)
    }

    @Test("Zaten bir notun sesi olan dosyaya ikinci not yazılmıyor")
    func referencedFileIsNotAdoptedTwice() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_var.wav", in: directory)
        _ = try await manager.insert(makeDepolamaNote(audioFileName: "rec_var.wav"))

        let outcome = try await manager.adoptInterruptedRecording(
            fileName: "rec_var.wav",
            durationSeconds: 30,
            allowEphemeralStore: true
        )

        #expect(outcome == .nothingToAdopt)
        #expect(try await manager.count() == 1)
    }

    @Test("Kalıcı store yokken not yazılmıyor, iş erteleniyor")
    func ephemeralStoreDefers() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_bellek.wav", in: directory)

        let outcome = try await manager.adoptInterruptedRecording(
            fileName: "rec_bellek.wav",
            durationSeconds: 30
        )

        #expect(outcome == .deferred)
        #expect(try await manager.count() == 0)
    }

    @Test("Nota değmeyecek ya da güvenilmez girdiler reddediliyor", arguments: [
        "../disari.wav", "", "rec_yok.wav", "rec_kisa.wav"
    ])
    func rejectsUnusableInput(fileName: String) async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_kisa.wav", in: directory)

        let outcome = try await manager.adoptInterruptedRecording(
            fileName: fileName,
            // Yalnızca "rec_kisa.wav" için anlamlı: bir saniyenin altı.
            durationSeconds: 0.5,
            allowEphemeralStore: true
        )

        #expect(outcome == .nothingToAdopt)
        #expect(try await manager.count() == 0)
    }

    @Test("Bağlanan dosya artık yetim sayılmıyor")
    func adoptedFileSurvivesPrune() async throws {
        let (manager, directory) = try await makeDepolamaManager()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try writeDepolamaFile("rec_korunan.wav", in: directory)
        // Kontrol yetimi: aynı temizlik onu SİLMELİ. Yoksa temizliğin hiç
        // çalışmadığını (boş veritabanı koruması gibi) korunmayla karıştırırdık.
        let orphan = try writeDepolamaFile("rec_yetim.wav", in: directory)

        let outcome = try await manager.adoptInterruptedRecording(
            fileName: "rec_korunan.wav",
            durationSeconds: 90,
            allowEphemeralStore: true
        )
        guard case .adopted = outcome else {
            Issue.record("Dosya nota bağlanmalıydı: \(outcome)")
            return
        }
        _ = try await manager.pruneOrphanedRecordings(allowEphemeralStore: true, minimumAge: 0)

        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
    }
}

// MARK: - Yeniden işleme

private actor DepolamaExecutionLog {
    private(set) var calls = 0
    private(set) var modes: [ProcessingMode] = []

    func record(_ mode: ProcessingMode) {
        calls += 1
        modes.append(mode)
    }
}

private struct DepolamaEngineError: LocalizedError {
    var errorDescription: String? { "Model yok" }
}

@Suite("Depolama: not yeniden işleme")
struct DepolamaReprocessorTests {

    private func result() -> ProcessingResult {
        ProcessingResult(
            rawTranscript: "yeni transkript",
            summaryMarkdown: "### Özet\n- yeni madde",
            detectedLanguage: "tr",
            usedMinutes: 1,
            processingTimeSeconds: 0,
            segments: [
                TranscriptSegment(startSeconds: 4, endSeconds: 8, text: "ikinci"),
                TranscriptSegment(startSeconds: 0, endSeconds: 4, text: "birinci")
            ]
        )
    }

    private func makeReprocessor(
        repository: any NoteRepository,
        directory: URL,
        log: DepolamaExecutionLog,
        fails: Bool = false
    ) -> NoteReprocessor {
        let output = result()
        return NoteReprocessor(
            repository: repository,
            audioURL: { directory.appendingPathComponent($0) },
            execute: { request, _ in
                await log.record(request.mode)
                if fails { throw DepolamaEngineError() }
                return output
            }
        )
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DepolamaReprocess-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("Başarısız not yeniden işlenip hazır olarak yazılıyor")
    func failedNoteBecomesReady() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_tekrar.wav", in: directory)
        var failed = makeDepolamaNote(summary: "", transcript: "", audioFileName: "rec_tekrar.wav", state: .failed)
        failed.failureReason = "Bağlantı yok"
        let repository = InMemoryNoteRepository(seed: [failed])
        let log = DepolamaExecutionLog()

        let outcome = await makeReprocessor(repository: repository, directory: directory, log: log)
            .reprocess(failed)

        guard case let .completed(updated) = outcome else {
            Issue.record("Beklenen .completed")
            return
        }
        #expect(updated.processingState == .ready)
        #expect(updated.failureReason == nil)
        #expect(updated.rawTranscript == "yeni transkript")

        let stored = try await repository.note(id: failed.id)
        #expect(stored?.processingState == .ready)
        #expect(stored?.summaryMarkdown == "### Özet\n- yeni madde")
        let segments = try await repository.segments(forNote: failed.id)
        #expect(segments.map(\.text) == ["birinci", "ikinci"])
        #expect(await log.calls == 1)
    }

    @Test("Motor hatası notu yeni sebebiyle başarısız bırakıyor")
    func engineErrorKeepsNoteFailed() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_hata.wav", in: directory)
        let failed = makeDepolamaNote(audioFileName: "rec_hata.wav", state: .failed)
        let repository = InMemoryNoteRepository(seed: [failed])

        let outcome = await makeReprocessor(
            repository: repository,
            directory: directory,
            log: DepolamaExecutionLog(),
            fails: true
        ).reprocess(failed)

        guard case let .failed(updated) = outcome else {
            Issue.record("Beklenen .failed")
            return
        }
        #expect(updated.failureReason == "Model yok")
        let stored = try await repository.note(id: failed.id)
        #expect(stored?.processingState == .failed)
        #expect(stored?.failureReason == "Model yok")
        // Ses yeniden denemenin tek girdisi: hâlâ referanslı.
        #expect(stored?.audioFileName == "rec_hata.wav")
    }

    @Test("Ses dosyası yoksa motor hiç çağrılmıyor")
    func missingAudioSkipsEngine() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let failed = makeDepolamaNote(audioFileName: "rec_kayip.wav", state: .failed)
        let repository = InMemoryNoteRepository(seed: [failed])
        let log = DepolamaExecutionLog()

        let outcome = await makeReprocessor(repository: repository, directory: directory, log: log)
            .reprocess(failed)

        #expect(outcome == .audioMissing)
        #expect(await log.calls == 0)
        #expect(try await repository.note(id: failed.id)?.processingState == .failed)
    }

    @Test("Hazır ya da işlenmekte olan not ikinci kez işlenmiyor", arguments: [
        NoteProcessingState.ready, .processing
    ])
    func doesNotBillTwice(state: NoteProcessingState) async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_iki.wav", in: directory)
        let note = makeDepolamaNote(audioFileName: "rec_iki.wav", state: state)
        let repository = InMemoryNoteRepository(seed: [note])
        let log = DepolamaExecutionLog()

        let outcome = await makeReprocessor(repository: repository, directory: directory, log: log)
            .reprocess(note)

        #expect(await log.calls == 0)
        if state == .processing {
            #expect(outcome == .busy)
        } else {
            #expect(outcome == .completed(note))
        }
    }

    @Test("Silinmiş not yeniden yazılmıyor")
    func deletedNoteIsNotResurrected() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ghost = makeDepolamaNote(audioFileName: "rec_hayalet.wav", state: .failed)
        let repository = InMemoryNoteRepository()

        let outcome = await makeReprocessor(
            repository: repository,
            directory: directory,
            log: DepolamaExecutionLog()
        ).reprocess(ghost)

        #expect(outcome == .noteMissing)
        #expect(try await repository.count() == 0)
    }

    @Test("Cihaz içinde işle: istenen mod kullanılıyor, notun modu değişmiyor")
    func modeOverrideDoesNotRewriteNoteMode() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_bulut.wav", in: directory)
        let failed = makeDepolamaNote(mode: .onlineCloudFast, audioFileName: "rec_bulut.wav", state: .failed)
        let repository = InMemoryNoteRepository(seed: [failed])
        let log = DepolamaExecutionLog()

        _ = await makeReprocessor(repository: repository, directory: directory, log: log)
            .reprocess(failed, mode: .offlineZeroCloud)

        #expect(await log.modes == [.offlineZeroCloud])
        #expect(try await repository.note(id: failed.id)?.mode == .onlineCloudFast)
    }

    @MainActor
    @Test("Aynı not için iki dokunuş tek işleme başlatıyor")
    func centerDeduplicatesConcurrentRuns() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_cift.wav", in: directory)
        let failed = makeDepolamaNote(audioFileName: "rec_cift.wav", state: .failed)
        let repository = InMemoryNoteRepository(seed: [failed])
        let log = DepolamaExecutionLog()
        let output = result()

        let slow = NoteReprocessor(
            repository: repository,
            audioURL: { directory.appendingPathComponent($0) },
            execute: { request, _ in
                await log.record(request.mode)
                // İkinci dokunuş bu sürede gelsin.
                try await Task.sleep(for: .milliseconds(200))
                return output
            }
        )
        let center = NoteReprocessingCenter()

        async let first = center.run(failed, using: slow)
        async let second = center.run(failed, using: slow)
        _ = await (first, second)

        #expect(await log.calls == 1)
        #expect(center.activities.isEmpty)
        #expect(try await repository.note(id: failed.id)?.processingState == .ready)
    }
}

// MARK: - Not detayı

@MainActor
@Suite("Depolama: not detayı")
struct DepolamaNoteDetailTests {

    @Test("Bayat kopyayla açılan ekran önceki işaretleri geri almıyor")
    func toggleOnStaleCopyKeepsStoredToggles() async throws {
        let original = makeDepolamaNote(summary: "**Aksiyonlar**\n- [ ] A\n- [ ] B")
        var stored = original
        stored.summaryMarkdown = "**Aksiyonlar**\n- [x] A\n- [ ] B"
        let repository = InMemoryNoteRepository(seed: [stored])

        // Ekran listenin elindeki BAYAT kopyayla kuruluyor (A işaretsiz).
        let viewModel = NoteDetailViewModel(
            note: original,
            repository: repository,
            center: NoteReprocessingCenter()
        )
        await viewModel.toggleTask("B")

        let expected = "**Aksiyonlar**\n- [x] A\n- [x] B"
        #expect(try await repository.note(id: original.id)?.summaryMarkdown == expected)
        #expect(viewModel.note.summaryMarkdown == expected)
    }

    @Test("Açılışta depodaki güncel not gösteriliyor")
    func loadReplacesStaleCopy() async throws {
        let original = makeDepolamaNote(summary: "**Aksiyonlar**\n- [ ] A")
        var stored = original
        stored.summaryMarkdown = "**Aksiyonlar**\n- [x] A"
        let repository = InMemoryNoteRepository(seed: [stored])

        let viewModel = NoteDetailViewModel(
            note: original,
            repository: repository,
            center: NoteReprocessingCenter()
        )
        await viewModel.load()

        #expect(viewModel.note.summaryMarkdown == "**Aksiyonlar**\n- [x] A")
        #expect(viewModel.taskProgress.done == 1)
    }

    @Test("Silinmiş notta işaret notu diriltmiyor")
    func toggleOnDeletedNoteDoesNotResurrect() async throws {
        let repository = InMemoryNoteRepository()
        let viewModel = NoteDetailViewModel(
            note: makeDepolamaNote(summary: "- [ ] A"),
            repository: repository,
            center: NoteReprocessingCenter()
        )

        await viewModel.toggleTask("A")

        #expect(try await repository.count() == 0)
        #expect(viewModel.errorMessage != nil)
        #expect(viewModel.note.summaryMarkdown == "- [ ] A")
    }

    @Test("Yeniden işleme yalnızca sesi duran başarısız notta sunuluyor")
    func reprocessIsOfferedOnlyWhenPossible() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DepolamaDetail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_detay.wav", in: directory)

        func model(_ note: NoteSummary) async -> NoteDetailViewModel {
            let viewModel = NoteDetailViewModel(
                note: note,
                repository: InMemoryNoteRepository(seed: [note]),
                center: NoteReprocessingCenter(),
                audioURL: { directory.appendingPathComponent($0) }
            )
            await viewModel.load()
            return viewModel
        }

        let failedWithAudio = await model(makeDepolamaNote(audioFileName: "rec_detay.wav", state: .failed))
        #expect(failedWithAudio.canReprocess)

        let failedWithoutAudio = await model(makeDepolamaNote(audioFileName: "rec_kayip.wav", state: .failed))
        #expect(!failedWithoutAudio.canReprocess)
        #expect(!failedWithoutAudio.isAudioAvailable)

        // Kayıt ekranında işlenmekte olan not: ikinci işleme ikinci fatura olurdu.
        let processing = await model(makeDepolamaNote(audioFileName: "rec_detay.wav", state: .processing))
        #expect(!processing.canReprocess)

        let ready = await model(makeDepolamaNote(audioFileName: "rec_detay.wav", state: .ready))
        #expect(!ready.canReprocess)
    }

    @Test("Bulut notunda cihaz içi seçenek sunuluyor")
    func cloudNoteOffersOnDeviceAlternative() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DepolamaDetail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeDepolamaFile("rec_bulut.wav", in: directory)
        let note = makeDepolamaNote(mode: .onlineCloudFast, audioFileName: "rec_bulut.wav", state: .failed)

        let viewModel = NoteDetailViewModel(
            note: note,
            repository: InMemoryNoteRepository(seed: [note]),
            center: NoteReprocessingCenter(),
            audioURL: { directory.appendingPathComponent($0) }
        )
        await viewModel.load()

        #expect(viewModel.offersOnDeviceAlternative)
    }
}

// MARK: - Not listesi

@MainActor
@Suite("Depolama: not listesi")
struct DepolamaNotesListTests {

    /// Sayfa boyundan bir fazla not; en eskisinin başlığı ötekilerden farklı.
    private func makeArchive() -> (repository: InMemoryNoteRepository, oldest: NoteSummary) {
        let now = Date()
        var notes: [NoteSummary] = []
        for index in 0..<NotesListViewModel.pageSize {
            notes.append(makeDepolamaNote(
                title: "Günlük not \(index)",
                createdAt: now.addingTimeInterval(-Double(index) * 60)
            ))
        }
        let oldest = makeDepolamaNote(
            title: "Yıllık bütçe planı",
            createdAt: now.addingTimeInterval(-400 * 24 * 3_600)
        )
        notes.append(oldest)
        return (InMemoryNoteRepository(seed: notes), oldest)
    }

    @Test("Arama, yüklenmemiş eski notları da buluyor")
    func searchReachesBeyondLoadedPage() async throws {
        let (repository, oldest) = makeArchive()
        let viewModel = NotesListViewModel(repository: repository)

        await viewModel.refresh()
        #expect(viewModel.notes.count == 200)
        #expect(viewModel.totalCount == 201)
        #expect(!viewModel.notes.contains { $0.id == oldest.id })
        #expect(viewModel.canLoadMore)

        viewModel.searchText = "yillik butce"
        await viewModel.search()

        #expect(viewModel.filtered.map(\.id) == [oldest.id])
    }

    @Test("Daha fazla göster kalan notu yüklüyor")
    func loadMoreBringsTheRest() async throws {
        let (repository, oldest) = makeArchive()
        let viewModel = NotesListViewModel(repository: repository)

        await viewModel.refresh()
        await viewModel.loadMore()

        #expect(viewModel.notes.count == 201)
        #expect(viewModel.notes.last?.id == oldest.id)
        #expect(!viewModel.canLoadMore)
    }

    @Test("Detaydan dönüşteki yenileme güncel kopyayı getiriyor")
    func refreshPicksUpDetailEdits() async throws {
        let note = makeDepolamaNote(summary: "- [ ] A")
        let repository = InMemoryNoteRepository(seed: [note])
        let viewModel = NotesListViewModel(repository: repository)
        await viewModel.refresh()

        // Detay ekranı görevi işaretledi.
        _ = try await repository.updateSummaryMarkdown(id: note.id) {
            SummaryDocument.toggleTask(withText: "A", in: $0)
        }
        await viewModel.refresh()

        #expect(viewModel.notes.first?.summaryMarkdown == "- [x] A")
    }

    @Test("Silme listeyi depodan yeniden okuyor")
    func deleteRefreshesFromRepository() async throws {
        let first = makeDepolamaNote(title: "Bir", createdAt: Date())
        let second = makeDepolamaNote(title: "İki", createdAt: Date().addingTimeInterval(-60))
        let repository = InMemoryNoteRepository(seed: [first, second])
        let viewModel = NotesListViewModel(repository: repository)
        await viewModel.refresh()

        await viewModel.delete(first)

        #expect(viewModel.notes.map(\.title) == ["İki"])
        #expect(viewModel.totalCount == 1)
    }
}
