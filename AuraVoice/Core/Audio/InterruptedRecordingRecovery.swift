//
//  InterruptedRecordingRecovery.swift
//  AuraVoice
//
//  Kayıt SIRASINDA ölen oturumun (çökme, jetsam, kullanıcının uygulamayı
//  öldürmesi) sesini geri kazanmak için kayıt tarafının sağladığı yardımcılar.
//
//  NEDEN GEREKLİ: Not ancak kayıt durdurulduktan sonra yazılıyor. Kayıt
//  sürerken ölen süreçte WAV diskte kalıyor ama hiçbir not onu göstermiyor;
//  "aktif kayıt" işareti açılışta hâlâ duruyor ve bir sonraki kayıt onun
//  üzerine yazınca dosya yetim sayılıp siliniyordu. 40 dakikalık toplantının
//  39. dakikasında ölen uygulama kaydın tamamını kaybettiriyordu.
//
//  İŞ BÖLÜMÜ: Bu dosya yalnızca "hangi dosya yarım kaldı, kaç saniye ses
//  içeriyor, başlığı geçerli mi" sorularını yanıtlıyor. Dosyayı bir NOTA
//  çevirmek depolama katmanının işi (açılışta, yetim temizliğinden ÖNCE):
//
//      for kayit in AudioRecorderService.recoverInterruptedRecordings() {
//          // `.failed` durumlu notu yaz (audioFileName: kayit.fileName,
//          // durationSeconds: kayit.durationSeconds), SONRA:
//          AudioRecorderService.forgetInterruptedRecording(named: kayit.fileName)
//      }
//
//  İşaret, not yazıldıktan SONRA kaldırılıyor: arada süreç yine ölürse bir
//  sonraki açılış aynı dosyayı tekrar bulur.
//

import Foundation

// MARK: - WAV başlığı onarımı

/// Yarım kapanmış bir WAV dosyasının boyut alanlarını dosya uzunluğundan
/// yeniden yazar.
///
/// `AVAudioFile` RIFF ve `data` boyutlarını dosyayı KAPATIRKEN yazıyor. Süreç
/// kayıt sırasında ölürse örnekler diskte ama başlık "0 bayt ses" diyor
/// olabilir ve dosyayı açan her okuyucu boş kayıt görür. Bunun gerçekten böyle
/// olup olmadığı cihazda doğrulanmadı; onarım her iki durumda da zararsız:
/// alanlar zaten doğruysa dosyaya dokunulmuyor.
public enum WAVHeaderRepair {

    /// Başlıktan okunan yerleşim.
    public struct Layout: Sendable, Equatable {
        /// `data` yığınının 4 baytlık boyut alanının dosyadaki konumu.
        public let dataSizeOffset: Int
        /// İlk ses örneğinin dosyadaki konumu.
        public let dataStart: Int
        /// Saniyedeki bayt sayısı (`fmt ` yığınından).
        public let byteRate: Int
        /// Bir çerçevenin bayt boyu (`fmt ` yığınından).
        public let blockAlign: Int

        public init(dataSizeOffset: Int, dataStart: Int, byteRate: Int, blockAlign: Int) {
            self.dataSizeOffset = dataSizeOffset
            self.dataStart = dataStart
            self.byteRate = byteRate
            self.blockAlign = blockAlign
        }
    }

    /// Başlığın yazılması gereken boyut alanları.
    public struct Sizes: Sendable, Equatable {
        /// RIFF boyutu (dosyanın 4. baytına yazılır).
        public let riff: UInt32
        /// `data` yığınının boyutu.
        public let data: UInt32
        /// Bu kadar baytın karşılık geldiği süre.
        public let durationSeconds: Double
    }

