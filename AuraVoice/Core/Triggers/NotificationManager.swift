//
//  NotificationManager.swift
//  AuraVoice
//
//  Eyleme dönüştürülebilir yerel bildirimler (Actionable Notifications).
//  CalendarTriggerService'ten gelen toplantı adaylarını bildirime çevirir,
//  CallObserverService'ten gelen "arama bağlandı" olayını anında uyarıya döker.
//
//  Sürekli dinleme YOKTUR: uygulama yalnızca kullanıcı bildirimdeki
//  "Kaydı Başlat" eylemine dokunduğunda mikrofonu açar.
//
//  Swift 6 notu: `UNUserNotificationCenterDelegate` geri çağrıları arbitrary
//  thread'den gelir. Sınıf aktöre bağlanmak yerine durumsuz + `@unchecked
//  Sendable` tutulur; UI tarafına iletim `AsyncStream` üzerinden yapılır ve
//  akışı tüketen taraf (AppCoordinator / DashboardViewModel) @MainActor'dır.
//

import Foundation
import UserNotifications

// MARK: - Olay Modeli

public enum RecordingTriggerSource: String, Sendable, Codable {
    case manual
    case calendar
    case phoneCall
    case widget
    case siri
    case actionButton
}

public struct AuraNotificationEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Kullanıcı "Kaydı Başlat" dedi → kayıt ekranı açılmalı.
        case startRecording
        /// Bildirime dokunuldu → ilgili ekrana git.
        case open
        /// 5 dakika ertelendi.
        case snoozed
        /// Kullanıcı yok saydı.
        case dismissed
    }

    public let kind: Kind
    public let source: RecordingTriggerSource
    public let meetingID: String?
    public let title: String?
    public let suggestedTemplate: SummaryTemplate
}

// MARK: - Yönetici

public final class NotificationManager: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {

    public static let shared = NotificationManager()

    // Kategori & eylem kimlikleri
    public enum Category {
        public static let meeting = "AURA_MEETING"
        public static let call = "AURA_CALL"
    }

    public enum Action {
        public static let startRecording = "AURA_START_RECORDING"
        public static let snooze = "AURA_SNOOZE_5"
        public static let dismiss = "AURA_DISMISS"
    }

    private enum PayloadKey {
        static let source = "aura.source"
        static let meetingID = "aura.meetingID"
        static let title = "aura.title"
        static let startDate = "aura.startDate"
        static let template = "aura.template"
    }

    /// Toplantı bildirimlerinin kimlik öneki — senkronizasyonda temizlik için.
    private static let meetingIdentifierPrefix = "aura.meeting."
    /// Erteleme bildirimleri AYRI önek taşıyor. Eskiden kimlikleri
    /// `aura.meeting.<id>.snooze` idi; senkron "takvimde karşılığı olmayan
    /// `aura.meeting.` isteği bayattır" dediği için ertelemeyi planlandığı
    /// anda siliyordu ve "5 dk Ertele" hiç çalışmayan bir düğmeydi.
    private static let snoozeIdentifierPrefix = "aura.snooze."
    private static let callIdentifierPrefix = "aura.call."

    /// Görüşme ipucunun SABİT kimliği. Her bildirim için yeni UUID üretilirken
    /// beklet/devam gibi her durum değişimi ekrana bir bildirim daha
    /// yığıyordu; sabit kimlikte yeni istek eskisinin yerini alır.
    static let activeCallIdentifier = "aura.call.active"

    // MARK: - Kimlik kuralları (saf — birim testlerle doğrulanır)

    /// Senkronun sileceği bekleyen toplantı hatırlatmaları: takvimde artık
    /// karşılığı olmayanlar. Erteleme ve görüşme bildirimlerine DOKUNMAZ —
    /// onları takvim değil kullanıcı ya da görüşme durumu yönetiyor.
    static func staleMeetingIdentifiers(pending: [String], desired: Set<String>) -> [String] {
        pending.filter { $0.hasPrefix(meetingIdentifierPrefix) && !desired.contains($0) }
    }

    static func snoozeIdentifier(forMeetingID meetingID: String) -> String {
        snoozeIdentifierPrefix + meetingID
    }

