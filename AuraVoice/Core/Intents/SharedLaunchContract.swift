//
//  SharedLaunchContract.swift
//  AuraVoice · AuraVoiceWidget
//
//  Ana uygulama ile widget uzantısının ORTAK kullandığı tek dosya.
//
//  NEDEN AYRI DOSYA: Uzantı ayrı bir süreçte çalışıyor, kendi UserDefaults
//  alanı var. Widget'tan gelen "kaydı başlat" isteğinin uygulamaya ulaşması
//  için ikisinin aynı App Group konteynerini ve aynı veri şeklini kullanması
//  gerekiyor.
//
//  NEDEN UYGULAMA TİPLERİ DEĞİL: `ProcessingMode`, `SummaryTemplate` ve
//  `RecordingTriggerSource` uygulamanın içinde EventKit, UserNotifications ve
//  ses yığınına bağlı dosyalarda tanımlı. Onları uzantıya sokmak, 40 satırlık
//  bir widget için tüm uygulamayı uzantıya taşımak demekti. Bunun yerine
//  sınırda düz String'ler taşınıyor; eşleme uygulama tarafında yapılıyor.
//
//  Bu dosya yalnızca SİSTEM çatılarına (Foundation, AppIntents) bağlı
//  olmalı; uygulamanın hiçbir tipine dokunmamalı — uzantıya giren tek şey bu.
//
//  NEDEN WIDGET / KONTROL NİYETLERİ DE BURADA: Uygulamayı açan
//  (`openAppWhenRun`) bir niyetin hem uygulama hem uzantı hedefinde
//  bulunması gerekiyor (Apple'ın Kontrol Merkezi belgesi böyle istiyor).
//  Yalnızca uzantıda duran niyet uygulamayı öne getirmeyebiliyor; o zaman
//  düğme isteği kutuya yazıp hiçbir şey olmamış gibi kalıyor. Bu dosya iki
//  hedefte de derlenen TEK dosya olduğu için (project.yml) niyetler hedef
//  üyeliği değiştirmeden buraya taşındı. Cihazda doğrulanmadı.
//

import Foundation
import AppIntents

public enum AuraSharedContract {

    /// Xcode'da her iki hedefte de "App Groups" yetkisi bu kimlikle açılmalı.
    /// Yetki verilmemişse `sharedDefaults()` sessizce standart alana düşer:
    /// uygulama çalışmaya devam eder, yalnızca widget köprüsü kurulmaz.
    public static let appGroupIdentifier = "group.com.auravoice.shared"

    public static let launchRequestKey = "aura.recording.launchRequest"
    public static let quotaSnapshotKey = "aura.quota.snapshot"
    /// O anda yazılmakta olan kayıt dosyasının adı. Yetim temizliği bu dosyaya
    /// dokunmuyor: dosya kayıt başlar başlamaz oluşuyor, notu ise ancak kayıt
    /// bitince yazılıyor — aradaki pencerede temizlik onu silebilirdi.
    public static let activeRecordingKey = "aura.recording.activeFile"

    public static func sharedDefaults() -> UserDefaults {
        UserDefaults(suiteName: appGroupIdentifier) ?? .standard
    }

    /// Uzantının kullandığı ham değerler.
    ///
    /// Uzantı uygulamanın enum'larını göremediği için bu String'leri elle
    /// yazmak zorunda. Tek nüsha burada duruyor ve uygulama tarafındaki
    /// `SharedContractValueTests` bunların enum'larla aynı kaldığını
    /// doğruluyor — sessiz kayma böyle yakalanıyor.
    public enum Values {
        public static let widgetSource = "widget"
        public static let meetingTemplate = "Toplantı Özeti & Aksiyonlar"
        public static let offlineMode = "OFFLINE_ZERO_CLOUD"
    }
}

// MARK: - Kayıt isteği

/// Sınırdan geçen ham biçim. Alanlar String çünkü uzantı uygulamanın
/// enum'larını görmüyor.
public struct SharedLaunchRequest: Codable, Sendable, Equatable {

    public let source: String
    public let template: String
    public let mode: String?
    public let contextTitle: String?
    public let createdAt: Date