    /// Yığınları gezerek `data` yığınının yerini bulur.
    ///
    /// Sabit "44 bayt" varsayımı YANLIŞ olurdu: Core Audio başlığı sayfa
    /// sınırına hizalamak için `fmt ` ile `data` arasına `FLLR` dolgu yığını
    /// koyabiliyor. Yarım kapanışta bozuk olabilecek tek alan `data`nın kendi
    /// boyutu; ondan önceki yığınlar dosya açılırken yazıldığı için güvenilir.
    public static func layout(ofHeader bytes: [UInt8]) -> Layout? {
        guard bytes.count >= 12,
              hasTag("RIFF", in: bytes, at: 0),
              hasTag("WAVE", in: bytes, at: 8)
        else { return nil }

        var offset = 12
        var byteRate = 0
        var blockAlign = 0

        while offset + 8 <= bytes.count {
            let size = Int(littleEndian32(bytes, at: offset + 4))

            if hasTag("data", in: bytes, at: offset) {
                // Biçim bilinmeden süre hesaplanamaz.
                guard byteRate > 0, blockAlign > 0 else { return nil }
                return Layout(
                    dataSizeOffset: offset + 4,
                    dataStart: offset + 8,
                    byteRate: byteRate,
                    blockAlign: blockAlign
                )
            }

            if hasTag("fmt ", in: bytes, at: offset) {
                // Gövde: biçim(2) kanal(2) örnekleme(4) baytHızı(4) blok(2) bit(2)
                guard size >= 16, offset + 8 + 16 <= bytes.count else { return nil }
                byteRate = Int(littleEndian32(bytes, at: offset + 16))
                blockAlign = Int(littleEndian16(bytes, at: offset + 20))
            }

            // Yığınlar çift bayta hizalanır.
            offset += 8 + size + (size % 2)
        }
        return nil
    }

    /// Dosya uzunluğundan doğru boyut alanlarını hesaplar.
    ///
    /// Sondaki yarım çerçeve atılıyor: süreç bir örneğin ortasında ölmüş
    /// olabilir ve tek baytlık artık, 16 bit okuyucuda bütün kanalı kaydırır.
    public static func sizes(fileLength: Int64, layout: Layout) -> Sizes? {
        guard layout.byteRate > 0, layout.blockAlign > 0 else { return nil }
        let available = fileLength - Int64(layout.dataStart)
        guard available >= 0 else { return nil }

        let audioBytes = available - (available % Int64(layout.blockAlign))
        // RIFF boyutu "RIFF" + boyut alanının kendisi (8 bayt) hariç tutulur.
        let riffBytes = Int64(layout.dataStart) + audioBytes - 8

        return Sizes(
            riff: UInt32(clamping: riffBytes),
            data: UInt32(clamping: audioBytes),
            durationSeconds: Double(audioBytes) / Double(layout.byteRate)
        )
    }

    /// Dosyanın başlığını yerinde onarır ve içerdiği sesin süresini döndürür.
    ///
    /// - Returns: Süre (saniye). Dosya okunamıyorsa ya da WAV değilse `nil`.
    @discardableResult
    public static func repair(fileAt url: URL) -> Double? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sizeValue = attributes[.size] as? NSNumber
        else { return nil }
        let fileLength = sizeValue.int64Value

        guard let handle = try? FileHandle(forUpdating: url) else { return nil }
        defer { try? handle.close() }

        // Dolgu yığınıyla birlikte başlık tek sayfayı (4096) geçmiyor; 64 KB
        // bolca yeterli ve saatlerce süren kaydı belleğe almıyor.
        guard let headData = try? handle.read(upToCount: 65_536) else { return nil }
        let head = [UInt8](headData)

        // Yerel adlar bilerek işlev adlarından farklı: `let layout = layout(…)`
        // kendi başlangıç değerinde kendini kullanan değişken sayılıyor.
        guard let found = Self.layout(ofHeader: head),
              let fixed = Self.sizes(fileLength: fileLength, layout: found)
        else { return nil }

        let currentRiff = littleEndian32(head, at: 4)
        let currentData = littleEndian32(head, at: found.dataSizeOffset)