    /// Takvim hatırlatması ya da onun ertelemesi mi? Sayım ve toplu iptal
    /// ikisini birlikte ele alıyor: kullanıcı açısından ikisi de "bekleyen
    /// toplantı hatırlatması".
    static func isMeetingReminderIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix(meetingIdentifierPrefix) || identifier.hasPrefix(snoozeIdentifierPrefix)
    }

    static func callPromptIdentifiers(in identifiers: [String]) -> [String] {
        identifiers.filter { $0.hasPrefix(callIdentifierPrefix) }
    }

    /// Hatırlatmanın şu andan kaç saniye sonra çalacağı; çalma anı geçmişse
    /// (ya da 5 saniyeden yakınsa) nil — o bildirim planlanmaz.
    static func meetingReminderDelay(
        startDate: Date,
        leadTimeMinutes: Int,
        now: Date = Date()
    ) -> TimeInterval? {
        let fireDate = startDate.addingTimeInterval(-Double(leadTimeMinutes) * 60)
        let delay = fireDate.timeIntervalSince(now)
        return delay > 5 ? delay : nil
    }

    private let center = UNUserNotificationCenter.current()
    private let continuation: AsyncStream<AuraNotificationEvent>.Continuation

    /// Kullanıcı bildirim eylemlerinin akışı. Uygulama başlangıcında bir kez tüketilir.
    public let events: AsyncStream<AuraNotificationEvent>

    private override init() {
        let (stream, continuation) = AsyncStream<AuraNotificationEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(8)
        )
        self.events = stream
        self.continuation = continuation
        super.init()
    }

    // MARK: - Kurulum

    /// `AppDelegate.didFinishLaunching` içinde ÇAĞRILMALI (uygulama açılmadan
    /// gelen bildirim eylemlerinin kaybolmaması için delegate erken atanır).
    public func bootstrap() {
        center.delegate = self
        registerCategories()
    }

    public func registerCategories() {
        let start = UNNotificationAction(
            identifier: Action.startRecording,
            title: String(localized: "Kaydı Başlat"),
            options: [.foreground, .authenticationRequired]
        )
        let snooze = UNNotificationAction(
            identifier: Action.snooze,
            title: String(localized: "5 dk Ertele"),
            options: []
        )
        let dismiss = UNNotificationAction(
            identifier: Action.dismiss,
            title: String(localized: "Yok Say"),
            options: [.destructive]
        )

        let meeting = UNNotificationCategory(
            identifier: Category.meeting,
            actions: [start, snooze, dismiss],
            intentIdentifiers: [],
            hiddenPreviewsBodyPlaceholder: String(localized: "Yaklaşan toplantı"),
            options: [.customDismissAction]
        )

        let call = UNNotificationCategory(
            identifier: Category.call,
            actions: [start, dismiss],
            intentIdentifiers: [],
            hiddenPreviewsBodyPlaceholder: String(localized: "Devam eden görüşme"),
            options: [.customDismissAction]
        )

        center.setNotificationCategories([meeting, call])
    }

    // MARK: - İzin

    @discardableResult
    public func requestAuthorization() async -> Bool {
        do {
            // `.timeSensitive` iOS 15'te kullanımdan kaldırıldı: artık izin
            // isteğiyle değil, entitlement ile veriliyor
            // (Support/AuraVoice.entitlements içinde tanımlı).
            return try await center.requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            print("[AuraVoice] Bildirim izni hatası: \(error.localizedDescription)")
            return false
        }
    }

    public func authorizationStatus() async -> UNAuthorizationStatus {
        await center.notificationSettings().authorizationStatus
    }

    // MARK: - Takvim Senkronizasyonu

    /// CalendarTriggerService ile entegre ana giriş noktası.
    /// Yaklaşan toplantıları tarar, silinen/değişen etkinliklerin bildirimlerini
    /// iptal eder, eksik olanları planlar. İdempotenttir — her açılışta ve
    /// `didBecomeActive`'de güvenle çağrılabilir.
    @discardableResult
    public func syncMeetingTriggers(
        using calendar: CalendarTriggerService = .shared,
        leadTimeMinutes: Int = 2,
        withinHours: Int = 12
    ) async -> [MeetingCandidate] {

        guard await authorizationStatus() != .denied else { return [] }
        guard await calendar.requestAccess() else { return [] }

        let candidates = await calendar.upcomingMeetings(withinHours: withinHours)
        let desired = Dictionary(
            candidates.map { (Self.meetingIdentifierPrefix + $0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // 1) Artık geçerli olmayan planlı bildirimleri temizle.
        //    Erteleme bildirimleri bu süzgecin dışında: kullanıcı "5 dk Ertele"
        //    dediği an Dashboard bu senkronu yeniden koşturuyor.
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        let staleIdentifiers = Self.staleMeetingIdentifiers(
            pending: pending,
            desired: Set(desired.keys)
        )
        if !staleIdentifiers.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: staleIdentifiers)
        }

        // 2) Eksik olanları planla.
        let existing = Set(pending)
        for (identifier, candidate) in desired where !existing.contains(identifier) {
            await scheduleMeetingReminder(for: candidate, leadTimeMinutes: leadTimeMinutes)
        }

        return candidates
    }

    /// Tek bir toplantı için hatırlatma planlar. Fırlatma zamanı geçmişse atlanır.
    public func scheduleMeetingReminder(for candidate: MeetingCandidate, leadTimeMinutes: Int = 2) async {
        guard let delay = Self.meetingReminderDelay(
            startDate: candidate.startDate,
            leadTimeMinutes: leadTimeMinutes
        ) else { return }

        let content = UNMutableNotificationContent()
        content.title = candidate.title
        content.body = candidate.isVirtual
            ? String(localized: "Toplantı \(leadTimeMinutes) dk sonra başlıyor. Kaydı başlatıp özet çıkarabilirim.")
            : String(localized: "Toplantın başlamak üzere. Tek dokunuşla kaydı başlat.")
        content.subtitle = AuraFormatTime.meetingSubtitle(
            start: candidate.startDate,
            durationMinutes: candidate.durationMinutes
        )
        content.sound = .default
        content.categoryIdentifier = Category.meeting
        content.interruptionLevel = .timeSensitive
        content.relevanceScore = 0.9
        content.threadIdentifier = "aura.meetings"
        content.userInfo = [
            PayloadKey.source: RecordingTriggerSource.calendar.rawValue,
            PayloadKey.meetingID: candidate.id,
            PayloadKey.title: candidate.title,
            PayloadKey.startDate: candidate.startDate.timeIntervalSince1970,
            PayloadKey.template: SummaryTemplate.meetingNotes.rawValue
        ]

        // Toplantı MUTLAK bir anda başlıyor, o yüzden tetikleyici de mutlak
        // (şu andan itibaren geçen süre). Eski hali saat dilimi içermeyen
        // takvim bileşenleriyle kuruluyordu; öyle bir tetikleyici DUVAR
        // SAATİNE göre eşleşir: planlamadan sonra saat dilimi değiştiren
        // kullanıcı (uçuş, sınır geçişi) hatırlatmayı yeni bölgenin aynı
        // saatinde, yani toplantıdan saatler önce ya da sonra alıyordu.
        // Kimlik başlangıç anını içerdiği için senkron da bunu düzeltmiyordu.
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)

        let request = UNNotificationRequest(
            identifier: Self.meetingIdentifierPrefix + candidate.id,
            content: content,
            trigger: trigger
        )

        do {
            try await center.add(request)
        } catch {
            print("[AuraVoice] Toplantı bildirimi planlanamadı: \(error.localizedDescription)")
        }
    }

    // MARK: - Telefon Görüşmesi

    /// CallObserverService "arama bağlandı" dediğinde çağrılır ve kullanıcıya
    /// hoparlör ipucu verir.
    ///
    /// Yalnızca süreç ÇALIŞIRKEN: CallKit geri çağrıları askıya alınmış
    /// uygulamaya ulaşmıyor, yani uygulama arka planda uyuyorsa bu ipucu hiç
    /// gönderilmez. Cihazda doğrulanmadı.
    public func notifyCallConnected() async {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Görüşme kaydı hazır")
        content.body = String(localized: "Hoparlörü açarak kaydı başlatabilirsiniz.")
        content.sound = .default
        content.categoryIdentifier = Category.call
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = "aura.calls"
        content.userInfo = [
            PayloadKey.source: RecordingTriggerSource.phoneCall.rawValue,
            PayloadKey.template: SummaryTemplate.phoneCallSummary.rawValue
        ]

        let request = UNNotificationRequest(
            identifier: Self.activeCallIdentifier,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )
        try? await center.add(request)
    }

    /// Görüşme bitince ipucunu hem bekleyenlerden hem Bildirim Merkezi'nden
    /// kaldırır.
    ///
    /// Eski hali kimlikleri yalnızca BEKLEYEN isteklerden topluyordu. İpucu
    /// 1 saniyelik tetikleyiciyle kurulduğu için görüşme bittiğinde çoktan
    /// teslim edilmiş oluyor, bekleyenler listesinde görünmüyordu: biten her
    /// görüşmeden sonra ekranda "Hoparlörü açarak kaydı başlatabilirsiniz"
    /// diyen bayat bir bildirim kalıyordu.
    public func cancelCallPrompts() async {
        let pendingIdentifiers = await center.pendingNotificationRequests().map(\.identifier)
        let pending = Self.callPromptIdentifiers(in: pendingIdentifiers)
        if !pending.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: pending)
        }

        let deliveredIdentifiers = await deliveredNotificationIdentifiers()
        let delivered = Self.callPromptIdentifiers(in: deliveredIdentifiers)
        if !delivered.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: delivered)
        }
    }

    /// Teslim edilmiş bildirimlerin kimlikleri.
    ///
    /// Tamamlama bloklu biçim bilerek seçildi: `UNNotification` nesneleri
    /// bloğun dışına hiç çıkmıyor, sınırı yalnızca `String` geçiyor.
    private func deliveredNotificationIdentifiers() async -> [String] {
        await withCheckedContinuation { (resumption: CheckedContinuation<[String], Never>) in
            self.center.getDeliveredNotifications { notifications in
                resumption.resume(returning: notifications.map { $0.request.identifier })
            }
        }
    }

    // MARK: - Erteleme

    private func scheduleSnooze(from userInfo: [AnyHashable: Any], minutes: Int = 5) async {
        let content = UNMutableNotificationContent()
        content.title = (userInfo[PayloadKey.title] as? String) ?? String(localized: "Toplantı kaydı")
        content.body = String(localized: "Ertelendi — hâlâ kaydetmek ister misin?")
        content.sound = .default
        content.categoryIdentifier = Category.meeting
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = "aura.meetings"
        content.userInfo = userInfo

        let meetingID = (userInfo[PayloadKey.meetingID] as? String) ?? UUID().uuidString
        let request = UNNotificationRequest(
            identifier: Self.snoozeIdentifier(forMeetingID: meetingID),
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: Double(minutes) * 60, repeats: false)
        )
        try? await center.add(request)
    }

    // MARK: - UNUserNotificationCenterDelegate

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        // Uygulama ön plandayken de banner göster: kullanıcı toplantıyı kaçırmasın.
        [.banner, .list, .sound]
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo

        let source = (userInfo[PayloadKey.source] as? String)
            .flatMap(RecordingTriggerSource.init(rawValue:)) ?? .manual
        let template = (userInfo[PayloadKey.template] as? String)
            .flatMap(SummaryTemplate.init(rawValue:)) ?? .meetingNotes
        let meetingID = userInfo[PayloadKey.meetingID] as? String
        let title = userInfo[PayloadKey.title] as? String

        let kind: AuraNotificationEvent.Kind
        switch response.actionIdentifier {
        case Action.startRecording:
            kind = .startRecording
        case Action.snooze:
            await scheduleSnooze(from: userInfo)
            kind = .snoozed
        case Action.dismiss, UNNotificationDismissActionIdentifier:
            kind = .dismissed
        case UNNotificationDefaultActionIdentifier:
            kind = .open
        default:
            kind = .open
        }

        continuation.yield(
            AuraNotificationEvent(
                kind: kind,
                source: source,
                meetingID: meetingID,
                title: title,
                suggestedTemplate: template
            )
        )
    }

    // MARK: - Bakım

    public func cancelAllMeetingReminders() async {
        // Ertelemeler de gidiyor: "hepsini iptal et" dendikten beş dakika
        // sonra yine bildirim göndermek o isteği yok saymak olurdu.
        let identifiers = await center.pendingNotificationRequests()
            .map(\.identifier)
            .filter { Self.isMeetingReminderIdentifier($0) }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    public func pendingMeetingReminderCount() async -> Int {
        await center.pendingNotificationRequests()
            .map(\.identifier)
            .filter { Self.isMeetingReminderIdentifier($0) }
            .count
    }
}

/// Bildirim altyazısı için hafif biçimlendirici (Core katmanının UI'a bağımlı olmaması adına).
enum AuraFormatTime {
    static func meetingSubtitle(start: Date, durationMinutes: Int) -> String {
        String(localized: "\(start.formatted(date: .omitted, time: .shortened)) · \(durationMinutes) dk")
    }
}
