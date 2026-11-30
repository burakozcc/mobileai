//
//  DashboardViewModel.swift
//  AuraVoice
//
//  Dashboard'un tek doğruluk kaynağı. Kota, mod seçimi, takvim tetikleyicileri,
//  görüşme algılama ve bildirim eylemlerini tek @MainActor durumunda toplar.
//

import Foundation
import Observation
import EventKit
import UserNotifications

// MARK: - Kayıt Niyeti

/// Kayıt ekranını hangi bağlamda açtığımızı taşır (manuel, takvim, arama…).
public struct RecordingIntent: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let mode: ProcessingMode
    public let template: SummaryTemplate
    public let source: RecordingTriggerSource
    public let contextTitle: String?

    public init(
        mode: ProcessingMode,
        template: SummaryTemplate = .meetingNotes,
        source: RecordingTriggerSource = .manual,
        contextTitle: String? = nil
    ) {
        self.mode = mode
        self.template = template
        self.source = source
        self.contextTitle = contextTitle
    }
}

// MARK: - Mod hazırlığı

/// Mod kartındaki çipin söylediği şey.
///
/// Görünümde iki ayrı `Bool`dan türetiliyordu ve bulut tarafı yalnız ağa
/// bakıyordu: kimlik bilgisi olmayan bir kurulumda kart "Hazır" diyordu.
/// Tek tip, çipin metnini, rengini ve VoiceOver değerini aynı kaynaktan
/// besliyor — üçü birbirinden ayrışamıyor.
public enum ModeReadiness: Sendable, Equatable {
    /// Cihaz içi model kurulu.
    case installed
    case modelMissing
    /// Bulut erişimi kurulu ve ağ var (ya da henüz bilinmiyor).
    case ready
    case noConnection
    /// Bu kurulumda bulut işleme yapılamıyor: ne proxy oturumu ne anahtar var.
    case cloudUnavailable

    public var isReady: Bool { self == .installed || self == .ready }

    public var label: String {
        switch self {
        case .installed:        return String(localized: "Kurulu")
        case .modelMissing:     return String(localized: "Model gerekli")
        case .ready:            return String(localized: "Hazır")
        case .noConnection:     return String(localized: "Bağlantı yok")
        case .cloudUnavailable: return String(localized: "Bu sürümde yok")
        }
    }
}

// MARK: - Toplantı bölümü

/// "Yaklaşan Toplantılar" bölümünün göstereceği şey.
///
/// Eskiden görünüm tek koşula bakıyordu: takvim YA DA bildirim izni eksikse
/// yalnız izin kartı. Takvim izni olan ama bildirimi reddetmiş kullanıcının
/// toplantıları yükleniyor ama hiç çizilmiyordu; karttaki düğme de reddedilmiş
/// izni yeniden isteyemediği için kullanıcıyı aynı uyarıya geri getiriyordu.
/// İki izin burada AYRI ele alınıyor.
public enum MeetingSectionState: Sendable, Equatable {

    /// Bildirim izni toplantı listesini engellemiyor; yalnız hatırlatmayı.
    public enum Reminders: Sendable, Equatable {
        /// Bildirim izni var, hatırlatmalar planlanıyor.
        case scheduled
        /// İzin henüz sorulmadı; uygulama içinden istenebilir.
        case canAsk
        /// Reddedilmiş. iOS reddedilen izni uygulama içinden tekrar
        /// sordurtmuyor; tek yol sistem Ayarları.
        case viaSystemSettings
    }

    /// Takvim okunamıyor. `viaSystemSettings` doğruysa izin reddedilmiş ya da
    /// kısıtlanmış; düğme sistem Ayarları'nı açmalı.
    case calendarAccessNeeded(viaSystemSettings: Bool)
    case meetings(reminders: Reminders)

    public static func resolve(
        calendar: EKAuthorizationStatus,
        notifications: UNAuthorizationStatus
    ) -> MeetingSectionState {
        // `switch` yerine karşılaştırma: `EKAuthorizationStatus` SDK'dan SDK'ya
        // yeni durum kazanıyor (iOS 17'de `writeOnly`) ve tanımadığımız her
        // durumda güvenli taraf "Ayarlar'a gönder".
        guard calendar == .fullAccess else {
            return .calendarAccessNeeded(viaSystemSettings: calendar != .notDetermined)
        }
        if notifications == .authorized {
            return .meetings(reminders: .scheduled)
        }
        if notifications == .denied {
            return .meetings(reminders: .viaSystemSettings)
        }
        return .meetings(reminders: .canAsk)
    }
}