    public init(
        source: String,
        template: String,
        mode: String? = nil,
        contextTitle: String? = nil,
        createdAt: Date = Date()
    ) {
        self.source = source
        self.template = template
        self.mode = mode
        self.contextTitle = contextTitle
        self.createdAt = createdAt
    }

    /// Uzantı tarafından da çağrılabilecek en yalın yazma yolu.
    public func write(to defaults: UserDefaults = AuraSharedContract.sharedDefaults()) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: AuraSharedContract.launchRequestKey)
    }
}

// MARK: - Kota havuzu

/// Dakikanın hangi işleme türünden düştüğü.
///
/// Bu dosyada duruyor çünkü widget de havuz biliyor: anlık görüntüdeki sayı
/// hangi havuza aitse uzantı onu yazmak zorunda. Uygulama tarafındaki
/// `ProcessingMode` köprüsü `QuotaManager.swift` içinde bir uzantıda — o tip
/// uzantı hedefine girmiyor ve buraya konsaydı widget derlenmezdi.
public enum QuotaLane: String, Sendable, Codable, CaseIterable, Identifiable {

    case offline
    case online

    public var id: String { rawValue }

    /// Arayüzde havuzu adlandıran kısa etiket.
    ///
    /// `String(localized:)` çağıranın paketine bakıyor: aynı satır uygulamada
    /// uygulamanın kataloğundan, widget'ta widget'ın kataloğundan çözülüyor.
    /// Anahtarın İKİ katalogda da bulunması bu yüzden şart.
    public var title: String {
        switch self {
        case .offline: return String(localized: "Cihaz içi")
        case .online:  return String(localized: "Bulut")
        }
    }
}

// MARK: - Kota anlık görüntüsü

/// Widget'ın gösterdiği veri. Uygulama her tazelemede yazıyor; uzantı
/// yalnızca okuyor — kota mantığı tek yerde kalsın diye.
public struct SharedQuotaSnapshot: Codable, Sendable, Equatable {

    /// Etkin havuzun bakiyesi — halkanın ve büyük sayının gösterdiği değer.
    public let remainingMinutes: Double
    public let planMinutes: Double
    /// `remainingMinutes` hangi havuza ait. Uzantı bunu yazmadan gösterdiği
    /// sayı, mod değiştikçe açıklamasız biçimde zıplayan bir rakam olurdu.
    public let lane: QuotaLane
    /// İki havuzun tamamı. Uzantı bugün yalnızca etkin olanı çiziyor; alanlar
    /// burada çünkü anlık görüntü tek yazma noktası ve sonradan eklenen bir
    /// alan, güncellenmemiş widget'larda eksik veri demek olurdu.
    public let offlineRemainingMinutes: Double
    public let offlinePlanMinutes: Double
    public let onlineRemainingMinutes: Double
    public let onlinePlanMinutes: Double
    public let updatedAt: Date
    /// Cihaz içi kayıt şu an mümkün mü (model kurulu ve kota var).
    ///
    /// BUGÜN UZANTIDA OKUNMUYOR. Widget düğmesi mod belirtmeyen bir istek
    /// gönderiyor ve model yalnızca Zero-Cloud için şart; Kontrol Merkezi
    /// düğmesi de koşulsuz. Model eksikse uyarıyı uygulama kendi kapısında
    /// (`canStartRecording`) veriyor. Alan kaldırılmıyor çünkü eski anlık
    /// görüntülerle Codable uyumu ve ileride düğmeyi modele göre çizme
    /// ihtimali için yer tutuyor; yalnızca bu alan değiştiğinde yayıncı
    /// widget'ları YENİLEMİYOR (bkz. `QuotaSnapshotPublisher`).
    public let offlineAvailable: Bool
    /// Plan kovasının bir sonraki yenileneceği an (uygulamanın hesabı).
    ///
    /// Anlık görüntü yalnızca uygulama çalışırken yazılıyor. Bu alan yokken
    /// kotasını bitiren kullanıcının widget'ı, dönem sınırı geçse bile
    /// uygulama açılana kadar "Kota bitti" deyip düğmeyi kapalı tutuyordu.
    /// Uzantı kota kuralını kopyalamıyor; yalnızca bu tarihle `isRenewalDue`
    /// karşılaştırmasını yapıyor. `nil` → bilinmiyor (eski anlık görüntü).
    public let nextRenewalAt: Date?
    /// Uygulamanın bu değerleri en son DOĞRULADIĞI an (bayatlık bunun üstüne
    /// kurulu).
    ///
    /// `updatedAt` bayatlık için KULLANILAMIYOR: `QuotaSnapshotPublisher`
    /// değer değişmediğinde anlık görüntüyü yeniden yazmıyor, yani `updatedAt`
    /// "son DEĞİŞİKLİK" anı. Uygulamayı her gün açan ama kayıt almayan
    /// kullanıcının sayısı doğru olduğu hâlde ona göre bir gün sonra "güncel
    /// değil" yazılırdı — düzeltmeye çalıştığımız yanlış sözün tersi.
    ///
    /// `nil` → bilinmiyor; widget bayatlık iddiasında BULUNMUYOR. Yayıncı bu
    /// alanı doldurana kadar bayatlık göstergesi bilerek uykuda.
    public let confirmedAt: Date?

