//
//  DatabaseManager.swift
//  AuraVoice
//
//  SwiftData kalıcılık katmanı. `@ModelActor` sayesinde tüm veritabanı işleri
//  tek bir aktör üzerinde seri çalışır; `ModelContext` hiçbir zaman aktör
//  dışına sızmaz ve dışarıya yalnızca Sendable DTO'lar döner.
//

import Foundation
import SwiftData

// MARK: - Repository Sözleşmesi

/// Görünüm modelleri bu protokole bağlanır; böylece testte SwiftData yerine
/// bellek içi bir sahte (`InMemoryNoteRepository`) takılabilir.
public protocol NoteRepository: Sendable {
    /// EN YENİ notlar (üst sınırlı). Panelin "son kayıtlar" listesi için;
    /// bütün geçmişi isteyen `page` ya da `search` kullanmalı.
    func all() async throws -> [NoteSummary]
    @discardableResult func insert(_ note: NoteSummary) async throws -> [NoteSummary]
    @discardableResult func delete(id: UUID) async throws -> [NoteSummary]
    func minutesUsedThisMonth() async throws -> Double
    func segments(forNote noteID: UUID) async throws -> [TranscriptSegment]
    func replaceSegments(_ segments: [TranscriptSegment], forNote noteID: UUID) async throws

    // Aşağıdaki üyelerin hepsinin protokol uzantısında varsayılanı var:
    // yeni bir sahte depo yazan, yalnızca yukarıdaki altısını uygulayarak
    // derlenmeye devam ediyor.

    /// Tek notun depodaki GÜNCEL hâli. Ekranlar ellerindeki kopyaya değil
    /// buna güvenmeli: liste kopyası, detay açıkken bayatlıyor.
    func note(id: UUID) async throws -> NoteSummary?

    /// Toplam not sayısı — `all()` üst sınırlı olduğu için `all().count`
    /// büyük arşivde yanlış sayı verir.
    func count() async throws -> Int

    /// En yeniden eskiye sıralı listenin bir dilimi.
    func page(offset: Int, limit: Int) async throws -> [NoteSummary]

    /// Başlık, özet ve transkriptte arar; BÜTÜN notlara bakar.
    func search(matching query: String, mode: ProcessingMode?, limit: Int) async throws -> [NoteSummary]

    /// Yalnız özet markdown'ını, depodaki GÜNCEL değer üzerinden değiştirir.
    ///
    /// Tam DTO yazmak yerine bu var, çünkü `insert` her alanı eziyor: bayat
    /// bir kopyayla yapılan tek görev işareti, önceki işaretleri ve arada
    /// silinmiş bir sesin dosya adını geri yazıyordu. Dönüşüm deponun içinde
    /// koştuğu için oku-değiştir-yaz arasına başka yazma giremiyor.
    ///
    /// - Returns: Notun yeni hâli; not yoksa `nil` (silinmiş not DİRİLTİLMEZ).
    @discardableResult
    func updateSummaryMarkdown(
        id: UUID,
        _ transform: @Sendable (String) -> String
    ) async throws -> NoteSummary?
}

public extension NoteRepository {

    func note(id: UUID) async throws -> NoteSummary? {
        let notes = try await all()
        return notes.first { $0.id == id }
    }

    func count() async throws -> Int {
        try await all().count
    }

    func page(offset: Int, limit: Int) async throws -> [NoteSummary] {
        guard limit > 0 else { return [] }
        let notes = try await all()
        return Array(notes.dropFirst(max(0, offset)).prefix(limit))
    }

    func search(matching query: String, mode: ProcessingMode?, limit: Int) async throws -> [NoteSummary] {
        guard limit > 0 else { return [] }
        let needle = NoteSearch.needle(for: query)
        let notes = try await all()
        var matches: [NoteSummary] = []
        for note in notes {
            if let mode, note.mode != mode { continue }
            guard NoteSearch.matches(note, needle: needle) else { continue }
            matches.append(note)
            if matches.count >= limit { break }
        }
        return matches
    }

    @discardableResult
    func updateSummaryMarkdown(
        id: UUID,
        _ transform: @Sendable (String) -> String
    ) async throws -> NoteSummary? {
        guard var current = try await note(id: id) else { return nil }
        let updated = transform(current.summaryMarkdown)
        guard updated != current.summaryMarkdown else { return current }
        current.summaryMarkdown = updated
        try await insert(current)
        return current
    }
}

// MARK: - Arama eşleştirmesi

/// Not aramasının saf eşleştirme kuralı.
///
/// Tek yerde duruyor çünkü üç ayrı yer aynı kuralı uygulamak zorunda:
/// veritabanı (bütün arşiv), bellek içi sahte depo ve liste ekranının
/// sonuç gelene kadar gösterdiği anlık süzme. Ayrışsalardı kullanıcı aynı
/// sorguya yazarken bir, bekleyince başka bir sonuç görürdü.
public enum NoteSearch {