/// "Yaklaşan Toplantılar" başlığının yanındaki hatırlatma sayacı.
///
/// Sayaç bekleyen TÜM toplantı hatırlatmalarını sayıyor; bunlar
/// `NotificationManager.reminderHorizonHours` (72 saat) ileriye planlanıyor.
/// Altındaki liste ise yalnız yakın pencereyi (12 saat) gösteriyor. Eskiden
/// metin yalnız "2 hatırlatma" diyordu: başlık iki hatırlatma derken hemen
/// altında "Önümüzdeki 12 saatte toplantı görünmüyor" yazabiliyordu ve ikisi
/// birbirini yalanlıyor gibi okunuyordu. Sayacı 12 saate daraltmak bekleyen
/// isteklerin tetik tarihlerini ayrıştırmayı gerektirirdi; sayacın kendi
/// penceresini SÖYLEMESİ hem daha küçük hem de doğru: kullanıcı üç gün
/// içinde gerçekten o kadar bildirim alacak.
enum MeetingReminderCounter: Equatable {
    /// Ufuk tam gün olarak ifade edilebiliyor ("3 gün içinde 2 hatırlatma").
    case days(Int, count: Int)
    /// Ufuk tam güne bölünmüyor ya da iki günden kısa; saat olarak söyleniyor.
    case hours(Int, count: Int)

    /// Sayaç metninin yapısı; hiç hatırlatma yoksa `nil` (başlık sağı boş).
    ///
    /// Ufuk varsayılan olarak planlayıcının KENDİ sabitinden okunuyor: metne
    /// "3 gün" gömülseydi ufuk değiştiğinde sayaç yine yanlış pencereyi
    /// söylerdi — düzeltilen hatanın aynısı.
    static func make(
        count: Int,
        horizonHours: Int = NotificationManager.reminderHorizonHours
    ) -> MeetingReminderCounter? {
        guard count > 0, horizonHours > 0 else { return nil }
        // Tek gün için "1 gün" yerine "24 saat": birçok dilde sayı-uyumsuz
        // "1 days" biçimi çıkmasın diye gün yalnız iki ve üstünde kullanılıyor.
        if horizonHours >= 48, horizonHours % 24 == 0 {
            return .days(horizonHours / 24, count: count)
        }
        return .hours(horizonHours, count: count)
    }

    /// Ekranda görünen metin. Pencere ÖNCE, sayı SONRA: çevirilerde de aynı
    /// sırada; sayıdan bağımsız kalıp ("Reminders, next 3 days: 1") tekil /
    /// çoğul ayrımına muhtaç değil.
    var text: String {
        switch self {
        case let .days(days, count):
            return String(localized: "\(days) gün içinde \(count) hatırlatma")
        case let .hours(hours, count):
            return String(localized: "\(hours) saat içinde \(count) hatırlatma")
        }
    }
}

// MARK: - ViewModel

@MainActor
@Observable
public final class DashboardViewModel {

    // MARK: Yayınlanan durum

    /// Bakiye havuz başına tutuluyor; ekranda gösterilen ETKİN havuz `mode`
    /// ile belirleniyor. Tek bir `remainingSeconds` alanı, mod değiştiğinde
    /// bayat kalırdı — kullanıcı Zero-Cloud'a geçtiğinde hâlâ bulut
    /// bakiyesini görürdü.
    public private(set) var offlineRemainingSeconds: Double = 0
    public private(set) var onlineRemainingSeconds: Double = 0
    public private(set) var offlinePlanMinutes: Double = QuotaManager.freeOfflineMinutes
    public private(set) var onlinePlanMinutes: Double = QuotaManager.freeOnlineMinutes
    public private(set) var minutesUsedThisMonth: Double = 0

    public private(set) var notes: [NoteSummary] = []
    public private(set) var upcomingMeetings: [MeetingCandidate] = []

    public private(set) var calendarStatus: EKAuthorizationStatus = .notDetermined
    public private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    public private(set) var scheduledReminderCount: Int = 0

    public private(set) var isCallActive = false
    /// Ağ durumu. `NWPathMonitor` yolun varlığını söylüyor, karşı tarafın
    /// cevap verdiğini değil — bu yüzden bir garanti değil ipucu.
    public private(set) var networkReachability: NetworkReachability = .unknown
    public private(set) var isSyncing = false

    /// Bulut işleme bu kurulumda yapılabiliyor mu (proxy oturumu ya da iki
    /// sağlayıcı anahtarı). Mod kartı, kayıt düğmesi ve kayıt kapısı aynı
    /// değere bakıyor.
    public private(set) var isCloudConfigured = false