        // Alanlar zaten doğruysa dosyaya hiç yazma: düzgün kapanmış bir kaydı
        // "onarırken" bozma ihtimalini sıfırlıyor.
        if currentRiff != fixed.riff || currentData != fixed.data {
            do {
                try handle.seek(toOffset: 4)
                try handle.write(contentsOf: Data(littleEndianBytes(fixed.riff)))
                try handle.seek(toOffset: UInt64(found.dataSizeOffset))
                try handle.write(contentsOf: Data(littleEndianBytes(fixed.data)))
            } catch {
                // Başlık yazılamadıysa (salt okunur birim, dolu disk) süreyi
                // yine de bildiriyoruz: örnekler diskte, not onları göstermeli.
                print("[AuraVoice] WAV başlığı onarılamadı: \(error.localizedDescription)")
            }
        }
        return fixed.durationSeconds
    }

    // MARK: Bayt yardımcıları

    private static func hasTag(_ tag: String, in bytes: [UInt8], at offset: Int) -> Bool {
        let expected = Array(tag.utf8)
        guard offset >= 0, offset + expected.count <= bytes.count else { return false }
        return Array(bytes[offset..<(offset + expected.count)]) == expected
    }

    private static func littleEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func littleEndian16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func littleEndianBytes(_ value: UInt32) -> [UInt8] {
        [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF)
        ]
    }
}

// MARK: - Yarım kalan kayıt

/// Önceki oturumda durdurulamadan kalmış bir kayıt.
public struct InterruptedRecording: Sendable, Equatable {
    /// `Documents/Recordings` altındaki dosya adı.
    public let fileName: String
    /// Dosyanın içerdiği sesin süresi (saniye) — başlıktan değil, dosya
    /// uzunluğundan hesaplanır.
    public let durationSeconds: Double

    public init(fileName: String, durationSeconds: Double) {
        self.fileName = fileName
        self.durationSeconds = durationSeconds
    }
}

/// Kaydı düzgün bitmiş ama notu veritabanına YAZILAMAMIŞ bir dosyanın
/// kimliği.
///
/// NEDEN AYRI BİR KAYIT: Eskiden böyle bir dosya "aktif kayıt" diye yeniden
/// işaretleniyordu. Bu onu yetim temizliğinden koruyordu ama açılış onu
/// çökmüş bir kayıttan ayıramıyordu: not "uygulama kayıt sürerken kapandı"
/// gerekçesiyle, zorla cihaz içi mod ve hızlı not şablonuyla yazılıyordu.
/// Oysa kayıt kesilmemişti ve bulut modunda ses işlemeye çoktan gitmiş
/// olabilirdi; Zero-Cloud rozeti yalan olurdu. Bu kayıt modu ve şablonu
/// açılışa taşıyor.
///
/// App Group defaults'ta JSON olarak duruyor, kayıt dizininde yan dosya
/// olarak DEĞİL: yan dosya Recordings'te referanssız bir dosya olur ve yetim
/// temizliği onu da silerdi.
public struct UnsavedRecordingNote: Codable, Sendable, Equatable {
    /// `Documents/Recordings` altındaki dosya adı.
    public let fileName: String
    public let title: String
    public let createdAt: Date
    public let mode: ProcessingMode
    public let template: SummaryTemplate
    public let sourceTrigger: RecordingTriggerSource

    public init(
        fileName: String,
        title: String,
        createdAt: Date,
        mode: ProcessingMode,
        template: SummaryTemplate,
        sourceTrigger: RecordingTriggerSource
    ) {
        self.fileName = fileName
        self.title = title
        self.createdAt = createdAt
        self.mode = mode
        self.template = template
        self.sourceTrigger = sourceTrigger
    }

    /// Yazılamayan nottan kurar; sesi olmayan not için kayda gerek yok.
    public init?(note: NoteSummary) {
        guard let fileName = note.audioFileName, !fileName.isEmpty else { return nil }
        self.init(
            fileName: fileName,
            title: note.title,
            createdAt: note.createdAt,
            mode: note.mode,
            template: note.template,
            sourceTrigger: note.sourceTrigger
        )
    }
}

/// Bu süreçte ŞU AN yazılmakta olan dosyanın adı.
///
/// App Group'taki "aktif kayıt" işareti süreçler arası kalıcı ve bu yüzden
/// tek başına iki durumu ayıramıyor: "önceki oturum öldü" ile "bu oturum şu an
/// kaydediyor". Açılıştaki kurtarma arka planda koşuyor, widget/Siri yolunda
/// kayıt ise açılıştan birkaç yüz ms sonra başlayabiliyor; ayrım olmasaydı
/// kurtarma canlı kaydı "yarım kalmış" sayıp ona not yazardı.
final class LiveRecordingRegistry: @unchecked Sendable {