    /// Son doğrulamadan bu yana geçen ve anlık görüntünün "güncel değil"
    /// sayılmaya başladığı süre.
    ///
    /// Bakiyeyi değiştiren her şey (kayıt işleme, bilet, senkron, plan)
    /// uygulamada oluyor ve dönem yenilemesini `nextRenewalAt` zaten
    /// karşılıyor. Geriye kalan, uygulamanın uzun süre hiç çalışmadığı ya da
    /// App Group köprüsünün koptuğu durum; bir gün, kullanıcının "dün
    /// gördüğüm sayı" ile "şimdiki sayı"yı ayırt ettiği doğal sınır.
    public static let staleAfter: TimeInterval = 24 * 60 * 60

    public init(
        lane: QuotaLane,
        offlineRemainingMinutes: Double,
        offlinePlanMinutes: Double,
        onlineRemainingMinutes: Double,
        onlinePlanMinutes: Double,
        updatedAt: Date = Date(),
        offlineAvailable: Bool = false,
        nextRenewalAt: Date? = nil,
        confirmedAt: Date? = nil
    ) {
        self.lane = lane
        self.offlineRemainingMinutes = offlineRemainingMinutes
        self.offlinePlanMinutes = offlinePlanMinutes
        self.onlineRemainingMinutes = onlineRemainingMinutes
        self.onlinePlanMinutes = onlinePlanMinutes
        self.remainingMinutes = lane == .online ? onlineRemainingMinutes : offlineRemainingMinutes
        self.planMinutes = lane == .online ? onlinePlanMinutes : offlinePlanMinutes
        self.updatedAt = updatedAt
        self.offlineAvailable = offlineAvailable
        self.nextRenewalAt = nextRenewalAt
        self.confirmedAt = confirmedAt
    }

    private enum CodingKeys: String, CodingKey {
        case remainingMinutes, planMinutes, updatedAt, offlineAvailable
        case lane, offlineRemainingMinutes, offlinePlanMinutes
        case onlineRemainingMinutes, onlinePlanMinutes
        case nextRenewalAt
        case confirmedAt
    }