    /// Kayıt ekranını sunmak için `sheet(item:)` ile bağlanır.
    public var recordingIntent: RecordingIntent?
    public var isPaywallPresented = false
    /// Paywall'ı açtıran havuz. Ekran hangi dakikanın bittiğini bilmeden
    /// doğru cümleyi kuramıyor.
    ///
    /// `presentPaywall(for:)` DIŞINDA yazılmıyor: `isPaywallPresented`ı
    /// doğrudan `true` yapan bir çağrı, bir önceki açılıştan kalan havuzu
    /// gösterirdi — cihaz içi modda çalışan kullanıcıya "bulut dakikan bitti"
    /// demek gibi.
    ///
    /// Varsayılan `.offline`, `mode`un varsayılanıyla (`.offlineZeroCloud`)
    /// aynı: ekran bir şekilde `presentPaywall` çağrılmadan açılsa bile
    /// anlattığı havuz seçili modla tutarlı kalıyor.
    public private(set) var paywallLane: QuotaLane = .offline

    /// Offline mod seçili ama model yokken kayıt denendiğinde açılır.
    public var isModelDownloadPresented = false
    /// Uyarıya "Modeli indir" düğmesi eklenmeli mi.
    public var offersModelDownload = false
    public var errorMessage: String?

    public var mode: ProcessingMode = .offlineZeroCloud {
        didSet {
            guard oldValue != mode else { return }
            defaults.set(mode.rawValue, forKey: Keys.mode)
            // Widget etkin havuzun bakiyesini gösteriyor; mod değişince
            // yayınlamazsak bir sonraki tazelemeye kadar öteki havuzun
            // sayısında kalırdı.
            publishSnapshot()
        }
    }

    // MARK: Türetilmiş

    /// Seçili modun havuzu. Halka, rozet ve kayıt kapısı bunu kullanıyor.
    public var activeLane: QuotaLane { QuotaLane(mode: mode) }

    public func remaining(_ lane: QuotaLane) -> Double {
        lane == .online ? onlineRemainingSeconds : offlineRemainingSeconds
    }

    public func planMinutes(_ lane: QuotaLane) -> Double {
        lane == .online ? onlinePlanMinutes : offlinePlanMinutes
    }

    public var remainingSeconds: Double { remaining(activeLane) }
    public var planMonthlyMinutes: Double { planMinutes(activeLane) }
    public var remainingMinutes: Double { remainingSeconds / 60.0 }

    public var offlineRemainingMinutes: Double { offlineRemainingSeconds / 60.0 }
    public var onlineRemainingMinutes: Double { onlineRemainingSeconds / 60.0 }

    /// Kota halkasının VoiceOver değeri.
    ///
    /// Düz `String` — dizge sabiti olarak yazılsaydı SwiftUI onu
    /// `LocalizedStringKey` sayar ve çevrilecek hiçbir sözcük içermeyen
    /// ("%@: %lld / %lld") bir anahtar sekiz dile dağıtılırdı. Havuz adı
    /// zaten kendi içinde çevrili geliyor.
    public var quotaAccessibilityValue: String {
        "\(activeLane.title): \(Int(remainingMinutes.rounded())) / \(Int(planMonthlyMinutes))"
    }

    /// Halkanın altındaki iki havuzu birden gösteren satır.
    ///
    /// Halka yalnızca etkin havuzu gösteriyor; bu satır olmadan kullanıcı
    /// öteki havuzda dakikası olduğunu ancak modu değiştirerek anlardı.
    public var laneSummary: String {
        String(localized: "Cihaz içi \(Int(offlineRemainingMinutes.rounded())) dk · Bulut \(Int(onlineRemainingMinutes.rounded())) dk")
    }

    /// Kota halkası için 0...1 doluluk.
    public var quotaFraction: Double {
        guard planMonthlyMinutes > 0 else { return 0 }
        return min(1, max(0, remainingMinutes / planMonthlyMinutes))
    }

    /// Uyarı eşiği: 5 dakika ya da planın beşte biri — hangisi küçükse.
    ///
    /// Sabit 5 dakika, havuzlar ayrılıp plan rakamları küçüldüğünde anlamını
    /// yitiriyordu: 10 dakikalık ücretsiz bulut havuzunda kullanıcı planının
    /// YARISINI harcadığı anda amber uyarıyı görüyordu. Sürekli yanan bir uyarı
    /// hiç yanmayanla aynı işe yarar. 200 dakikalık Pro havuzunda ise 5 dakika
    /// hâlâ doğru an, o yüzden tavan orada duruyor.
    public var isQuotaCritical: Bool {
        remainingMinutes < min(5, planMonthlyMinutes * 0.2)
    }
    public var isQuotaEmpty: Bool { remainingSeconds < 30 }

    public var accentColorMode: ProcessingMode { mode }

    /// Offline mod için cihaz içi ASR modeli indirilmiş mi?
    public private(set) var isOfflineModelReady: Bool = OfflineModelManager.isOfflineReady()

    public var nextMeeting: MeetingCandidate? { upcomingMeetings.first }

