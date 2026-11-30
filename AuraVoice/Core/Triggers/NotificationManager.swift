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
        /// Planlanan hatırlatmanın içerik özeti (bkz. `reminderFingerprint`).
        static let fingerprint = "aura.fingerprint"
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

    /// Senkronun sileceği bekleyen toplantı hatırlatmaları: istenen kümede
    /// olmayanlar (takvimden silinen ya da tavanın dışına düşen toplantılar).
    /// Erteleme ve görüşme bildirimlerine DOKUNMAZ —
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

    // MARK: - Hatırlatma ufku (saf — birim testlerle doğrulanır)

    /// Hatırlatmaların kaç saat ileriye planlandığı.
    ///
    /// Hatırlatmalar yalnızca uygulama tazelendiğinde (Dashboard.refresh)
    /// planlanıyor; arka plan görevi yok. Ufuk eskiden 12 saatti: kullanıcı
    /// uygulamayı o gün açmadıysa hiçbir toplantı için bildirim gelmiyordu.
    /// 72 saat, cuma akşamı açılan uygulamanın pazartesi sabahki toplantıyı
    /// da kapsaması için seçildi (≈63 saat). Daha uzağı, takvimde sonradan
    /// değişen etkinlik için bayat bildirim riskini büyütüyor.
    public static let reminderHorizonHours = 72

    /// Aynı anda bekleyen en fazla toplantı hatırlatması.
    ///
    /// iOS uygulama başına yalnızca en yakın 64 bekleyen yerel bildirimi
    /// tutuyor, gerisini sessizce atıyor. Pay, erteleme bildirimleri ve
    /// görüşme ipucu için: onlar beş dakika / bir saniye içinde çaldığı
    /// için sistem önce EN UZAK toplantı hatırlatmasını atardı.
    static let maxPendingMeetingReminders = 50

    /// Hatırlatma planlanacak toplantılar: çalma anı henüz gelmemiş, ufuk
    /// içinde başlayan, en yakından uzağa, tavanla kesilmiş, tekrarsız.
    ///
    /// Tavan aşıldığında EN YAKIN toplantılar kazanıyor: kaçırılması en
    /// olası olan onlar, uzaktakiler bir sonraki açılışta sıraya giriyor.
    /// Çalma anına 5 saniyeden az kalanlar da listede kalıyor; planlama
    /// adımı onları zaten atlıyor ama bekleyen hâllerinin senkronda
    /// "bayat" diye çalmadan hemen önce silinmemesi gerekiyor.
    static func meetingsToRemind(
        from candidates: [MeetingCandidate],
        leadTimeMinutes: Int,
        horizonHours: Int,
        limit: Int,
        now: Date
    ) -> [MeetingCandidate] {
        let horizonEnd = now.addingTimeInterval(Double(horizonHours) * 3600)
        let leadTime = Double(leadTimeMinutes) * 60

        let eligible = candidates
            .filter { candidate in
                candidate.startDate.addingTimeInterval(-leadTime) > now
                    && candidate.startDate <= horizonEnd
            }
            // Eşit başlangıçta kimliğe göre: tavan sınırındaki seçim her
            // senkronda aynı olsun, iki toplantı arasında gidip gelmesin.
            .sorted { ($0.startDate, $0.id) < ($1.startDate, $1.id) }

        var selected: [MeetingCandidate] = []
        var seen = Set<String>()
        for candidate in eligible {
            if selected.count >= limit { break }
            if seen.insert(candidate.id).inserted {
                selected.append(candidate)
            }
        }
        return selected
    }

    /// Dashboard'un listelediği toplantılar: ufuk genişledi diye panel üç
    /// günlük etkinlikle dolmasın, eskisi gibi yakın pencereyi göstersin.
    /// Süren toplantılar (başlangıcı geçmiş) dahil.
    static func meetingsForDisplay(
        _ candidates: [MeetingCandidate],
        withinHours: Int,
        now: Date
    ) -> [MeetingCandidate] {
        let end = now.addingTimeInterval(Double(withinHours) * 3600)
        return candidates.filter { $0.startDate < end }
    }

    /// Bildirimin içeriğini belirleyen alanların özeti.
    ///
    /// Kimlik (etkinlik + başlangıç anı) yalnızca saat değişimini yakalıyor.
    /// Ufuk üç güne çıkınca "başlığı ya da süresi sonradan değişen etkinlik"
    /// olasılığı da büyüdü: kimlik aynı kaldığı için eski başlıklı bildirim
    /// yerinde duruyordu. Özet değişince istek aynı kimlikle yeniden
    /// ekleniyor; `UNUserNotificationCenter.add` bekleyeni değiştiriyor.
    static func reminderFingerprint(for candidate: MeetingCandidate, leadTimeMinutes: Int) -> String {
        [
            candidate.title,
            String(Int(candidate.endDate.timeIntervalSince1970)),
            candidate.isVirtual ? "virtual" : "inPerson",
            String(leadTimeMinutes)
        ].joined(separator: "\u{1F}")
    }

    /// Bir senkronun yapacağı iş.
    struct MeetingReminderPlan: Equatable, Sendable {
        /// Takvimde karşılığı kalmayan ya da tavanın dışına düşen bekleyenler.
        let staleIdentifiers: [String]
        /// Hiç planlanmamış ya da içeriği değişmiş toplantılar.
        let toSchedule: [MeetingCandidate]
    }

    /// Seçilen toplantılarla bekleyen istekleri karşılaştırır.
    ///
    /// - Parameter pendingFingerprints: Bekleyen isteklerin özeti; eski
    ///   sürümün planladığı isteklerde özet yok — onlar bir kez yeniden
    ///   planlanıp özet kazanıyor.
    static func planMeetingReminders(
        selected: [MeetingCandidate],
        pendingIdentifiers: [String],
        pendingFingerprints: [String: String],
        leadTimeMinutes: Int
    ) -> MeetingReminderPlan {
        let desired = Set(selected.map { meetingIdentifierPrefix + $0.id })
        let pending = Set(pendingIdentifiers)

        let toSchedule = selected.filter { candidate in
            let identifier = meetingIdentifierPrefix + candidate.id
            guard pending.contains(identifier) else { return true }
            return pendingFingerprints[identifier]
                != reminderFingerprint(for: candidate, leadTimeMinutes: leadTimeMinutes)
        }

        return MeetingReminderPlan(
            staleIdentifiers: staleMeetingIdentifiers(pending: pendingIdentifiers, desired: desired),
            toSchedule: toSchedule
        )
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
    ///
    /// - Parameter withinHours: Dönen (panelde LİSTELENEN) toplantıların
    ///   penceresi. Hatırlatma ufkundan ayrı: panel yakın toplantıları
    ///   göstermeye devam ediyor.
    /// - Parameter reminderHorizonHours: Hatırlatma planlanan pencere.
    @discardableResult
    public func syncMeetingTriggers(
        using calendar: CalendarTriggerService = .shared,
        leadTimeMinutes: Int = 2,
        withinHours: Int = 12,
        reminderHorizonHours: Int = NotificationManager.reminderHorizonHours
    ) async -> [MeetingCandidate] {

        guard await authorizationStatus() != .denied else { return [] }
        guard await calendar.requestAccess() else { return [] }

        let now = Date()
        let scanned = await calendar.upcomingMeetings(
            withinHours: max(withinHours, reminderHorizonHours)
        )
        let selected = Self.meetingsToRemind(
            from: scanned,
            leadTimeMinutes: leadTimeMinutes,
            horizonHours: reminderHorizonHours,
            limit: Self.maxPendingMeetingReminders,
            now: now
        )

        // Bekleyen isteklerden yalnızca kimlik ve içerik özeti çıkarılıyor;
        // `UNNotificationRequest` nesneleri bu satırın dışına taşınmıyor.
        let pendingSummary: [(identifier: String, fingerprint: String?)] =
            await center.pendingNotificationRequests().map { request in
                (
                    identifier: request.identifier,
                    fingerprint: request.content.userInfo[PayloadKey.fingerprint] as? String
                )
            }
        var pendingFingerprints: [String: String] = [:]
        for entry in pendingSummary {
            if let fingerprint = entry.fingerprint {
                pendingFingerprints[entry.identifier] = fingerprint
            }
        }

        let plan = Self.planMeetingReminders(
            selected: selected,
            pendingIdentifiers: pendingSummary.map { $0.identifier },
            pendingFingerprints: pendingFingerprints,
            leadTimeMinutes: leadTimeMinutes
        )

        // 1) Artık geçerli olmayan planlı bildirimleri temizle: takvimden
        //    silinenler ve tavanın dışına düşen uzak toplantılar.
        //    Erteleme bildirimleri bu süzgecin dışında: kullanıcı "5 dk Ertele"
        //    dediği an Dashboard bu senkronu yeniden koşturuyor.
        if !plan.staleIdentifiers.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: plan.staleIdentifiers)
        }

        // 2) Eksik ya da içeriği değişmiş olanları planla.
        for candidate in plan.toSchedule {
            await scheduleMeetingReminder(for: candidate, leadTimeMinutes: leadTimeMinutes)
        }

        return Self.meetingsForDisplay(scanned, withinHours: withinHours, now: now)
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
            PayloadKey.template: SummaryTemplate.meetingNotes.rawValue,
            PayloadKey.fingerprint: Self.reminderFingerprint(
                for: candidate,
                leadTimeMinutes: leadTimeMinutes
            )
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