    /// Eski anlık görüntülerde alan yok; varsayılanla açılıyor ki uygulama
    /// güncellendiğinde widget çözümleme hatası vermesin.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        remainingMinutes = try container.decode(Double.self, forKey: .remainingMinutes)
        planMinutes = try container.decode(Double.self, forKey: .planMinutes)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        offlineAvailable = try container.decodeIfPresent(Bool.self, forKey: .offlineAvailable) ?? false
        // Tek havuzlu sürümün yazdığı anlık görüntüde havuz alanları yok.
        // Varsayılan `.offline`: uygulamanın açılış modu o ve kullanıcıya
        // "bulut" diye yanlış etiket göstermektense doğru olanı seçiyoruz.
        // Değerler etkin havuzdan kopyalanıyor — uygulama bir kez tazeleyene
        // kadar geçerli olan tek gerçek o.
        lane = try container.decodeIfPresent(QuotaLane.self, forKey: .lane) ?? .offline
        offlineRemainingMinutes = try container.decodeIfPresent(Double.self, forKey: .offlineRemainingMinutes) ?? remainingMinutes
        offlinePlanMinutes = try container.decodeIfPresent(Double.self, forKey: .offlinePlanMinutes) ?? planMinutes
        onlineRemainingMinutes = try container.decodeIfPresent(Double.self, forKey: .onlineRemainingMinutes) ?? remainingMinutes
        onlinePlanMinutes = try container.decodeIfPresent(Double.self, forKey: .onlinePlanMinutes) ?? planMinutes
        // Yenileme tarihi sonradan eklendi; eski anlık görüntüde yok → bilinmiyor.
        nextRenewalAt = try container.decodeIfPresent(Date.self, forKey: .nextRenewalAt)
        // Doğrulama anı sonradan eklendi; yokken bayatlık bilinmiyor sayılıyor.
        confirmedAt = try container.decodeIfPresent(Date.self, forKey: .confirmedAt)
    }

    /// Anlık görüntü yazıldıktan sonra dönem sınırı geçti mi.
    ///
    /// Geçtiyse gösterilen bakiye BAYAT: uygulama bir sonraki açılışta plan
    /// kovasını yeniliyor. Widget bu durumda eski sıfırı "kota bitti" diye
    /// göstermemeli ve kayıt düğmesini kapatmamalı.
    public func isRenewalDue(at date: Date) -> Bool {
        guard let nextRenewalAt else { return false }
        return nextRenewalAt <= date
    }

    /// Anlık görüntünün "güncel değil" sayılmaya başladığı an; doğrulama anı
    /// bilinmiyorsa nil.
    public var staleAt: Date? {
        confirmedAt?.addingTimeInterval(Self.staleAfter)
    }

    /// Uygulama değerleri `staleAfter`dan uzun süredir doğrulamadı mı.
    ///
    /// Saat geri alınmışsa (doğrulama anı gelecekte kalmışsa) bayat sayılmıyor:
    /// elimizdeki tek kanıt "az önce doğrulandı" diyor.
    public func isStale(at date: Date) -> Bool {
        guard let staleAt else { return false }
        return staleAt <= date
    }

    /// Widget zaman çizelgesine eklenmesi gereken GELECEKTEKİ sınırlar:
    /// dönem yenilemesi ve bayatlık. Sıralı, tekrarsız.
    ///
    /// Anlık görüntü yalnızca uygulama çalışırken yazılıyor; bu anları kimse
    /// widget'a bildirmiyor. Girişi önceden koymazsak görünüm iOS'un bir
    /// sonraki (bütçe yüzünden gecikebilen) tazelemesine kadar eski hâlde kalır.
    public func displayBoundaries(after now: Date) -> [Date] {
        let future = [nextRenewalAt, staleAt].compactMap { $0 }.filter { $0 > now }
        return Array(Set(future)).sorted()
    }

    /// 0...1 — plan tanımsızsa dolu göstermek yerine boş gösteriyoruz ki
    /// widget yanlış bir güven vermesin.
    public var fraction: Double {
        guard planMinutes > 0 else { return 0 }
        return min(1, max(0, remainingMinutes / planMinutes))
    }

    public var isEmpty: Bool { remainingMinutes < 0.5 }

    public static func read(from defaults: UserDefaults = AuraSharedContract.sharedDefaults()) -> SharedQuotaSnapshot? {
        guard let data = defaults.data(forKey: AuraSharedContract.quotaSnapshotKey) else { return nil }
        return try? JSONDecoder().decode(SharedQuotaSnapshot.self, from: data)
    }

    public func write(to defaults: UserDefaults = AuraSharedContract.sharedDefaults()) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: AuraSharedContract.quotaSnapshotKey)
    }
}

// MARK: - Widget'ın neyi bildiği

/// Kota widget'ının gösterim kararı.
///
/// Uzantıdaki görünümden buraya çıkarıldı çünkü uzantı hedefinin testi yok;
/// bu dosya uygulamada da derlendiği için karar birim testinde sınanabiliyor.
/// Görünüm (metin, renk, yerleşim) uzantıda kalıyor.
public enum QuotaWidgetState: Equatable, Sendable {

    /// Anlık görüntü yok: sayı bilinmiyor. Uygulama Dashboard'u hiç
    /// tazelemedi ya da App Group yetkisi iki hedefte eşleşmiyor.
    case unknown
    /// Anlık görüntü yazıldıktan sonra dönem sınırı geçti: sayı eski dönemin.
    case renewed
    /// Sayı biliniyor; `isStale` ise uygulama onu uzun süredir doğrulamadı.
    case known(SharedQuotaSnapshot, isStale: Bool)

