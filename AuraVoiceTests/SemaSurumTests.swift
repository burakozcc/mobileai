//
//  SemaSurumTests.swift
//  AuraVoiceTests
//
//  SwiftData şema sürümlemesi: `AuraSchemaV1` + `AuraMigrationPlan`.
//
//  Neyi koruyor: ilk yayından sonra bir model değiştiğinde eski store'un
//  hangi sürüm olduğunu bilen bir plan olmalı. Plan bozulursa (sürüm listesi
//  boşalır, V1 bir modeli unutur, konteyner plana bağlanmaz) hata ancak
//  kullanıcı cihazında "veritabanı açılamadı, bellek içi moda düşüldü" diye
//  görünür. Bu testler o hataları CI'da yakalasın diye var.
//
//  Disk testleri her biri kendi geçici dizininde koşuyor; gerçek uygulama
//  store'una dokunulmuyor, ağ/mikrofon gerekmiyor.
//

import Testing
import Foundation
import SwiftData
@testable import AuraVoice

// MARK: - Yardımcılar

/// Her teste ayrı geçici dizin. Testler paralel koşuyor; ortak bir dosya
/// birinin store'unu ötekinin açmasına yol açardı.
private func makeSemaDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("Sema-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// Geçici dizindeki store'a plan ile açılan disk konteyneri — üretimdeki
/// `AuraModelContainer.shared` ile aynı şema, aynı plan, aynı CloudKit ayarı.
private func makePlannedDiskContainer(at storeURL: URL) throws -> ModelContainer {
    let schema = AuraModelContainer.schema
    return try ModelContainer(
        for: schema,
        migrationPlan: AuraModelContainer.migrationPlan,
        configurations: [ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)]
    )
}

private func makeSemaNote(title: String, state: NoteProcessingState = .ready) -> NoteSummary {
    NoteSummary(
        title: title,
        durationSeconds: 90,
        mode: .offlineZeroCloud,
        template: .meetingNotes,
        summaryMarkdown: "### Özet\n- madde",
        rawTranscript: "kayıt metni",
        processingState: state,
        failureReason: state == .failed ? "Cihaz içi model indirilmemiş" : nil
    )
}

// MARK: - Plan

@Suite("Şema sürümleme: plan")
struct SemaPlanTests {

    @Test("Plan tek sürümle (V1) ve boş aşama listesiyle kuruluyor")
    func planHasSingleVersionAndNoStages() {
        let schemas = AuraMigrationPlan.schemas
        #expect(schemas.count == 1)
        if let first = schemas.first {
            #expect(ObjectIdentifier(first) == ObjectIdentifier(AuraSchemaV1.self))
        }
        #expect(AuraMigrationPlan.stages.isEmpty)
    }

    @Test("Konteynerin kullandığı plan AuraMigrationPlan")
    func containerUsesAuraPlan() {
        #expect(
            ObjectIdentifier(AuraModelContainer.migrationPlan)
                == ObjectIdentifier(AuraMigrationPlan.self)
        )
    }

    @Test("V1 sürüm kimliği 1.0.0")
    func v1VersionIdentifier() {
        #expect(AuraSchemaV1.versionIdentifier == Schema.Version(1, 0, 0))
    }

    @Test("V1 bugünkü iki modeli, adları değişmeden içeriyor")
    func v1ContainsCurrentModels() {
        // Adlar store'daki varlık adları: değişirlerse eski store açılmaz.
        let names = AuraSchemaV1.models.map { String(describing: $0) }.sorted()
        #expect(names == ["NoteEntity", "TranscriptSegmentEntity"])
    }

    @Test("Konteyner şeması V1'in varlıklarından kuruluyor")
    func containerSchemaMatchesV1() {
        let names = AuraModelContainer.schema.entities.map(\.name).sorted()
        #expect(names == ["NoteEntity", "TranscriptSegmentEntity"])
    }
}

// MARK: - Konteyner

@Suite("Şema sürümleme: konteyner")
struct SemaKonteynerTests {

    @Test("Bellek içi konteyner doğrudan plandan kurulabiliyor ve yazıp okuyor")
    func inMemoryContainerFromPlan() throws {
        let schema = Schema(versionedSchema: AuraSchemaV1.self)
        let container = try ModelContainer(
            for: schema,
            migrationPlan: AuraMigrationPlan.self,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        context.insert(NoteEntity(summary: makeSemaNote(title: "Plan notu")))
        try context.save()

        let fetched = try context.fetch(FetchDescriptor<NoteEntity>())
        #expect(fetched.count == 1)
        #expect(fetched.first?.title == "Plan notu")
    }

    @Test("inMemory() ile not ekle/oku yolu bozulmadı")
    func inMemoryInsertAndRead() async throws {
        let manager = DatabaseManager(modelContainer: try AuraModelContainer.inMemory())
        let note = makeSemaNote(title: "Sürümlü şema", state: .failed)

        try await manager.insert(note)
        try await manager.replaceSegments(
            [
                TranscriptSegment(startSeconds: 4, endSeconds: 6, text: "ikinci"),
                TranscriptSegment(startSeconds: 0, endSeconds: 2, text: "birinci")
            ],
            forNote: note.id
        )

        let stored = try await manager.note(id: note.id)
        #expect(stored?.title == "Sürümlü şema")
        #expect(stored?.processingState == .failed)
        #expect(stored?.failureReason == "Cihaz içi model indirilmemiş")
        #expect(try await manager.count() == 1)

        let segments = try await manager.segments(forNote: note.id)
        #expect(segments.map(\.text) == ["birinci", "ikinci"])
    }

    @Test("Plan ile açılan disk store'u yeniden açılınca notu koruyor")
    func diskStoreSurvivesReopen() async throws {
        let directory = try makeSemaDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("Aura.store")
        let note = makeSemaNote(title: "Kalıcı not")

        // İlk açılış: store'u plan altında oluştur ve yaz.
        do {
            let first = DatabaseManager(modelContainer: try makePlannedDiskContainer(at: storeURL))
            try await first.insert(note)
        }

        // İkinci açılış: aynı dosya, aynı plan — uygulamanın yeniden başlaması.
        let second = DatabaseManager(modelContainer: try makePlannedDiskContainer(at: storeURL))
        let stored = try await second.note(id: note.id)
        #expect(stored?.title == "Kalıcı not")
        #expect(try await second.count() == 1)
    }

    @Test("Sürümsüz oluşturulmuş store plan altında V1 olarak açılıyor")
    func unversionedStoreOpensUnderPlan() async throws {
        // Geliştirme cihazlarındaki store'lar sürümleme eklenmeden önce, düz
        // `Schema([...])` ile oluştu. Varlık özetleri V1 ile aynı olduğu için
        // plan onları V1 sayabilmeli; sayamazsa konteyner açılmaz ve
        // uygulama bellek içi moda düşerdi.
        let directory = try makeSemaDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("Eski.store")
        let note = makeSemaNote(title: "Sürümsüz dönemden not")

        do {
            let legacySchema = Schema([NoteEntity.self, TranscriptSegmentEntity.self])
            let legacy = try ModelContainer(
                for: legacySchema,
                configurations: [
                    ModelConfiguration(schema: legacySchema, url: storeURL, cloudKitDatabase: .none)
                ]
            )
            try await DatabaseManager(modelContainer: legacy).insert(note)
        }

        let planned = DatabaseManager(modelContainer: try makePlannedDiskContainer(at: storeURL))
        let stored = try await planned.note(id: note.id)
        #expect(stored?.title == "Sürümsüz dönemden not")
        #expect(try await planned.count() == 1)
    }
}
