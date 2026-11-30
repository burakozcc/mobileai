//
//  OfflineModelManager.swift
//  AuraVoice
//
//  Cihaz içi modellerin indirilmesi, kurulum kaydı ve silinmesi.
//
//  WhisperKit'in disk yerleşimine bağımlı kalmamak için `download` çağrısının
//  döndürdüğü klasör yolu bir kurulum kaydına yazılır; motor da modeli bu
//  kayıttaki yoldan yükler. Paket kendi klasör şemasını değiştirse bile
//  uygulama bozulmaz.
//
//  Kayıttaki yol `modelsDirectory`'ye GÖRELİ tutulur (bkz. `Installation`).
//

import Foundation
// Bkz. WhisperKitEngine.swift — paket Sendable benimsemedi.
@preconcurrency import WhisperKit

public actor OfflineModelManager {

    public static let shared = OfflineModelManager()


    // MARK: - İndirme artıkları

    /// WhisperKit'in kullandığı Hugging Face deposu.
    nonisolated static var speechRepositoryID: String { "argmaxinc/whisperkit-coreml" }

    /// Anlık görüntülerin indiği kök.
    ///
    /// KAYNAKTAN DOĞRULANDI, tahmin değil: `WhisperKit.download` bir
    /// `HubApi(downloadBase:)` kurup `snapshot(from:matching:)` çağırıyor;
    /// `HubApi.localRepoLocation` ise `downloadBase/<repo.type>/<repo.id>`
    /// döndürüyor (swift-transformers 573e5c9, HubApi.swift:618-620:
    /// https://github.com/huggingface/swift-transformers/blob/573e5c9036c2f136b3a8a071da8e8907322403d0/Sources/Hub/HubApi.swift#L618-L620).
    nonisolated static func speechRepositoryRoot(in directory: URL = modelsDirectory) -> URL {
        directory
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(speechRepositoryID, isDirectory: true)
    }

    /// Bir varyantın diskteki BÜTÜN izleri.
    ///
    /// İki klasör yetiyor çünkü yarım dosyalar ve metadata, anlık görüntüyle
    /// AYNI göreli yolu izliyor: `<kök>/.cache/huggingface/download/<varyant>/…`
    /// (HubApi.swift:895-900, `metadataDestination` ve `incompleteDestination`:
    /// https://github.com/huggingface/swift-transformers/blob/573e5c9036c2f136b3a8a071da8e8907322403d0/Sources/Hub/HubApi.swift#L895-L900).
    /// Bu yüzden temizlik varyantla sınırlı kalıyor ve komşu bir modeli
    /// bozamıyor — kör bir `.cache` silme öyle olmazdı.
    nonisolated static func speechArtifacts(
        for variant: WhisperKitEngine.Variant,
        in directory: URL = modelsDirectory
    ) -> [URL] {
        let root = speechRepositoryRoot(in: directory)
        return [
            root.appendingPathComponent(variant.rawValue, isDirectory: true),
            root
                .appendingPathComponent(".cache", isDirectory: true)
                .appendingPathComponent("huggingface", isDirectory: true)
                .appendingPathComponent("download", isDirectory: true)
                .appendingPathComponent(variant.rawValue, isDirectory: true)
        ]
    }

    /// İptal ya da hata sonrası yarım kalmış indirmeyi siler.
    ///
    /// KURULU varyanta asla dokunmuyor: sicilde kaydı varsa dosyalar çalışan
    /// bir modele ait ve silmek kullanıcının indirdiği 627 MB'ı çöpe atardı.
    @discardableResult
    nonisolated static func discardIncompleteSpeechDownload(
        variant: WhisperKitEngine.Variant,
        in directory: URL = modelsDirectory
    ) -> Int64 {
        guard !isDownloaded(variant: variant, in: directory) else { return 0 }

        let fileManager = FileManager.default
        var freed: Int64 = 0

        for url in speechArtifacts(for: variant, in: directory) {
            guard fileManager.fileExists(atPath: url.path) else { continue }
            freed += directorySize(at: url)
            try? fileManager.removeItem(at: url)
        }
        return freed
    }

    // MARK: - Kurulum kaydı

    public struct Installation: Codable, Sendable, Identifiable, Hashable {
        public let variant: String
        /// Model klasörü, `modelsDirectory`'ye GÖRELİ.
        ///
        /// Eskiden `WhisperKit.download`'un döndürdüğü MUTLAK yoldu
        /// (…/Containers/Data/Application/<UUID>/Library/…). iOS o UUID'li
        /// kapsayıcı yolunu uygulama güncellemesinde ya da yedekten dönüşte
        /// değiştirebiliyor; değiştiği gün kayıt var olmayan bir klasörü
        /// gösteriyor, bütün modeller "kurulu değil" oluyor ve kullanıcı
        /// diskte duran 627 MB'ı yeniden indirmeye zorlanıyordu — çevrimdışıysa
        /// cihaz içi mod hiç açılmıyordu. Ses dosyalarında aynı sebeple
        /// yalnızca dosya adı saklanıyor.
        ///
        /// Alanın adı değişmedi ki eski kayıtlar çözülebilsin; içindeki eski
        /// mutlak yollar okunurken göreliye çevriliyor (`relativeFolderPath`).
        public let folderPath: String
        public let installedAt: Date
        public let sizeBytes: Int64

        public var id: String { variant }

        /// Varsayılan model dizinine göre klasörün bugünkü yeri.
        public var folderURL: URL { resolvedFolderURL(in: OfflineModelManager.modelsDirectory) }

        /// Verilen model dizinine göre klasörün bugünkü yeri.
        public func resolvedFolderURL(in directory: URL) -> URL {
            OfflineModelManager.resolveFolder(folderPath, in: directory)
        }
    }

    public enum DownloadState: Sendable, Equatable {
        case idle
        case downloading(fraction: Double)
        case installed
        case failed(String)
    }

    // MARK: - Yollar

    public nonisolated static var modelsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Models", isDirectory: true)
    }

    /// Model klasörünü iCloud yedeğinden çıkarır.
    ///
    /// App Store inceleme kuralı: yeniden indirilebilir veri yedeklenmemeli.
    /// Bugün 627 MB, nöral özetleyici geldiğinde 1,9 GB — kullanıcının iCloud
    /// alanını bununla doldurmak hem ret sebebi hem de düpedüz kabalık.
    /// Klasör bir kez işaretlenince altındaki her şey kapsanıyor.
    nonisolated static func excludeFromBackup(_ url: URL) {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try target.setResourceValues(values)
        } catch {
            // Yedekleme bayrağı yazılamadıysa uygulama çalışmaya devam etmeli;
            // sessiz kalmasın diye kaydediliyor.
            print("[AuraVoice] Model klasörü yedekten çıkarılamadı: \(error.localizedDescription)")
        }
    }

    /// Kurulum sicilinin model dizinindeki dosya adı.
    static let registryFileName = "installed_models.json"

    // MARK: - Göreli yol

    /// Sicile yazılacak yolu `directory`'ye göreli hâle getirir.
    ///
    /// Üç durum var:
    /// 1. Yol zaten göreli → aynen döner.
    /// 2. Mutlak ve `directory`'nin altında → önek atılır.
    /// 3. Mutlak ama BAŞKA bir kökün altında (eski kapsayıcıdan kalan kayıt,
    ///    ya da `/private/var` ↔ `/var` farkı) → model dizininin adından
    ///    ("Models") sonraki kuyruk alınır. SONDAKİ eşleşme aranıyor: yolun
    ///    başlarında tesadüfen aynı adı taşıyan bir klasör olabilir, bizimki
    ///    ise her zaman en içteki. Hugging Face'in kendi `models` klasörü
    ///    küçük harfli olduğu için karışmıyor.
    ///
    /// Hiçbiri tutmazsa yol olduğu gibi kalır; `resolveFolder` mutlak yolu
    /// mutlak olarak çözer ve klasör yoksa kayıt zaten kurulu sayılmaz.
    nonisolated static func relativeFolderPath(_ path: String, in directory: URL) -> String {
        guard path.hasPrefix("/") else { return path }

        let base = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        if path.hasPrefix(base) {
            return String(path.dropFirst(base.count))
        }

        let marker = "/" + directory.lastPathComponent + "/"
        if let range = path.range(of: marker, options: .backwards) {
            return String(path[range.upperBound...])
        }
        return path
    }

    /// Sicildeki yolu bugünkü model dizinine göre gerçek klasöre çevirir.
    nonisolated static func resolveFolder(_ storedPath: String, in directory: URL) -> URL {
        if storedPath.hasPrefix("/") {
            return URL(fileURLWithPath: storedPath, isDirectory: true)
        }
        return directory.appendingPathComponent(storedPath, isDirectory: true)
    }

    // MARK: - Sorgu (senkron, aktör dışından okunabilir)

    public nonisolated static func installations(in directory: URL = modelsDirectory) -> [Installation] {
        let url = directory.appendingPathComponent(registryFileName)
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = (try? decoder.decode([Installation].self, from: data)) ?? []

        return records
            // Eski mutlak kayıtlar burada göreliye çevriliyor; dosyaya ilk
            // sonraki yazmada (kurulum/silme) kalıcılaşıyor. Okuma sırasında
            // yazmıyoruz: bu fonksiyon senkron ve her ekran tazelemesinde
            // çağrılıyor.
            .map { record in
                Installation(
                    variant: record.variant,
                    folderPath: relativeFolderPath(record.folderPath, in: directory),
                    installedAt: record.installedAt,
                    sizeBytes: record.sizeBytes
                )
            }
            // Kayıt var ama klasör silinmişse (kullanıcı depolamayı temizledi)
            // kurulu saymayız.
            .filter { record in
                FileManager.default.fileExists(atPath: record.resolvedFolderURL(in: directory).path)
            }
    }

    public nonisolated static func isDownloaded(
        variant: WhisperKitEngine.Variant,
        in directory: URL = modelsDirectory
    ) -> Bool {
        installations(in: directory).contains { $0.variant == variant.rawValue }
    }

    public nonisolated static func installedFolder(
        variant: WhisperKitEngine.Variant,
        in directory: URL = modelsDirectory
    ) -> URL? {
        let record = installations(in: directory).first { $0.variant == variant.rawValue }
        return record?.resolvedFolderURL(in: directory)
    }

    /// Offline mod için gereken her şey hazır mı? (ASR modeli; özetleyici
    /// çıkarımsal olduğu için ek model gerektirmez.)
    public nonisolated static func isOfflineReady(in directory: URL = modelsDirectory) -> Bool {
        !installations(in: directory).isEmpty
    }

    /// Motorun kullanacağı varyant: KURULU olanların en iyisi.
    ///
    /// Eskiden `isOfflineReady` herhangi bir kurulu varyantta true dönüyordu
    /// ama motor `.base`'e sabitti. Yalnızca "Hızlı (küçük)" ya da yalnızca
    /// "Yüksek doğruluk" indiren kullanıcı yeşil "Kurulu" rozetini görüyor,
    /// mod seçimi kabul ediliyor ve kayıt sonunda `offlineModelMissing`
    /// alıyordu — cihazda düzeltmenin yolu da yoktu.
    public nonisolated static func activeVariant(
        in directory: URL = modelsDirectory
    ) -> WhisperKitEngine.Variant? {
        let installed = Set(installations(in: directory).map(\.variant))
        guard !installed.isEmpty else { return nil }
        return WhisperKitEngine.Variant.best(from: installed)
    }

    // MARK: - Kurulum

    /// Varyant başına SÜREN indirme. Bkz. `install(variant:progress:)`.
    private let installFlights = SingleFlight<Installation>()

    /// Modeli indirir ve kurulum kaydına yazar. Zaten kuruluysa doğrudan döner.
    ///
    /// AYNI varyant için ikinci çağrı yeni bir indirme BAŞLATMIYOR, süren
    /// indirmeye katılıyor. Neden: iki indirme aynı klasöre yazıyordu
    /// (`speechArtifacts` varyanta göre, çağrıya göre değil). Biri hata ya da
    /// iptalle bittiğinde `discardIncompleteSpeechDownload` ötekinin yarım
    /// dosyalarını — hatta tamamlanmak üzere olan indirmesini — siliyordu;
    /// sicile henüz yazılmadığı için "kurulu" guard'ı onu koruyamıyordu.
    /// Aktör yalıtımı bunu engellemiyor: `WhisperKit.download` beklenirken
    /// aktör yeniden girişe açık.
    ///
    /// Katılan çağıran ilerleme almıyor (indirme başlatanın geri çağrısına
    /// bağlı); yalnız sonunda 1.0 görüyor.
    @discardableResult
    public func install(
        variant: WhisperKitEngine.Variant,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Installation {

        if let existing = Self.installations().first(where: { $0.variant == variant.rawValue }) {
            progress?(1.0)
            return existing
        }

        let record = try await installFlights.run(key: variant.rawValue) {
            try await self.performInstall(variant: variant, progress: progress)
        }
        progress?(1.0)
        return record
    }

    /// Asıl indirme + sicil yazımı. Varyant başına aynı anda EN FAZLA bir
    /// kez çalışıyor (`installFlights`).
    private func performInstall(
        variant: WhisperKitEngine.Variant,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> Installation {

        // Yeniden bakılıyor: `install`'daki denetimle bu satır arasında
        // önceki bir uçuş bitip sicile yazmış olabilir.
        if let existing = Self.installations().first(where: { $0.variant == variant.rawValue }) {
            return existing
        }

        let directory = Self.modelsDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.excludeFromBackup(directory)

        let folderURL: URL
        do {
            folderURL = try await WhisperKit.download(
                variant: variant.rawValue,
                downloadBase: directory,
                useBackgroundSession: false,
                progressCallback: { fileProgress in
                    progress?(fileProgress.fractionCompleted)
                }
            )
        } catch {
            // Yarım kalan dosyaları BURADA siliyoruz. `remove(variant:)`
            // yalnızca sicile yazılmış klasörleri siliyor, iptal edilen
            // indirme ise hiç sicile girmiyor — o baytlar sonsuza kadar
            // diskte kalıyordu.
            Self.discardIncompleteSpeechDownload(variant: variant)

            // İptal kullanıcının kararı; sarmalanırsa çağıran onu hatadan
            // ayırt edemiyor ve satırda kalıcı kırmızı bir uyarı bırakıyor.
            if error is CancellationError { throw error }
            throw AuraError.engineFailure(String(localized: "Model indirilemedi: \(error.localizedDescription)"))
        }

        let record = Installation(
            variant: variant.rawValue,
            folderPath: Self.relativeFolderPath(folderURL.path, in: directory),
            installedAt: Date(),
            sizeBytes: Self.directorySize(at: folderURL)
        )

        var records = Self.installations().filter { $0.variant != variant.rawValue }
        records.append(record)
        try persist(records)

        return record
    }

    // MARK: - Kaldırma

    /// İndirilen modelin gerçekten YÜKLENEBİLDİĞİNİ doğrular.
    ///
    /// NEDEN İNDİRME ANINDA: yükleme ilk kez kayıt sonunda deneniyordu ve
    /// orada başarısız olması, kullanıcının 45 dakikalık toplantıyı
    /// kaydettikten sonra "Model yüklenemedi" duyması demekti. Ağ HÂLÂ
    /// varken denemek, sorunu kullanıcı uçağa binmeden önce yüzeye çıkarıyor.
    ///
    /// Başarısızlıkta kurulum kaydı ve dosyalar siliniyor: "kurulu ama
    /// açılmıyor" diye bir ara durum kalmamalı — Ayarlar yeşil "KURULU"
    /// gösterirken her kayıt patlardı.
    public func verifyInstallation(variant: WhisperKitEngine.Variant) async throws {
        do {
            try await WhisperKitEngine(variant: variant).prepare()
        } catch {
            try? remove(variant: variant)
            Self.discardIncompleteSpeechDownload(variant: variant)
            throw AuraError.engineFailure(
                String(localized: "Model indirildi ama açılamadı, dosyalar temizlendi. Tekrar deneyin.")
            )
        }
    }

    public func remove(variant: WhisperKitEngine.Variant) throws {
        let records = Self.installations()
        if let record = records.first(where: { $0.variant == variant.rawValue }) {
            try? FileManager.default.removeItem(at: record.folderURL)
        }
        try persist(records.filter { $0.variant != variant.rawValue })
    }

    public func removeAll() throws {
        for record in Self.installations() {
            try? FileManager.default.removeItem(at: record.folderURL)
        }
        try persist([])
    }

    /// Konuşma modellerinin diskte GERÇEKTEN kapladığı yer.
    ///
    /// Eskiden sicildeki kayıtların `sizeBytes` toplamıydı; iptal edilen bir
    /// indirmenin yarım dosyaları hiç sicile girmediği için Ayarlar'daki
    /// toplamda görünmüyordu bile. Kullanıcı 300 MB'ın nereye gittiğini
    /// göremiyordu. Artık ağaç geziliyor.
    public func diskUsageBytes() -> Int64 {
        Self.speechDiskUsageBytes()
    }

    /// `diskUsageBytes`'ın dizin verilebilen hâli (testler geçici kökle çağırıyor).
    ///
    /// GİZLİ DOSYALAR DAHİL. Yarım indirmeler `<kök>/.cache/huggingface/…`
    /// altında duruyor (bkz. `speechArtifacts`) ve `.cache` nokta ile
    /// başlıyor: gizli dosyaları atlayan bir gezinti, bu fonksiyonun var olma
    /// sebebi olan baytları tam da görmüyordu.
    nonisolated static func speechDiskUsageBytes(in directory: URL = modelsDirectory) -> Int64 {
        directorySize(at: speechRepositoryRoot(in: directory), includingHidden: true)
    }

    // MARK: - Yardımcılar

    private func persist(_ records: [Installation]) throws {
        try Self.writeRegistry(records, in: Self.modelsDirectory)
    }

    /// Sicili verilen model dizinine yazar.
    nonisolated static func writeRegistry(_ records: [Installation], in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        let data = try encoder.encode(records)
        try data.write(to: directory.appendingPathComponent(registryFileName), options: .atomic)
    }

    /// Dizinin altındaki dosyaların toplam boyutu.
    ///
    /// - Parameter includingHidden: Varsayılan `false`, çünkü çağıranların
    ///   çoğu "kurulu ağırlık ne kadar" diye soruyor: ayrıştırma modelinin
    ///   20 MB eşiği `.cache` altındaki yarım dosyalarla aşılmamalı. Yarım
    ///   indirmeleri de görmek isteyen (`speechDiskUsageBytes`) `true` geçer.
    nonisolated static func directorySize(at url: URL, includingHidden: Bool = false) -> Int64 {
        let options: FileManager.DirectoryEnumerationOptions = includingHidden ? [] : [.skipsHiddenFiles]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey],
            options: options
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }

    /// "480 MB" biçiminde okunabilir boyut.
    public nonisolated static func formatted(bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - Tekil uçuş

/// Aynı anahtar için SÜREN işi tekilleştirir: ikinci çağıran yeni iş
/// başlatmaz, süren işin sonucunu bekler.
///
/// Ayrı bir tip, çünkü `OfflineModelManager.install` gerçek dizine ve
/// WhisperKit'e bağlı; tekilleştirme kuralı burada sahte bir işle test
/// edilebiliyor.
///
/// İPTAL KURALI: iş, onu bekleyen HERKES iptal edince iptal ediliyor. İlk
/// çağıranın iptali tek başına yetseydi, ikinci ekranın (ya da kapanan bir
/// görünüm modelinin `deinit`'inin) iptali ötekinin indirmesini öldürürdü.
/// İptal edilen bekleyici iş bitene kadar bekliyor (iş sürerken dönerse
/// çağıranı yarım dosyaları temizlemeye davet etmiş olurdu) ve sonuç ne olursa
/// olsun `CancellationError` alıyor — iptal edilmiş bir çağıranın
/// "başarılı" sonuçla devam edip doğrulama/temizlik yapması istenmiyor.
actor SingleFlight<Value: Sendable> {

    private struct Flight {
        let id: UUID
        let task: Task<Value, any Error>
        var waiters: Int
    }

    private var flights: [String: Flight] = [:]

    /// Süren iş sayısı (testler okuyor).
    var activeCount: Int { flights.count }

    /// Anahtardaki işi bekleyen çağıran sayısı (testler okuyor: ikinci
    /// çağıranın GERÇEKTEN katıldığını görmeden kapıyı açmamak için).
    func waiterCount(for key: String) -> Int { flights[key]?.waiters ?? 0 }

    func run(
        key: String,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {

        // İptal edilmiş ama henüz BİTMEMİŞ bir işe katılmak yeni çağıranı
        // haksız yere `CancellationError`la döndürürdü; yanına ikinci bir iş
        // başlatmak ise tam da kapatılan çakışmayı (aynı klasöre iki yazar)
        // geri getirirdi. O yüzden ölmekte olan işin bitmesi bekleniyor.
        while let dying = flights[key], dying.task.isCancelled {
            _ = await dying.task.result
            if flights[key]?.id == dying.id { flights[key] = nil }
        }

        let flight: Flight
        if var existing = flights[key] {
            existing.waiters += 1
            flights[key] = existing
            flight = existing
        } else {
            flight = Flight(id: UUID(), task: Task { try await operation() }, waiters: 1)
            flights[key] = flight
        }

        let id = flight.id
        let task = flight.task
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            Task { await self.release(key: key, id: id) }
        }

        // İş bitti: kaydı ilk dönen bekleyici siliyor. Kimlik denetimi,
        // arada başlamış YENİ bir işin kaydını silmemek için.
        if flights[key]?.id == id { flights[key] = nil }

        if Task.isCancelled { throw CancellationError() }
        return try result.get()
    }

    /// İptal edilen bekleyiciyi düşer; kimse kalmadıysa işi iptal eder.
    private func release(key: String, id: UUID) {
        guard var flight = flights[key], flight.id == id else { return }
        flight.waiters -= 1
        if flight.waiters <= 0 {
            flight.task.cancel()
        }
        flights[key] = flight
    }
}