    public init(snapshot: SharedQuotaSnapshot?, at date: Date) {
        guard let snapshot else {
            self = .unknown
            return
        }
        // Yenileme bayatlıktan önce geliyor: dönem döndüyse elimizdeki sayı
        // yalnızca eski değil, kesin olarak YANLIŞ.
        if snapshot.isRenewalDue(at: date) {
            self = .renewed
            return
        }
        self = .known(snapshot, isStale: snapshot.isStale(at: date))
    }

    /// Gösterilecek bakiye; bilinmeyen ve yenilenmiş hâlde yok.
    public var snapshot: SharedQuotaSnapshot? {
        guard case let .known(snapshot, _) = self else { return nil }
        return snapshot
    }

    public var isStale: Bool {
        guard case let .known(_, stale) = self else { return false }
        return stale
    }

    /// Bakiye boş VE bu bilgi güncel.
    ///
    /// Yalnızca bu hâl "kota bitti" diye kırmızı çiziliyor ve düğmeyi
    /// kilitliyor. Veri yoksa, dönem döndüyse ya da sayı bayatsa widget'ın
    /// elinde kilitleyecek kadar sağlam bir bilgi yok; uygulama kaydı zaten
    /// kendi kota kapısından geçiriyor.
    public var isConfirmedEmpty: Bool {
        guard case let .known(snapshot, stale) = self else { return false }
        return !stale && snapshot.isEmpty
    }

    public var canRecord: Bool { !isConfirmedEmpty }
}

// MARK: - Widget ve Kontrol Merkezi niyetleri

// Ana uygulamadaki Siri niyetlerinin (`AuraAppIntents.swift`) kopyası DEĞİL:
// uzantı uygulamanın tiplerini görmüyor, bu yüzden istek kutuya düz
// String'lerle (`SharedLaunchRequest`) yazılıyor. Kayıt niyetin içinde
// başlamıyor; uzantının mikrofon erişimi ve ses oturumu yok, kaydı Dashboard
// başlatıyor.
//
// `isDiscoverable = false`: Bu dosya artık uygulamada da derleniyor ve
// uygulamanın kendi "Kaydı Başlat" Siri niyeti zaten Kısayollar'da. Gizlenmezse
// Kısayollar'da aynı adlı iki eylem görünürdü; bunlar yalnızca düğme içindir.

struct StartRecordingFromWidgetIntent: AppIntent {

    static var title: LocalizedStringResource { "Kaydı Başlat" }

    static var description: IntentDescription {
        IntentDescription("AuraVoice'u açar ve kayıt ekranını hazırlar.")
    }

    static var openAppWhenRun: Bool { true }

    static var isDiscoverable: Bool { false }

    init() {}

    /// Düğmenin bıraktığı istek. Mod yok: panelde seçili mod geçerli.
    static func launchRequest(createdAt: Date = Date()) -> SharedLaunchRequest {
        SharedLaunchRequest(
            source: AuraSharedContract.Values.widgetSource,
            template: AuraSharedContract.Values.meetingTemplate,
            createdAt: createdAt
        )
    }

    func perform() async throws -> some IntentResult {
        Self.launchRequest().write()
        return .result()
    }
}

struct StartOfflineRecordingFromControlIntent: AppIntent {

    static var title: LocalizedStringResource { "Zero-Cloud Kaydı Başlat" }

    static var description: IntentDescription {
        IntentDescription("Kaydı tamamen cihaz içinde işlenecek şekilde başlatır.")
    }

    static var openAppWhenRun: Bool { true }

    static var isDiscoverable: Bool { false }

    init() {}

    /// Kontrol Merkezi düğmesinin bıraktığı istek: mod Zero-Cloud'a sabit.
    static func launchRequest(createdAt: Date = Date()) -> SharedLaunchRequest {
        SharedLaunchRequest(
            source: AuraSharedContract.Values.widgetSource,
            template: AuraSharedContract.Values.meetingTemplate,
            mode: AuraSharedContract.Values.offlineMode,
            createdAt: createdAt
        )
    }

    func perform() async throws -> some IntentResult {
        Self.launchRequest().write()
        return .result()
    }
}