    private let lock = NSLock()
    private var fileName: String?

    func set(_ name: String?) {
        lock.lock()
        fileName = name
        lock.unlock()
    }

    var current: String? {
        lock.lock()
        defer { lock.unlock() }
        return fileName
    }
}

extension AudioRecorderService {

    /// Üzerine yazılmadan önce kenara alınan yarım kayıtların anahtarı.
    ///
    /// `SharedLaunchContract` içinde DEĞİL: uzantının bu listeyle işi yok,
    /// yalnızca uygulamanın kayıt ve depolama katmanları okuyor.
    nonisolated static let interruptedRecordingsKey = "aura.recording.interruptedFiles"

    /// Kenara alınan ad sayısının üst sınırı — liste hiç boşaltılmasa bile
    /// (depolama tarafı kurtarmayı çağırmıyorsa) sınırsız büyümesin.
    nonisolated static let interruptedRecordingsLimit = 16

    /// Bundan kısa kalıntılar nota çevrilmez; kayıt ekranı da 1 saniyeden
    /// kısa kaydı saklamıyor.
    public nonisolated static let minimumRecoverableSeconds: Double = 1.0

    /// Yeni kayıt "aktif" işaretinin üzerine yazmadan önce, önceki oturumdan
    /// kalan adı kenara alır.
    ///
    /// Açılıştaki kurtarma ile widget'tan başlatılan kayıt yarışabiliyor:
    /// kayıt önce başlarsa tek anahtarlı işaret yeni dosyayı gösterir, eski
    /// dosyanın adı kaybolur ve dosya bir sonraki temizlikte yetim diye
    /// silinirdi.
    nonisolated static func stashInterruptedRecording(
        replacingWith newFileName: String,
        defaults: UserDefaults = AuraSharedContract.sharedDefaults()
    ) {
        guard let previous = defaults.string(forKey: AuraSharedContract.activeRecordingKey),
              previous != newFileName
        else { return }

        var stashed = defaults.stringArray(forKey: interruptedRecordingsKey) ?? []
        guard !stashed.contains(previous) else { return }
        stashed.append(previous)
        if stashed.count > interruptedRecordingsLimit {
            stashed.removeFirst(stashed.count - interruptedRecordingsLimit)
        }
        defaults.set(stashed, forKey: interruptedRecordingsKey)
    }

    /// Yarım kalmış olarak işaretli dosya adları (dosyanın varlığına bakmaz).
    ///
    /// Bu süreçte şu an yazılan dosya listede YOK. Yetim temizliği bu adları
    /// da "referanslı" saymalı: notları henüz yazılmamış olabilir.
    public nonisolated static func interruptedRecordingFileNames(
        defaults: UserDefaults = AuraSharedContract.sharedDefaults()
    ) -> [String] {
        // OKUMA SIRASI BİLİNÇLİ: önce kalıcı işaretler, EN SON canlı kayıt.
        //
        // `startRecording` tersi sırayla yazıyor: önce canlı kaydı (`set`),
        // sonra kalıcı işareti (`markActive`). Okuyucu canlıyı ÖNCE okusaydı,
        // açılış kurtarması "canlı yok" görüp hemen ardından yeni kaydın aktif
        // işaretini okuyabilir ve henüz yazılmakta olan dosyayı "yarım kalmış"
        // sayardı — 1 saniyeden kısaysa SİLER, değilse aynı dosyaya ikinci bir
        // not yazardı. Canlıyı en son okumak, kalıcı işarette görülen her yeni
        // dosyanın canlı kayıtta da görülmesini garanti ediyor.
        var names = defaults.stringArray(forKey: interruptedRecordingsKey) ?? []
        if let active = defaults.string(forKey: AuraSharedContract.activeRecordingKey),
           !names.contains(active) {
            names.append(active)
        }
        // Notu yazılamamış kayıtlar da aynı listeye giriyor: yetim temizliği
        // (`protectedRecordingNames`) onları buradan korunan sayıyor ve açılış
        // kurtarması buradan buluyor. Ayrı bir hat açmak, iki tüketiciden
        // birinin onu unutması demekti.
        for unsaved in unsavedRecordingFileNames(defaults: defaults) where !names.contains(unsaved) {
            names.append(unsaved)
        }
        let live = liveRecording.current
        return names.filter { $0 != live }
    }