    /// Mod kartındaki çipin durumu.
    public func readiness(for mode: ProcessingMode) -> ModeReadiness {
        switch mode {
        case .offlineZeroCloud:
            return isOfflineModelReady ? .installed : .modelMissing
        case .onlineCloudFast:
            // Kimlik bilgisi ağdan ÖNCE: erişim hiç yokken "Bağlantı yok"
            // demek, bağlantı gelince çalışacağı izlenimini verirdi.
            guard isCloudConfigured else { return .cloudUnavailable }
            return networkReachability.isDefinitelyOffline ? .noConnection : .ready
        }
    }

    public var meetingSectionState: MeetingSectionState {
        .resolve(calendar: calendarStatus, notifications: notificationStatus)
    }

    // MARK: Bağımlılıklar

    @ObservationIgnored private let quotaManager: QuotaManager
    /// Çevrimdışı harcanan dakikaları sunucuyla uzlaştıran servis.
    ///
    /// `nil` olabilir ve bugün öyle: proxy adresi tanımlı olmadığı için
    /// `makeDefault` nil dönüyor. O durumda tüketim sayacı birikmeye devam
    /// ediyor, sunucu geldiğinde tek senkronla geçmiş de bildiriliyor.
    @ObservationIgnored private var syncService: QuotaSyncService?
    @ObservationIgnored private let calendarService: CalendarTriggerService
    @ObservationIgnored private let notificationManager: NotificationManager
    @ObservationIgnored private let repository: any NoteRepository
    @ObservationIgnored private let launchInbox: RecordingLaunchInbox
    /// Seçili modun saklandığı alan. Enjekte ediliyor çünkü testler
    /// `UserDefaults.standard`a yazdığında paralel koşan paketler birbirinin
    /// seçili modunu eziyordu.
    @ObservationIgnored private let defaults: UserDefaults
    /// Bulut erişimi kurulu mu. Kapanış olarak tutuluyor: proxy oturumu
    /// uygulama açıkken gelebilir, bu yüzden değer her tazelemede yeniden
    /// soruluyor; testler de Keychain'e dokunmadan iki durumu kurabiliyor.
    @ObservationIgnored private let cloudAvailability: @MainActor () -> Bool

    // `deinit` nonisolated olduğu için bu iki alan gözlemleme dışında tutulur;
    // aksi halde makro üreteceği @MainActor getter'a deinit'ten erişilemez.
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var callTask: Task<Void, Never>?
    @ObservationIgnored private var networkToken: UUID?

    private enum Keys {
        static let mode = "aura.processingMode"
    }

    public init(
        quotaManager: QuotaManager = .shared,
        calendarService: CalendarTriggerService = .shared,
        notificationManager: NotificationManager = .shared,
        repository: any NoteRepository = DatabaseManager.shared,
        launchInbox: RecordingLaunchInbox = .shared,
        syncService: QuotaSyncService? = nil,
        defaults: UserDefaults = .standard,
        cloudAvailability: @escaping @MainActor () -> Bool = { CloudAvailability.isConfigured() }
    ) {
        self.quotaManager = quotaManager
        self.syncService = syncService
        self.calendarService = calendarService
        self.notificationManager = notificationManager
        self.repository = repository
        self.launchInbox = launchInbox
        self.defaults = defaults
        self.cloudAvailability = cloudAvailability

        let cloudReady = cloudAvailability()
        self.isCloudConfigured = cloudReady

        // Kayıtlı mod bulut ama bulut bu kurulumda yoksa geri YÜKLENMİYOR:
        // uygulama, seçilemeyen bir modda açılıp kullanıcıyı çalışmayan bir
        // kayıt düğmesiyle karşılardı. Saklanan değere dokunulmuyor — erişim
        // geldiğinde kullanıcının seçimi kendiliğinden geri dönüyor.
        if let raw = defaults.string(forKey: Keys.mode),
           let saved = ProcessingMode(rawValue: raw),
           saved != .onlineCloudFast || cloudReady {
            self.mode = saved
        }
        // Plan dakikası artık QuotaManager'ın kendi deposunda; UserDefaults'ta
        // ikinci bir kopya tutmak iki farklı sayı göstermek demekti.
        self.offlinePlanMinutes = quotaManager.planMonthlyMinutes(.offline)
        self.onlinePlanMinutes = quotaManager.planMonthlyMinutes(.online)
    }

    deinit {
        eventTask?.cancel()
        callTask?.cancel()
        if let networkToken { NetworkMonitor.shared.removeObserver(networkToken) }
    }

    // MARK: Yaşam Döngüsü