    /// Sorgunun karşılaştırmaya hazır hâli (aksan ve İ/ı duyarsız).
    public static func needle(for query: String) -> String {
        MeetingKeywordMatcher.normalize(query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Başlık, özet ve transkriptte arar — kullanıcı "şu cümle geçiyordu"
    /// diye hatırlar, yalnız başlıkta aramak yetmez. Boş iğne her notla eşleşir.
    public static func matches(
        needle: String,
        title: String,
        summaryMarkdown: String,
        rawTranscript: String
    ) -> Bool {
        guard !needle.isEmpty else { return true }
        return MeetingKeywordMatcher.normalize(title).contains(needle)
            || MeetingKeywordMatcher.normalize(summaryMarkdown).contains(needle)
            || MeetingKeywordMatcher.normalize(rawTranscript).contains(needle)
    }

    public static func matches(_ note: NoteSummary, needle: String) -> Bool {
        matches(
            needle: needle,
            title: note.title,
            summaryMarkdown: note.summaryMarkdown,
            rawTranscript: note.rawTranscript
        )
    }
}

// MARK: - Konteyner

public enum AuraModelContainer {

    /// Güncel şema sürümünden kurulan şema.
    ///
    /// Model listesi artık burada değil, `AuraSchemaV1.models` içinde: iki
    /// ayrı liste olsaydı biri güncellenip diğeri unutulabilir ve konteyner
    /// planda olmayan bir şemayla açılırdı. Yeni sürüm eklenince bu satır o
    /// sürümü gösterecek şekilde değişir.
    public static let schema = Schema(versionedSchema: AuraSchemaV1.self)

    /// Konteynerin açılırken kullandığı göç planı. Bütün kurucular (disk,
    /// bellek içi yedek, testler) aynı planı kullanıyor; testte sınanan yol
    /// üretimdekiyle aynı kalsın diye. Hesaplanan özellik: saklı bir metatür
    /// sabiti Swift 6'nın katı denetiminde Sendable sorusu açabiliyor.
    public static var migrationPlan: any SchemaMigrationPlan.Type {
        AuraMigrationPlan.self
    }

    /// Uygulama genelinde tek konteyner. Disk açılamazsa (bozuk store, dolu
    /// disk) uygulamayı çökertmek yerine bellek içi moda düşeriz: kullanıcı
    /// kaydını yine yapabilir, yalnızca kalıcılık kaybolur.
    public static let shared: ModelContainer = {
        // Temiz kurulumda `Library/Application Support` klasörü henüz yoktur ve
        // store oluşturma "No such file or directory" ile düşer. CI loglarında
        // bu hatayı gördük; ilk açılışta kullanıcı da sessizce kalıcılığı
        // kaybederdi.
        ensureApplicationSupportExists()

        // Store'un konumu `.automatic` ile YETKİYE GÖRE seçiliyor: App Group
        // yetkisi varsa grup konteyneri, yoksa uygulamanın kendi dizini.
        //
        // Bunun bilinen bir riski var ve gizlemiyoruz: yetki sonradan eklenir
        // ya da kaldırılırsa store başka bir konumda BOŞ açılır; notlar
        // silinmez ama görünmez olur. Konumu açık bir URL ile sabitlemek
        // kalıcı çözüm, fakat var olan store taşınmadan yapılırsa aynı kaybı
        // bizzat üretir (`.none` denemesi tam olarak bunu yapıyordu) ve
        // taşıma ancak imzalı bir derlemede doğrulanabilir. Bugün yapılan
        // şey zararı sınırlamak: yetim temizliği boş veritabanında hiçbir
        // ses dosyasını silmiyor (bkz. `pruneOrphanedRecordings`), yani
        // store yanlış yerde açılsa bile sesler diskte kalıyor.
        //
        // `cloudKitDatabase` açıkça `.none`: bu uygulamanın vaadi verinin
        // cihazdan çıkmaması, sessizce iCloud'a senkronlanması değil.
        let diskConfig = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: false,
            groupContainer: .automatic,
            cloudKitDatabase: .none
        )
        do {
            return try ModelContainer(
                for: schema,
                migrationPlan: migrationPlan,
                configurations: [diskConfig]
            )
        } catch {
            print("[AuraVoice] Kalıcı store açılamadı, bellek içi moda düşülüyor: \(error)")
            isEphemeral = true
            let memoryConfig = ModelConfiguration(
                schema: schema,
                isStoredInMemoryOnly: true,
                groupContainer: .automatic,
                cloudKitDatabase: .none
            )
            // Bellek içi konteyner da açılamıyorsa kurtarılacak bir durum yok.
            return try! ModelContainer(
                for: schema,
                migrationPlan: migrationPlan,
                configurations: [memoryConfig]
            )
        }
    }()

    /// Kalıcı store açılamadı ve bellek içi konteynere düşüldü.
    ///
    /// Bu durumda uygulama ÇALIŞIYOR görünüyor ama her not uygulama kapanınca
    /// yok oluyor. Sessiz bırakmak kabul edilemez; ayrıca yetim temizliği bu
    /// bayrağa bakıp hiçbir şey silmemeli — boş bir veritabanında diskteki TÜM
    /// kayıtlar yetim görünür.
    public nonisolated(unsafe) private(set) static var isEphemeral = false

    private static func ensureApplicationSupportExists() {
        let fm = FileManager.default
        guard let directory = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              !fm.fileExists(atPath: directory.path)
        else { return }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Testler ve önizlemeler için izole, diske dokunmayan konteyner.
    public static func inMemory() throws -> ModelContainer {
        try ModelContainer(
            for: schema,
            migrationPlan: migrationPlan,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
        )
    }
}

// MARK: - Yarım kalan kayıt

/// Açılışta "yazılmakta olan dosya" işaretine bakmanın sonucu.
public enum InterruptedRecordingOutcome: Sendable, Equatable {
    /// Dosya `.failed` bir nota bağlandı; artık listede görünüyor.
    case adopted(NoteSummary)
    /// İşaret bayat: dosya yok, bir saniyeden kısa ya da zaten bir nota bağlı.
    /// İşaret temizlenebilir.
    case nothingToAdopt
    /// Kalıcı store yok. Not bellekte kalacağı için YAZILMADI; işaret
    /// korunmalı ki sağlıklı bir açılışta yeniden denensin.
    case deferred
}

// MARK: - Yönetici

@ModelActor
public actor DatabaseManager: NoteRepository {

    public static let shared = DatabaseManager(modelContainer: AuraModelContainer.shared)

    /// `all()` üst sınırı. Panel yalnızca son kayıtları gösteriyor ve her
    /// yazma bu listeyi geri döndürüyor; tüm arşivi (tam transkriptleriyle)
    /// her seferinde aktör sınırından geçirmenin anlamı yok.
    public static let recentLimit = 500

    /// Bir dosyanın yetim sayılması için gereken en küçük yaş.
    ///
    /// Temizlik "veritabanı doğru" varsayımıyla KALICI siliyor. Yeni bir
    /// dosyanın notu henüz yazılmamış olabilir (kayıt sürüyor, işleme
    /// başlamak üzere, kurtarma henüz koşmadı); bir gün beklemek bu
    /// pencerelerin hepsini kapatıyor ve kaybedilen tek şey, gerçek bir
    /// yetimin diskte bir gün fazla durması.
    public static let orphanMinimumAge: TimeInterval = 24 * 60 * 60

    /// 16 kHz · mono · 16 bit PCM: saniyede 32.000 bayt (bkz. `RecordingSink`).
    static let wavBytesPerSecond: Double = 32_000
    /// Kanonik WAV başlığı. Gerçek başlık biraz daha uzun olabilir; fark
    /// saniyenin onda biri düzeyinde ve süre zaten bir kestirim.
    static let wavHeaderBytes: Int64 = 44
    /// Bundan kısa yarım kayıt nota çevrilmez — kayıt ekranı da bir
    /// saniyenin altını not olarak saklamıyor.
    static let minimumAdoptableSeconds: Double = 1

    // MARK: Test yalıtımı

    // `@ModelActor` kurucuyu kendisi üretiyor; bu yüzden ortam kurucudan
    // değil, varsayılanı olan saklı özelliklerden enjekte ediliyor.
    //
    // Neden gerekli: testler eskiden GERÇEK `Documents/Recordings` dizinini ve
    // App Group'taki ortak "aktif kayıt" anahtarını kullanıyordu. Paketler
    // paralel koştuğu için birinin temizliği diğerinin dosyasını siliyor, biri
    // diğerinin işaretini eziyordu — sahte kırmızı CI.
    private var recordingsDirectoryOverride: URL?
    private var activeRecordingOverride: (@Sendable () -> String?)?
    private var unsavedRecordingOverride: (@Sendable (String) -> UnsavedRecordingNote?)?

    /// YALNIZ TESTLER: ses dizinini, aktif kayıt işaretini ve "notu
    /// yazılamamış kayıt" kayıtlarını bu örnek için sabitler. Üretim kodu
    /// çağırmaz.
    ///
    /// `unsavedRecording` varsayılanı "kayıt yok": yalıtılmış bir test App
    /// Group'taki ORTAK kayıtları okumamalı, yoksa paralel koşan bir kayıt
    /// testinin bıraktığı kayıt bu testin bağladığı notun modunu değiştirirdi.
    func useIsolatedEnvironment(
        recordingsDirectory: URL,
        activeRecording: @escaping @Sendable () -> String? = { nil },
        unsavedRecording: @escaping @Sendable (String) -> UnsavedRecordingNote? = { _ in nil }
    ) {
        recordingsDirectoryOverride = recordingsDirectory
        activeRecordingOverride = activeRecording
        unsavedRecordingOverride = unsavedRecording
    }

    /// YALNIZ TESTLER: bundan sonraki her `save` başarısız sayılır.
    ///
    /// SwiftData'da bir kaydı gerçekten düşürmek (dolu disk, bozuk store)
    /// testte kurulamıyor; ama asıl sınanması gereken `save`in kendisi değil,
    /// başarısızlıktan SONRA bağlamda ne kaldığı. Hata `save`in tam yerinde
    /// üretildiği için geri alma yolu üretimdekiyle aynı.
    private var simulatesSaveFailure = false

    func simulateSaveFailures(_ enabled: Bool) {
        simulatesSaveFailure = enabled
    }

    /// `simulateSaveFailures` ile üretilen hata.
    struct SimulatedSaveFailure: Error {}

    /// Bekleyen değişiklikleri yazar; yazamazsa HEPSİNİ geri alır ve hatayı
    /// yeniden fırlatır.
    ///
    /// Geri alma şart: aktörün `ModelContext`i uzun ömürlü ve bütün yazmalar
    /// onu paylaşıyor. Başarısız bir `save` değişikliği bağlamda bırakıyordu;
    /// sonraki okumalar onu "kaydedilmiş" gibi döndürüyor (not detayı, hata
    /// sonrası `reload` ile İŞARETLİ hâli geri getiriyordu) ve sonraki ilgisiz
    /// herhangi bir başarılı `save` onu kullanıcının haberi olmadan diske
    /// yazıyordu — kullanıcıya "kaydedilemedi" dedikten sonra.
    private func commit() throws {
        do {
            if simulatesSaveFailure { throw SimulatedSaveFailure() }
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    /// Bu dosya için "notu yazılamadı" kaydı (bkz. `UnsavedRecordingNote`).
    private func unsavedRecordingInfo(for fileName: String) -> UnsavedRecordingNote? {
        let info: UnsavedRecordingNote?
        if let unsavedRecordingOverride {
            info = unsavedRecordingOverride(fileName)
        } else {
            info = AudioRecorderService.unsavedRecordingNote(named: fileName)
        }
        // Kayıt başka bir dosyanınsa yok say: modu yanlış nota taşımaktansa
        // çökmüş kayıt varsayımına (cihaz içi) düşmek güvenli.
        guard let info, info.fileName == fileName else { return nil }
        return info
    }

    private var recordingsDirectoryInUse: URL {
        recordingsDirectoryOverride ?? Self.recordingsDirectory
    }

    private func storedAudioURL(for fileName: String) -> URL {
        recordingsDirectoryInUse.appendingPathComponent(fileName)
    }

    /// Henüz bir notu olmasa da silinmemesi gereken ses dosyaları.
    ///
    /// İki grup var: şu an yazılmakta olan dosya ve önceki oturumdan yarım
    /// kalıp notu henüz yazılmamış dosyalar. İkincisi şart: yeni bir kayıt
    /// "aktif" işaretini ezince yarım kalan dosyanın adı yalnızca kayıt
    /// tarafının kenara aldığı listede yaşıyor; temizlik ona bakmasaydı
    /// kurtarma notu yazılmadan dosyayı yetim diye silerdi.
    private func protectedRecordingNames() -> Set<String> {
        if let activeRecordingOverride {
            return Set([activeRecordingOverride()].compactMap { $0 })
        }
        var names = Set(AudioRecorderService.interruptedRecordingFileNames())
        if let active = AudioRecorderService.activeRecordingFileName() {
            names.insert(active)
        }
        return names
    }

    private var isStoreInMemory: Bool {
        modelContainer.configurations.contains(where: \.isStoredInMemoryOnly)
    }

    // MARK: Okuma

    public func all() throws -> [NoteSummary] {
        var descriptor = FetchDescriptor<NoteEntity>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = Self.recentLimit
        return try modelContext.fetch(descriptor).map(\.summary)
    }

    public func note(id: UUID) throws -> NoteSummary? {
        try fetchEntity(id: id)?.summary
    }

    /// Sınırsız sayım. `all().count` 500'de takılıyordu ve Ayarlar'daki not
    /// sayısı büyük arşivde yanlış çıkıyordu.
    public func count() throws -> Int {
        try modelContext.fetchCount(FetchDescriptor<NoteEntity>())
    }

    public func page(offset: Int, limit: Int) throws -> [NoteSummary] {
        guard limit > 0 else { return [] }
        var descriptor = FetchDescriptor<NoteEntity>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        descriptor.fetchOffset = max(0, offset)
        descriptor.fetchLimit = limit
        return try modelContext.fetch(descriptor).map(\.summary)
    }

    /// Bütün arşivde arar.
    ///
    /// Eşleştirme `#Predicate` ile değil burada, aktörün içinde yapılıyor:
    /// arama aksan ve İ/ı duyarsız olmak zorunda ("toplanti" yazan "Toplantı"yı
    /// bulmalı) ve o katlama SQL'e çevrilemiyor. Notlar dilim dilim okunuyor
    /// ve yalnızca eşleşenler DTO'ya çevriliyor; eşleşmeyenlerin transkripti
    /// aktör sınırını hiç geçmiyor.
    public func search(matching query: String, mode: ProcessingMode?, limit: Int) throws -> [NoteSummary] {
        guard limit > 0 else { return [] }
        let needle = NoteSearch.needle(for: query)
        let batchSize = 200

        var matches: [NoteSummary] = []
        var offset = 0

        while matches.count < limit {
            var descriptor = FetchDescriptor<NoteEntity>(
                sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
            )
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = batchSize
            let batch = try modelContext.fetch(descriptor)
            if batch.isEmpty { break }

            for entity in batch {
                if let mode {
                    // Tanınmayan ham değer DTO'da cihaz içi moda düşüyor;
                    // süzgeç de aynı kuralı izlemeli.
                    let entityMode = ProcessingMode(rawValue: entity.modeRaw) ?? .offlineZeroCloud
                    if entityMode != mode { continue }
                }
                guard NoteSearch.matches(
                    needle: needle,
                    title: entity.title,
                    summaryMarkdown: entity.summaryMarkdown,
                    rawTranscript: entity.rawTranscript
                ) else { continue }

                matches.append(entity.summary)
                if matches.count >= limit { break }
            }

            if batch.count < batchSize { break }
            offset += batchSize
        }
        return matches
    }

    /// Bu takvim ayında İŞLENMİŞ kayıtların toplam süresi (dakika).
    ///
    /// Yalnızca `.ready` notlar sayılıyor: bu sayı paywall'da "bu ay şu kadar
    /// işledin" diye gösteriliyor ve işlemesi başarısız olmuş 60 dakikalık bir
    /// kayıt — dakikası hiç düşülmemişken — "60 dk işledin" diye görünüyordu.
    ///
    /// Bilinen sınırı: sayı notlardan türüyor, kota sayacından değil. Silinen
    /// not toplamdan düşer ve takvim ayı kota dönemiyle aynı şey değildir;
    /// bu yüzden bir BAKİYE değil, yalnızca kabaca bir kullanım göstergesi.
    public func minutesUsedThisMonth() throws -> Double {
        let monthStart = Calendar.current.dateInterval(of: .month, for: Date())?.start ?? .distantPast
        let ready = NoteProcessingState.ready.rawValue
        let descriptor = FetchDescriptor<NoteEntity>(
            predicate: #Predicate { $0.createdAt >= monthStart && $0.processingStateRaw == ready }
        )
        let total = try modelContext.fetch(descriptor).reduce(0) { $0 + $1.durationSeconds }
        return total / 60.0
    }

    public func segments(forNote noteID: UUID) throws -> [TranscriptSegment] {
        guard let entity = try fetchEntity(id: noteID) else { return [] }
        return entity.segments
            .sorted { $0.startSeconds < $1.startSeconds }
            .map(\.segment)
    }

    // MARK: Yazma

    @discardableResult
    public func insert(_ note: NoteSummary) throws -> [NoteSummary] {
        if let existing = try fetchEntity(id: note.id) {
            existing.apply(note)
        } else {
            modelContext.insert(NoteEntity(summary: note))
        }
        // Başarısızlıkta geri alınıyor (bkz. `commit`): yoksa yazılamamış not
        // bağlamda kalır, `all()` onu listeler ve sonraki bir yazma onu
        // sessizce kalıcılaştırırdı.
        try commit()
        return try all()
    }

    @discardableResult
    public func updateSummaryMarkdown(
        id: UUID,
        _ transform: @Sendable (String) -> String
    ) throws -> NoteSummary? {
        guard let entity = try fetchEntity(id: id) else { return nil }
        let updated = transform(entity.summaryMarkdown)
        if updated != entity.summaryMarkdown {
            entity.summaryMarkdown = updated
            // Not detayı hata alınca işareti geri alıp depodan yeniden okuyor;
            // geri alma olmasaydı aynı bağlamdan İŞARETLİ hâli okurdu.
            try commit()
        }
        return entity.summary
    }

    @discardableResult
    public func delete(id: UUID) throws -> [NoteSummary] {
        if let entity = try fetchEntity(id: id) {
            let fileName = entity.audioFileName
            modelContext.delete(entity) // segments cascade ile silinir

            // ÖNCE veritabanı, SONRA dosya. Eskiden sıra tersti: `save` hata
            // verirse not duruyor ama sesi gitmiş oluyordu — `.failed` bir not
            // için bu, yeniden işlemenin tek girdisinin kaybı demek.
            //
            // `commit` hata verirse bekleyen silmeyi geri alıyor: bağlamda
            // kalsaydı bir sonraki başarılı `save` onu sessizce uygulardı;
            // kullanıcıya "silinemedi" dedikten sonra notun kendiliğinden
            // kaybolması daha kötü.
            try commit()

            // Ses dosyası da gitmeli; aksi halde sandbox sessizce şişer.
            // Silinemezse sorun değil: artık hiçbir not onu göstermiyor ve
            // yetim temizliği alır.
            if let fileName {
                try? FileManager.default.removeItem(at: storedAudioURL(for: fileName))
            }
        }
        return try all()
    }

    public func replaceSegments(_ segments: [TranscriptSegment], forNote noteID: UUID) throws {
        guard let entity = try fetchEntity(id: noteID) else { return }
        for old in entity.segments {
            modelContext.delete(old)
        }
        entity.segments = segments.map { TranscriptSegmentEntity(segment: $0, note: entity) }
        // Yarım bir değişim (eski bölümler silinmiş, yenileri yazılmamış)
        // bağlamda kalırsa sonraki bir yazma notu bölümsüz bırakabilirdi.
        try commit()
    }

    // MARK: Bakım

    /// Notları koruyarak ses dosyalarını siler.
    ///
    /// Depolama sonsuza kadar büyüyordu ve tek geri kazanma yolu notu —
    /// dolayısıyla transkripti — silmekti. Ses işlendikten sonra ana değer
    /// transkript ve özet; kullanıcı yeri geri isterse ikisini kaybetmemeli.
    ///
    /// İŞLENMEMİŞ notların sesine DOKUNULMUYOR: `.processing` ve `.failed`
    /// durumundaki notlar için ses, tekrar denemenin tek girdisi.
    @discardableResult
    public func discardProcessedAudio() throws -> (removedFiles: Int, freedBytes: Int64) {
        let entities = try modelContext.fetch(FetchDescriptor<NoteEntity>())

        var removed = 0
        var freed: Int64 = 0
        let fileManager = FileManager.default
        let protectedNames = protectedRecordingNames()

        for entity in entities {
            guard entity.processingStateRaw == NoteProcessingState.ready.rawValue,
                  let fileName = entity.audioFileName,
                  !protectedNames.contains(fileName)
            else { continue }

            let url = storedAudioURL(for: fileName)
            guard fileManager.fileExists(atPath: url.path) else { continue }

            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0

            // Silinemeyen dosya "silindi" sayılmaz. Eskiden sonuç yok
            // sayılıyordu: referans kaldırılıyor, bayt sayısı "açılan yer"e
            // ekleniyor, dosya ise diskte duruyordu — kullanıcıya olmayan bir
            // kazanç bildiriliyor ve dosya nottan kopuyordu.
            do {
                try fileManager.removeItem(at: url)
            } catch {
                continue
            }

            // Referans da kaldırılıyor: kalan bir ad olmayan bir dosyayı
            // gösterirdi ve "bu notun sesi var mı" sorusuna yanlış cevap
            // verirdi.
            entity.audioFileName = nil
            removed += 1
            freed += Int64(size)
        }

        // BİLEREK `commit` değil, geri almasız `save`: dosyalar bu noktada
        // diskten çoktan silindi. Geri almak notlara var olmayan dosyaların
        // adlarını geri yazar ve "sesi var mı" sorusunu yalan yapardı. Bekleyen
        // `nil` atamaları gerçeği anlatıyor; bir sonraki başarılı yazmayla
        // diske inmeleri doğru sonuç.
        if removed > 0 { try modelContext.save() }
        return (removed, freed)
    }


    /// Veritabanında karşılığı kalmamış ses dosyalarını temizler.
    ///
    /// Silme KALICI ve "veritabanı doğru" varsayımına dayanıyor; o varsayım
    /// bozulduğunda (store başka konumda boş açıldı, yeniden oluştu) diskteki
    /// her dosya yetim görünür. Üç bağımsız emniyet var: bellek içi store,
    /// boş veritabanı ve yaş eşiği.
    ///
    /// - Parameters:
    ///   - allowEphemeralStore: Bellek içi konteynerde de temizlik yapılsın
    ///     mı. Yalnızca testler için: üretimde bellek içi konteyner "kalıcı
    ///     store açılamadı" demek.
    ///   - minimumAge: Bundan genç dosyalara dokunulmaz. Sıfır ya da negatif
    ///     değer yaş denetimini kapatır (testler için).
    ///   - now: Yaşın ölçüldüğü an.
    @discardableResult
    public func pruneOrphanedRecordings(
        allowEphemeralStore: Bool = false,
        minimumAge: TimeInterval = DatabaseManager.orphanMinimumAge,
        now: Date = Date()
    ) throws -> Int {
        // Bellek içi konteynerde veritabanı BOŞ; her dosya yetim görünür ve
        // temizlik kullanıcının bütün kayıtlarını siler.
        //
        // Global bayrağa DEĞİL, bu örneğin gerçekten kullandığı konteynere
        // bakıyoruz: `pruneOrphanedRecordings` bir örnek metodu ve testler
        // kendi bellek içi konteynerlerini enjekte ediyor.
        guard allowEphemeralStore || !isStoreInMemory else { return 0 }

        let directory = recordingsDirectoryInUse
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]
        ) else { return 0 }

        let entities = try modelContext.fetch(FetchDescriptor<NoteEntity>())

        // Hiç not yokken diskte ses varsa en olası açıklama "kullanıcı her
        // şeyi sildi" değil, "store yanlış yerde/boş açıldı". Disk tabanlı
        // ama boş bir store bellek içi korumasından geçiyordu ve tek açılış
        // bütün sesleri götürüyordu. Bedeli: gerçekten boş bir arşivde
        // kalmış yetim, ilk yeni nota kadar diskte bekler.
        guard !entities.isEmpty else { return 0 }

        var referenced = Set(entities.compactMap(\.audioFileName))

        // Şu anda yazılmakta olan dosya henüz hiçbir notta görünmüyor: dosya
        // kayıt başlar başlamaz oluşuyor, not ise kayıt bitince yazılıyor.
        // Widget/Siri yolunda kayıt açılıştan birkaç yüz ms sonra başlıyor ve
        // tam bu temizlikle çakışabiliyordu — dosya unlink edilirken recorder
        // açık inode'a yazmaya devam ediyor, sonuçta WAV yok oluyordu.
        // Yarım kalıp notu henüz yazılmamış dosyalar da aynı korumada.
        referenced.formUnion(protectedRecordingNames())

        var removed = 0
        for file in files where !referenced.contains(file.lastPathComponent) {
            let values = try? file.resourceValues(
                forKeys: [.contentModificationDateKey, .isDirectoryKey]
            )
            // Alt dizinler ses dosyası değil; onları silmek bizim işimiz değil.
            if values?.isDirectory == true { continue }

            if minimumAge > 0 {
                // Yaşı okunamayan dosya SİLİNMEZ: emin olamadığımız yerde
                // kalıcı silme yapmıyoruz.
                guard let modified = values?.contentModificationDate,
                      now.timeIntervalSince(modified) >= minimumAge
                else { continue }
            }

            do {
                try FileManager.default.removeItem(at: file)
                removed += 1
            } catch {
                continue
            }
        }
        return removed
    }

    /// Kayıt SIRASINDA ölen oturumun sesini `.failed` bir nota bağlar.
    ///
    /// Not ancak kayıt durunca yazılıyor. Kayıt sürerken uygulama ölürse
    /// (jetsam, çökme, kullanıcı) geriye yalnızca WAV ve "aktif kayıt" işareti
    /// kalıyordu: kullanıcı kaydını hiçbir yerde göremiyor, bir sonraki kayıt
    /// işareti eziyor ve dosya yetim diye siliniyordu — 40 dakikalık
    /// toplantının 39. dakikasında ölen uygulama kaydın tamamını götürüyordu.
    ///
    /// Dosyanın OKUNABİLİR olduğu garanti değil: WAV başlığı kayıt düzgün
    /// kapanmadan yazılmamış olabilir ve bu ancak cihazda doğrulanabilir.
    /// Sebep metni bunu açıkça söylüyor; okunamasa bile kayıt listede durur
    /// ve kararı kullanıcı verir.
    ///
    /// İkinci bir kaynak da aynı yoldan geliyor: kaydı düzgün bitmiş ama notu
    /// veritabanına yazılamamış dosya. Onu ayıran şey kayıt ekranının bıraktığı
    /// `UnsavedRecordingNote`; varsa mod, şablon ve başlık oradan alınıyor ve
    /// gerekçe nötr. Yoksa (gerçekten çökmüş kayıt) cihaz içi varsayılıyor.
    ///
    /// - Parameters:
    ///   - fileName: Kayıt tarafının yarım kaldığını bildirdiği dosya
    ///     (`AudioRecorderService.recoverInterruptedRecordings()`). Canlı kaydı
    ///     ayırmak onun işi; burada işaret yeniden OKUNMUYOR, çünkü bu metot
    ///     arka planda koşuyor ve o sırada başlamış yeni bir kaydın işaretini
    ///     "yarım kalmış" sanabilirdi.
    ///   - durationSeconds: Kayıt tarafının dosya uzunluğundan ölçtüğü süre.
    ///     Verilmezse süre dosya boyutundan kestiriliyor.
    @discardableResult
    public func adoptInterruptedRecording(
        fileName: String?,
        durationSeconds: Double? = nil,
        allowEphemeralStore: Bool = false,
        now: Date = Date()
    ) throws -> InterruptedRecordingOutcome {
        guard let fileName, !fileName.isEmpty else { return .nothingToAdopt }

        // İşaret yalnızca dosya ADI taşır. Yol ayırıcı içeren bir değer
        // Recordings dizininin dışını gösterebilir; ona güvenmiyoruz.
        guard fileName == URL(fileURLWithPath: fileName).lastPathComponent else {
            return .nothingToAdopt
        }

        let url = storedAudioURL(for: fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return .nothingToAdopt }

        // Bellek içi store'a yazılan not uygulama kapanınca yok olur; işareti
        // de temizlersek dosya bir sonraki sağlıklı açılışta sahipsiz kalırdı.
        guard allowEphemeralStore || !isStoreInMemory else { return .deferred }

        // Zaten bir notun sesi mi? (Dosya adı eşleşmesi Swift tarafında:
        // isteğe bağlı alan üzerinde `#Predicate` yazmaya değmeyecek kadar
        // seyrek koşan bir yol — yalnız açılışta ve yalnız işaret varken.)
        let entities = try modelContext.fetch(FetchDescriptor<NoteEntity>())
        guard !entities.contains(where: { $0.audioFileName == fileName }) else {
            return .nothingToAdopt
        }

        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
        let seconds = durationSeconds
            ?? Self.estimatedDuration(forFileBytes: Int64(values?.fileSize ?? 0))
        // Çok kısa dosya nota değmez; referanssız kaldığı için temizlik alır.
        guard seconds >= Self.minimumAdoptableSeconds else { return .nothingToAdopt }

        let note: NoteSummary
        if let unsaved = unsavedRecordingInfo(for: fileName) {
            // Kayıt KESİLMEDİ: kullanıcı durdurdu, dosya düzgün kapandı; düşen
            // yalnızca notun veritabanına yazılmasıydı. Eskiden bu dosya da
            // "aktif kayıt" diye yeniden işaretleniyor ve çökmüş kayıt gibi
            // bağlanıyordu: "uygulama kayıt sürerken kapandı" diyen yanlış bir
            // gerekçe ve zorla cihaz içi mod. Bulut modunda ses işlemeye çoktan
            // gönderilmiş olabileceği için Zero-Cloud rozeti yalan olurdu; mod
            // ve şablon bu yüzden kayıt ekranının bıraktığı kayıttan geliyor.
            let title = unsaved.title.trimmingCharacters(in: .whitespacesAndNewlines)
            note = NoteSummary(
                title: title.isEmpty ? Self.interruptedTitle(for: unsaved.createdAt) : unsaved.title,
                createdAt: unsaved.createdAt,
                durationSeconds: seconds,
                mode: unsaved.mode,
                template: unsaved.template,
                summaryMarkdown: "",
                rawTranscript: "",
                audioFileName: fileName,
                sourceTrigger: unsaved.sourceTrigger,
                processingState: .failed,
                failureReason: Self.unsavedNoteReason
            )
        } else {
            let createdAt = values?.creationDate ?? now
            note = NoteSummary(
                title: Self.interruptedTitle(for: createdAt),
                createdAt: createdAt,
                durationSeconds: seconds,
                // Mod ve şablon bilinmiyor (ikisi de kayıt ekranında yaşıyordu).
                // Cihaz içi varsayılıyor: ses o ana kadar cihazdan çıkmadı ve
                // kullanıcıya sormadan buluta gönderecek bir varsayılan olamaz.
                mode: .offlineZeroCloud,
                template: .quickNotes,
                summaryMarkdown: "",
                rawTranscript: "",
                audioFileName: fileName,
                sourceTrigger: .manual,
                processingState: .failed,
                failureReason: String(localized: "Kayıt yarıda kesildi: uygulama kayıt sürerken kapandı. Ses dosyası duruyor; yeniden işlemeyi deneyebilirsin, ama dosya düzgün kapanmadığı için okunamayabilir.")
            )
        }

        modelContext.insert(NoteEntity(summary: note))
        // Yazılamazsa bekleyen ekleme geri alınıyor: işaret açılışta korunuyor
        // ve bir sonraki açılış yeniden deneyecek; bağlamda kalan ekleme sonraki
        // bir yazmayla diske inseydi aynı dosyaya ikinci bir not doğabilirdi.
        try commit()
        return .adopted(note)
    }

    /// Notu yazılamamış (ama kaydı düzgün bitmiş) dosyanın bağlandığı notun
    /// gerekçesi. Nötr: kayıt kesilmedi, dosya sağlam; yalnızca not eksikti.
    static var unsavedNoteReason: String {
        String(localized: "Kaydın notu yazılamamıştı. Ses dosyası duruyor; yeniden işlemeyi deneyebilirsin.")
    }

    private static func interruptedTitle(for date: Date) -> String {
        let stamp = date.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "Yarım kalan kayıt · \(stamp)")
    }

    /// Dosya boyutundan kestirilen kayıt süresi.
    ///
    /// Yarım kalan kayıtta gerçek süreyi bilen tek şey (kaydedici) öldü.
    /// Süre kota kapısının ve faturalamanın girdisi olduğu için sıfır
    /// bırakılamaz: sıfır süreli not bedavaya işlenirdi.
    static func estimatedDuration(forFileBytes bytes: Int64) -> Double {
        Double(max(0, bytes - wavHeaderBytes)) / wavBytesPerSecond
    }

    /// Açılışta `.processing` durumunda kalmış notları `.failed` yapar.
    ///
    /// Uygulama açılırken hiçbir işleme sürüyor olamaz; bu durumda kalmış bir
    /// not, önceki oturumun ortasında öldürüldüğü (jetsam, çökme, kullanıcı)
    /// anlamına geliyor. Öyle bırakılırsa not listede sonsuza kadar
    /// "İşleniyor" görünür. `.failed` not ise not detayındaki yeniden işleme
    /// kartından tekrar denenebiliyor — sebep metnindeki söz ona dayanıyor.
    @discardableResult
    public func recoverInterruptedProcessing(
        reason: String = String(localized: "İşleme yarıda kesildi. Ses duruyor, tekrar deneyebilirsin.")
    ) throws -> Int {

        let pending = NoteProcessingState.processing.rawValue
        let descriptor = FetchDescriptor<NoteEntity>(
            predicate: #Predicate { $0.processingStateRaw == pending }
        )

        let stuck = try modelContext.fetch(descriptor)
        guard !stuck.isEmpty else { return 0 }

        for note in stuck {
            note.processingStateRaw = NoteProcessingState.failed.rawValue
            note.failureReason = reason
        }
        // Yarım kalan durum değişikliği bağlamda kalmasın: açılışta bu
        // çağrının hemen ardından başka yazmalar geliyor.
        try commit()
        return stuck.count
    }

    // MARK: Yardımcılar

    /// Parametre adı bilerek `id` değil: `#Predicate` içinde `$0.id` ile
    /// karışmasın ve makro doğru sembolü yakalasın.
    private func fetchEntity(id target: UUID) throws -> NoteEntity? {
        var descriptor = FetchDescriptor<NoteEntity>(predicate: #Predicate { $0.id == target })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    public static var recordingsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    public static func audioURL(for fileName: String) -> URL {
        recordingsDirectory.appendingPathComponent(fileName)
    }
}