    /// Önceki oturumda yarım kalmış kayıtları bulur, WAV başlıklarını onarır
    /// ve nota çevrilmeye değer olanları döndürür.
    ///
    /// İşaretler burada KALDIRILMIYOR; not yazıldıktan sonra
    /// `forgetInterruptedRecording(named:)` çağrılmalı. İstisna: dosyası
    /// artık olmayan ya da 1 saniyeden kısa ses içeren kalıntılar — bunlar
    /// için yazılacak not yok, işaretleri (ve boş dosya) burada temizleniyor.
    ///
    /// Yinelenebilir: iki kez çağrılması aynı sonucu verir.
    public nonisolated static func recoverInterruptedRecordings(
        defaults: UserDefaults = AuraSharedContract.sharedDefaults(),
        directory: URL = AudioRecorderService.recordingsDirectoryURL
    ) -> [InterruptedRecording] {
        var recovered: [InterruptedRecording] = []

        for name in interruptedRecordingFileNames(defaults: defaults) {
            // Liste ile bu satır arasında yeni bir kayıt başlamış olabilir.
            // Dosyaya dokunan her adımdan (onarım, silme) hemen önce canlı
            // kayda bir kez daha bakılıyor: yazılmakta olan dosyanın başlığını
            // yeniden yazmak ya da onu silmek kaydı kaybettirirdi.
            guard liveRecording.current != name else { continue }

            let url = directory.appendingPathComponent(name)

            guard FileManager.default.fileExists(atPath: url.path) else {
                // İşaret bayat: kullanıcı kaydı iptal etmiş ya da dosya başka
                // yoldan silinmiş. Bırakılırsa her açılışta yeniden bakılırdı.
                forgetInterruptedRecording(named: name, defaults: defaults)
                continue
            }

            guard let seconds = WAVHeaderRepair.repair(fileAt: url) else {
                // Başlık okunamıyor ama dosya var. Silmiyoruz — örnekler
                // kullanıcının; kaba süreyi dosya boyutundan veriyoruz
                // (16 kHz · 16 bit · mono, 44 baytlık yalın başlık).
                let estimate = fallbackSeconds(forFileAt: url)
                if estimate >= minimumRecoverableSeconds {
                    recovered.append(InterruptedRecording(fileName: name, durationSeconds: estimate))
                }
                continue
            }

            guard seconds >= minimumRecoverableSeconds else {
                // Kayıt başlar başlamaz ölen oturum: içinde ses yok.
                try? FileManager.default.removeItem(at: url)
                forgetInterruptedRecording(named: name, defaults: defaults)
                continue
            }

            recovered.append(InterruptedRecording(fileName: name, durationSeconds: seconds))
        }
        return recovered
    }

    /// Bir dosyanın "yarım kaldı" işaretini kaldırır (dosyaya dokunmaz).
    public nonisolated static func forgetInterruptedRecording(
        named fileName: String,
        defaults: UserDefaults = AuraSharedContract.sharedDefaults()
    ) {
        // Canlı kaydın işaretine DOKUNMA: kurtarma ile yeni kayıt yarışırsa
        // aktif anahtar artık yeni dosyayı gösteriyor olabilir.
        if defaults.string(forKey: AuraSharedContract.activeRecordingKey) == fileName,
           liveRecording.current != fileName {
            defaults.removeObject(forKey: AuraSharedContract.activeRecordingKey)
        }

        // Not yazıldı (ya da yazılacak bir şey kalmadı): mod/şablon kaydının
        // da işi bitti. Kalsaydı dosya sonsuza kadar korunan sayılırdı.
        forgetUnsavedRecording(named: fileName, defaults: defaults)

        guard var stashed = defaults.stringArray(forKey: interruptedRecordingsKey) else { return }
        stashed.removeAll { $0 == fileName }
        if stashed.isEmpty {
            defaults.removeObject(forKey: interruptedRecordingsKey)
        } else {
            defaults.set(stashed, forKey: interruptedRecordingsKey)
        }
    }