    /// `.task` içinde bir kez çağrılır: akışlara abone olur, izinleri toplar,
    /// takvim tetikleyicilerini senkronlar.
    public func bootstrap() async {
        // Enjekte edilmediyse varsayılanı kur. `makeDefault` @MainActor ve
        // proxy rotası yoksa nil dönüyor.
        if syncService == nil {
            syncService = QuotaSyncService.makeDefault(quota: quotaManager)
        }

        observeNotificationEvents()
        observeCallStates()
        observeNetwork()

        // Kalıcı store açılamadıysa uygulama ÇALIŞIYOR görünüyor ama her not
        // uygulama kapanınca yok oluyor. Sessiz bırakmak, kullanıcının geçmişi
        // silinmiş sanmasına ve yeni notlarının da kaybolduğunu fark
        // etmemesine yol açardı.
        if AuraModelContainer.isEphemeral {
            errorMessage = String(localized: "Kayıt veritabanı açılamadı. Bu oturumda aldığın notlar kalıcı olmayacak — uygulamayı yeniden başlatmayı dene.")
        }

        calendarStatus = calendarService.authorizationStatus
        notificationStatus = await notificationManager.authorizationStatus()
        isCallActive = CallObserverService.shared.hasActiveCall

        await refresh()
    }

    /// Not detayından dönüşte çağrılır — yalnız detayın değiştirebildikleri.
    ///
    /// `refresh` burada fazla: takvim taraması, bildirim yeniden planlama ve
    /// sunucu senkronu, bir notu açıp kapatmakla değişmiyor. Detay ise notu
    /// yeniden işleyebiliyor (durum + başlık değişir, kota düşer), görev
    /// işaretleyebiliyor ya da silebiliyor; bunlar olmadan liste eski kartı,
    /// halka eski bakiyeyi gösteriyordu.
    public func reloadNotes() async {
        // Kota yerel okuma; yeniden işleme dakika düşmüş olabilir. Widget da
        // aynı sayıyı göstersin diye yayınlanıyor (değişmediyse yazılmıyor).
        reloadQuota()
        publishSnapshot()

        do {
            notes = try await repository.all()
            minutesUsedThisMonth = try await repository.minutesUsedThisMonth()
        } catch {
            errorMessage = String(localized: "Kayıtlar okunamadı: \(error.localizedDescription)")
        }
    }

    /// Ön plana her dönüşte çağrılır — kota, notlar ve toplantılar tazelenir.
    public func refresh() async {
        isSyncing = true
        defer { isSyncing = false }

        reloadQuota()
        syncQuota()
        isOfflineModelReady = OfflineModelManager.isOfflineReady()
        isCloudConfigured = cloudAvailability()

        // Widget kotayı kendi hesaplamıyor; buradan besleniyor.
        // `isOfflineModelReady` üç satır önce okundu; varsayılan argüman aynı
        // JSON okuma + dosya kontrolünü MainActor'da bir kez daha yapardı.
        publishSnapshot()

        do {
            notes = try await repository.all()
            minutesUsedThisMonth = try await repository.minutesUsedThisMonth()
        } catch {
            errorMessage = String(localized: "Kayıtlar okunamadı: \(error.localizedDescription)")
        }

        calendarStatus = calendarService.authorizationStatus
        notificationStatus = await notificationManager.authorizationStatus()

        if calendarStatus == .fullAccess, notificationStatus == .authorized {
            upcomingMeetings = await notificationManager.syncMeetingTriggers(
                using: calendarService,
                leadTimeMinutes: 2
            )
            scheduledReminderCount = await notificationManager.pendingMeetingReminderCount()
        } else if calendarStatus == .fullAccess {
            // Bildirim izni yokken de toplantılar LİSTELENİYOR; eksik olan
            // yalnız hatırlatma. Sayaç sıfırlanmazsa izin geri alındıktan
            // sonra başlıkta eski "N hatırlatma" kalırdı.
            upcomingMeetings = await calendarService.upcomingMeetings()
            scheduledReminderCount = 0
        } else {
            upcomingMeetings = []
            scheduledReminderCount = 0
        }

        // Siri / Kısayol / Action Button uygulamayı açtıysa niyet burada
        // karşılanıyor: ön plana her dönüşte kutuya bakılıyor.
        consumeLaunchRequest()
    }

    // MARK: Dışarıdan gelen kayıt istekleri