    // MARK: Notu yazılamamış kayıt

    /// "Notu yazılamadı" kayıtlarının anahtarı: dosya adı → kaydın JSON'u.
    ///
    /// Tek bir JSON dizisi DEĞİL, ada göre sözlük: bir kayıt çözülemezse
    /// (örneğin gelecek bir sürümün yazdığı, bu sürümün tanımadığı bir mod)
    /// dizinin tamamı düşer ve İÇİNDEKİ BÜTÜN dosyalar korumasız kalırdı.
    /// Sözlükte adlar her zaman okunuyor; çözülemeyen yalnızca kendi
    /// mod/şablon bilgisini kaybediyor.
    nonisolated static let unsavedNotesKey = "aura.recording.unsavedNotes"

    /// Kaydı biten ama notu yazılamayan dosyayı, modu ve şablonuyla birlikte
    /// işaretler. Aynı dosya için önceki kayıt değiştirilir.
    ///
    /// Sınırlı: yazma hiç düzelmese bile liste büyümesin; en eskisi
    /// (çözülemeyenler önce) düşer.
    nonisolated static func markUnsavedRecording(
        _ info: UnsavedRecordingNote,
        defaults: UserDefaults = AuraSharedContract.sharedDefaults()
    ) {
        guard let data = try? JSONEncoder().encode(info) else { return }
        var stored = unsavedRecordingStore(defaults: defaults)
        stored[info.fileName] = data

        if stored.count > interruptedRecordingsLimit {
            let byAge = stored.keys.sorted { lhs, rhs in
                let left = stored[lhs].flatMap { Self.decodeUnsaved($0) }?.createdAt ?? .distantPast
                let right = stored[rhs].flatMap { Self.decodeUnsaved($0) }?.createdAt ?? .distantPast
                return left < right
            }
            for name in byAge.prefix(stored.count - interruptedRecordingsLimit) where name != info.fileName {
                stored[name] = nil
            }
        }
        defaults.set(stored, forKey: unsavedNotesKey)
    }

    /// Bu dosya için bırakılmış kayıt (yoksa `nil` — dosya ya çökmüş bir
    /// kayıttan kalmış ya da notu yazılmış).
    public nonisolated static func unsavedRecordingNote(
        named fileName: String,
        defaults: UserDefaults = AuraSharedContract.sharedDefaults()
    ) -> UnsavedRecordingNote? {
        unsavedRecordingStore(defaults: defaults)[fileName].flatMap { Self.decodeUnsaved($0) }
    }

    /// Notu yazılamamış dosyaların adları — kayıtları çözülemese bile.
    nonisolated static func unsavedRecordingFileNames(
        defaults: UserDefaults = AuraSharedContract.sharedDefaults()
    ) -> [String] {
        unsavedRecordingStore(defaults: defaults).keys.sorted()
    }

    /// Dosyanın "notu yazılamadı" kaydını kaldırır (dosyaya ve öteki
    /// işaretlere dokunmaz).
    public nonisolated static func forgetUnsavedRecording(
        named fileName: String,
        defaults: UserDefaults = AuraSharedContract.sharedDefaults()
    ) {
        var stored = unsavedRecordingStore(defaults: defaults)
        guard stored.removeValue(forKey: fileName) != nil else { return }
        if stored.isEmpty {
            defaults.removeObject(forKey: unsavedNotesKey)
        } else {
            defaults.set(stored, forKey: unsavedNotesKey)
        }
    }

    private nonisolated static func unsavedRecordingStore(defaults: UserDefaults) -> [String: Data] {
        (defaults.dictionary(forKey: unsavedNotesKey) as? [String: Data]) ?? [:]
    }

    private nonisolated static func decodeUnsaved(_ data: Data) -> UnsavedRecordingNote? {
        try? JSONDecoder().decode(UnsavedRecordingNote.self, from: data)
    }

    private nonisolated static func fallbackSeconds(forFileAt url: URL) -> Double {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sizeValue = attributes[.size] as? NSNumber
        else { return 0 }
        let audioBytes = max(0, sizeValue.int64Value - 44)
        // 16 000 örnek/sn × 2 bayt.
        return Double(audioBytes) / (targetSampleRate * 2)
    }
}