    /// Kutuda bekleyen "kaydı başlat" isteğini uygular.
    ///
    /// Kayıt zaten açıksa dokunmuyoruz — kullanıcının süren kaydını başka bir
    /// niyetle kesmek, kaybedilen ses demek olurdu.
    public func consumeLaunchRequest(now: Date = Date()) {
        guard recordingIntent == nil else {
            // İstek kutuda BIRAKILMIYOR. Bırakılsaydı tazelik penceresi
            // (5 dk) içinde biten kaydın ardından gelen ilk tazeleme onu
            // tüketir, kullanıcının o an istemediği yeni bir kayıt ekranı
            // açardı. Kayıt sürerken gelen "kaydı başlat" zaten karşılanmış
            // sayılır.
            launchInbox.clear()
            return
        }
        guard let request = launchInbox.take(now: now) else { return }

        // AÇIKÇA istenen mod karşılanamıyorsa kayıt BAŞLAMIYOR.
        //
        // Eski hali sessizce `self.mode`'a düşüyordu: Kontrol Merkezi'ndeki
        // "Zero-Cloud Kayıt" düğmesine basan kullanıcı, model kurulu değilse ve
        // son seçili mod Online ise buluta kaydediyordu. Bu bir kolaylık
        // meselesi değil — uygulamanın verdiği tek sözün sessizce bozulması.
        let requestedMode = request.mode ?? mode
        guard canStartRecording(in: requestedMode) else { return }

        mode = requestedMode

        recordingIntent = RecordingIntent(
            mode: requestedMode,
            template: request.template,
            source: request.source,
            contextTitle: request.contextTitle
        )
    }

    // MARK: İzinler

    /// Onboarding / boş durum kartından çağrılır: bildirim + takvim izni ister,
    /// ardından ilk senkronizasyonu yapar.
    ///
    /// Takvim ÖNCE soruluyor ve bildirim reddi onu rehin almıyor. Eski sıra
    /// (önce bildirim, reddedilirse dön) bildirimi bir kez reddeden kullanıcının
    /// takvim iznini hiç isteyememesine yol açıyordu: toplantı listesi, yalnız
    /// hatırlatma için gereken bir izne bağlanmıştı.
    public func enableMeetingTriggers() async {
        if calendarStatus == .notDetermined {
            _ = await calendarService.requestAccess()
        }
        calendarStatus = calendarService.authorizationStatus

        // Reddedilmiş bildirim izni yeniden sorulamaz; sormayı denemek
        // sistemin sessizce "hayır" dönmesinden başka bir şey üretmiyor. O
        // durumda görünüm kullanıcıyı sistem Ayarları'na gönderiyor.
        notificationStatus = await notificationManager.authorizationStatus()
        if notificationStatus != .authorized, notificationStatus != .denied {
            _ = await notificationManager.requestAuthorization()
            notificationStatus = await notificationManager.authorizationStatus()
        }

        guard calendarStatus == .fullAccess else {
            errorMessage = AuraError.calendarPermissionDenied.errorDescription
            return
        }

        await refresh()
    }

    // MARK: Mod

    public func select(mode newMode: ProcessingMode) {
        if newMode == .offlineZeroCloud {
            isOfflineModelReady = OfflineModelManager.isOfflineReady()
            guard isOfflineModelReady else {
                // Model yoksa kullanıcıyı sessizce online'da bırakmak yerine uyar.
                errorMessage = AuraError.offlineModelMissing.errorDescription
                offersModelDownload = true
                return
            }
        }
        if newMode == .onlineCloudFast {
            isCloudConfigured = cloudAvailability()
            guard isCloudConfigured else {
                // Seçilebilseydi halka bulut dakikasını gösterir, kayıt düğmesi
                // de hiçbir zaman işlenemeyecek bir kaydı başlatırdı.
                errorMessage = Self.cloudUnavailableMessage
                return
            }
        }
        mode = newMode
    }

    /// Bulut işleme yokken gösterilen tek cümle. Var olmayan bir "oturum aç"
    /// ya da "anahtar gir" yüzeyine işaret ETMİYOR; kullanıcının bugün
    /// yapabileceği tek şeyi söylüyor.
    static var cloudUnavailableMessage: String {
        String(localized: "Bulut işleme bu sürümde etkin değil. Kayıtlarını cihaz içi modda işleyebilirsin.")
    }

    /// Paywall'ı açar ve hangi havuzu anlatacağını söyler.
    ///
    /// Havuz verilmezse SEÇİLİ modunki kullanılıyor: kota hapı ve taç düğmesi
    /// belirli bir havuza takılmadan açıldıkları için kullanıcının o an
    /// baktığı havuz doğru varsayılan.
    public func presentPaywall(for lane: QuotaLane? = nil) {
        paywallLane = lane ?? activeLane
        isPaywallPresented = true
    }

    /// Uyarı kapandığında iliştirilen durumu da temizler.
    public func dismissError() {
        errorMessage = nil
        offersModelDownload = false
    }

    // MARK: Kayıt Tetikleyicileri

    public func startManualRecording() {
        guard canStartRecording(in: mode) else { return }
        recordingIntent = RecordingIntent(mode: mode, template: .quickNotes, source: .manual)
    }

    public func startRecording(for meeting: MeetingCandidate) {
        guard canStartRecording(in: mode) else { return }
        recordingIntent = RecordingIntent(
            mode: mode,
            template: .meetingNotes,
            source: .calendar,
            contextTitle: meeting.title
        )
    }

    public func startCallRecording() {
        guard canStartRecording(in: mode) else { return }
        recordingIntent = RecordingIntent(
            mode: mode,
            template: .phoneCallSummary,
            source: .phoneCall,
            contextTitle: String(localized: "Telefon görüşmesi")
        )
    }

    /// Kayıt başlatmanın TEK kapısı.
    ///
    /// Hazırlık kaydın SONUNDA değil başında denetleniyor: eskiden kullanıcı
    /// 40 dakikalık toplantıyı sonuna kadar kaydedip "Durdur"a bastıktan sonra
    /// `offlineModelMissing` alıyordu ve o fazdan tekrar deneme yolu yoktu.
    ///
    /// "Süren kayıt var mı" da burada. Bu denetim yalnız kutudan gelen istekte
    /// yapılıyordu ve bildirimdeki "Kaydı Başlat" eylemi süren kaydın niyetini
    /// değiştirebiliyordu. `sheet(item:)` kimliği değişen öğede mevcut kayıt
    /// ekranını kapatıp yenisini açar; not yalnızca durdurulurken yazıldığı
    /// için o kayıt nota dönüşmeden kayboluyordu.
    private func canStartRecording(in requestedMode: ProcessingMode) -> Bool {

        guard recordingIntent == nil else { return false }

        // Bulut erişimi kotadan ÖNCE: erişim yokken paywall açmak, hiç
        // kullanılamayacak bulut dakikasını satmaya çalışmak olurdu.
        if requestedMode == .onlineCloudFast {
            isCloudConfigured = cloudAvailability()
            guard isCloudConfigured else {
                errorMessage = Self.cloudUnavailableMessage
                return false
            }
        }

        // Kapı, kullanıcının SEÇTİĞİ modun havuzuna bakıyor. Etkin havuza
        // bakmak yanlış olurdu: kayıt başka bir modla da başlatılabiliyor
        // (widget, kısayol, takvim tetikleyicisi).
        let lane = QuotaLane(mode: requestedMode)
        reloadQuota()
        guard remaining(lane) >= 30 else {
            presentPaywall(for: lane)
            return false
        }

        // Dosya sistemi kontrolü ucuz; kullanıcı ekranı açık bırakıp modeli
        // Ayarlar'dan indirmiş olabilir.
        isOfflineModelReady = OfflineModelManager.isOfflineReady()

        guard requestedMode != .offlineZeroCloud || isOfflineModelReady else {
            errorMessage = AuraError.offlineModelMissing.errorDescription
            // Uyarı ile indirme ekranını aynı anda açmak yerine kullanıcıya
            // uyarının içinden bir çıkış yolu veriyoruz.
            offersModelDownload = true
            return false
        }

        return true
    }

    // MARK: Sonuçlar

    /// RecordingView işlemi tamamladıktan sonra çağrılır.
    public func recordingFinished(with outcome: RecordingOutcome?) async {
        recordingIntent = nil
        if let outcome {
            do {
                notes = try await repository.insert(outcome.note)
                // Zaman damgalı parçalar ayrı tabloda; not eklendikten sonra yazılır.
                if !outcome.segments.isEmpty {
                    try await repository.replaceSegments(outcome.segments, forNote: outcome.note.id)
                }
                minutesUsedThisMonth = try await repository.minutesUsedThisMonth()
            } catch {
                // Kota zaten düşüldü; notu kaybettiğimizi kullanıcıdan gizlemeyelim.
                errorMessage = String(localized: "Not kaydedilemedi: \(error.localizedDescription)")
            }
        } else {
            // Kayıt ekranı hata ya da iptalle kapandı. İşleme başlamışsa not
            // zaten `.failed` olarak yazıldı; listeyi tazelemezsek kullanıcı
            // onu göremezdi.
            do {
                notes = try await repository.all()
                minutesUsedThisMonth = try await repository.minutesUsedThisMonth()
            } catch {
                errorMessage = String(localized: "Kayıtlar okunamadı: \(error.localizedDescription)")
            }
        }
        reloadQuota()

        // Kayıt bittiğinde widget'ı hemen tazele. Yalnızca `refresh()` içinde
        // yayınlansaydı widget bir saate kadar eski bakiyeyi gösterirdi.
        publishSnapshot()
    }

    /// Çevrimdışı tüketimi sunucuyla uzlaştırır.
    ///
    /// Sonuç kullanıcıya GÖSTERİLMİYOR: senkron arka plan işi ve başarısız
    /// olması kullanıcının çözebileceği bir şey değil. Sayaç kümülatif olduğu
    /// için başarısız denemede kayıp da yok — bir sonraki denemede aynı değer
    /// gidiyor.
    ///
    /// Sıklık denetimi servisin kendisinde (`minimumAttemptInterval`): ağ
    /// durumu metroda saniyede birkaç kez değişebiliyor ve her dalgalanma bir
    /// istek üretmemeli.
    private func syncQuota() {
        guard let syncService else { return }
        Task { [weak self] in
            guard case .synced = await syncService.sync() else { return }
            // Sunucu bakiyeyi değiştirdi; ekran ve widget bayat kalmasın.
            self?.reloadQuota()
            self?.publishSnapshot()
        }
    }

    // MARK: Kota tazeleme

    /// İki havuzu ve iki planı birlikte okur.
    ///
    /// Tek çağrıda toplanıyor: ayrı ayrı okunsaydı bir yerde havuzlardan
    /// birini tazelemeyi unutmak sessiz bir bayat sayı üretirdi.
    private func reloadQuota() {
        offlineRemainingSeconds = quotaManager.getRemainingSeconds(.offline)
        onlineRemainingSeconds = quotaManager.getRemainingSeconds(.online)
        offlinePlanMinutes = quotaManager.planMonthlyMinutes(.offline)
        onlinePlanMinutes = quotaManager.planMonthlyMinutes(.online)
    }

    private func publishSnapshot() {
        // `isOfflineModelReady` çağıranlarda zaten okundu; varsayılan argüman
        // aynı JSON okuma + dosya kontrolünü MainActor'da tekrarlardı.
        //
        // Yenileme tarihi AÇIKÇA bu görünüm modelinin yöneticisinden geçiliyor:
        // varsayılan argüman `QuotaManager.shared`'ı okuyor. Bakiye enjekte
        // edilen yöneticiden, tarih paylaşılandan gelseydi (testler, önizleme)
        // widget iki farklı kaynağın karışımını gösterirdi.
        QuotaSnapshotPublisher.publish(
            lane: activeLane,
            offlineRemainingMinutes: offlineRemainingMinutes,
            offlinePlanMinutes: offlinePlanMinutes,
            onlineRemainingMinutes: onlineRemainingMinutes,
            onlinePlanMinutes: onlinePlanMinutes,
            offlineAvailable: isOfflineModelReady,
            nextRenewalAt: quotaManager.nextRenewalDate()
        )
    }

    public func delete(_ note: NoteSummary) async {
        do {
            notes = try await repository.delete(id: note.id)
            minutesUsedThisMonth = try await repository.minutesUsedThisMonth()
        } catch {
            errorMessage = String(localized: "Not silinemedi: \(error.localizedDescription)")
        }
    }

    // MARK: Akışlar

    private func observeNetwork() {
        guard networkToken == nil else { return }
        NetworkMonitor.shared.start()
        networkToken = NetworkMonitor.shared.observe { [weak self] state in
            Task { @MainActor in
                self?.networkReachability = state
                // Bağlantı geri geldiği AN uzlaştırma. Kullanıcı uçaktan
                // inip uygulamayı açmasa bile — panel açıkken de olur.
                if state == .reachable { self?.syncQuota() }
            }
        }
    }

    private func observeNotificationEvents() {
        guard eventTask == nil else { return }
        eventTask = Task { [weak self] in
            for await event in NotificationManager.shared.events {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    private func handle(_ event: AuraNotificationEvent) {
        switch event.kind {
        case .startRecording:
            startRecordingFromNotification(
                template: event.suggestedTemplate,
                source: event.source,
                title: event.title
            )
        case .open, .snoozed, .dismissed:
            Task { await self.refresh() }
        }
    }

    /// Bildirimdeki "Kaydı Başlat" eylemi.
    ///
    /// Öteki tetikleyicilerle aynı kapıdan geçiyor: toplantı hatırlatması
    /// model eksikken kaydı başlatmamalı, süren bir kaydın üzerine de
    /// yazmamalı. İkincisi eksikti — art arda iki toplantıda ikinci
    /// hatırlatmanın eylemine basmak süren kaydı nota dönüşmeden kapatıyordu.
    ///
    /// Olaydan ayrı bir metot, çünkü akış `NotificationManager.shared`e bağlı
    /// ve bu yolun kapıdan geçtiğini sınamanın başka yolu yok.
    func startRecordingFromNotification(
        template: SummaryTemplate,
        source: RecordingTriggerSource,
        title: String?
    ) {
        guard canStartRecording(in: mode) else { return }
        recordingIntent = RecordingIntent(
            mode: mode,
            template: template,
            source: source,
            contextTitle: title
        )
    }

    private func observeCallStates() {
        guard callTask == nil else { return }
        callTask = Task { [weak self] in
            for await state in CallObserverService.shared.states {
                guard let self else { return }
                self.isCallActive = state.isConnected
            }
        }
    }
}

// Offline hazırlık kontrolü artık `OfflineModelManager` üzerinden yapılıyor
// (kurulum kaydı + klasör doğrulaması). Eski `OfflineAssetChecker` yer tutucusu
// kaldırıldı.
