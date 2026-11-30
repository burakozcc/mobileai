//
//  QuotaRenewalTests.swift
//  AuraVoiceTests
//
//  Aylık kota yenilemesi, kurulum sırası ve kayıt aşımı toleransı.
//

import Testing
import Foundation
@testable import AuraVoice

private func utcCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private func day(_ year: Int, _ month: Int, _ dayOfMonth: Int) -> Date {
    utcCalendar().date(from: DateComponents(year: year, month: month, day: dayOfMonth))!
}

// MARK: - Dönem hesabı

@Suite("Dönem hesabı")
struct QuotaPeriodTests {

    private let calendar = utcCalendar()

    @Test("Dönem içindeyken başlangıç değişmez")
    func staysWithinPeriod() {
        let anchor = day(2026, 3, 10)
        let start = QuotaManager.currentPeriodStart(anchor: anchor, now: day(2026, 3, 28), calendar: calendar)
        #expect(start == anchor)
    }

    @Test("Bir ay geçince sınır ilerler")
    func advancesOneMonth() {
        let anchor = day(2026, 3, 10)
        let start = QuotaManager.currentPeriodStart(anchor: anchor, now: day(2026, 4, 12), calendar: calendar)
        #expect(start == day(2026, 4, 10))
    }

    @Test("Uzun süre uykuda kalan kullanıcı biriktiremez")
    func dormantUserGetsOnePeriod() {
        // Beş ay sonra dönen kullanıcı beş dönemlik bakiye almamalı; sınır
        // doğrudan bugüne en yakın aya taşınıyor.
        let anchor = day(2026, 1, 15)
        let start = QuotaManager.currentPeriodStart(anchor: anchor, now: day(2026, 6, 20), calendar: calendar)
        #expect(start == day(2026, 6, 15))
    }

    @Test("Saat geriye alınsa da dönem geri gitmez")
    func clockRollbackDoesNotRewind() {
        let anchor = day(2026, 5, 1)
        let start = QuotaManager.currentPeriodStart(anchor: anchor, now: day(2026, 2, 1), calendar: calendar)
        #expect(start == anchor)
    }

    @Test("Kısa aylarda sınır kaybolmaz")
    func handlesShortMonths() {
        // 31 Ocak + 1 ay = 28 Şubat; takvim bunu kendi çözüyor, biz sonucun
        // geçerli ve ileri olduğunu doğruluyoruz.
        let anchor = day(2026, 1, 31)
        let start = QuotaManager.currentPeriodStart(anchor: anchor, now: day(2026, 3, 15), calendar: calendar)
        #expect(start > anchor)
        #expect(start <= day(2026, 3, 15))
    }
}

// MARK: - Aylık yenileme

@Suite("Aylık yenileme", .serialized)
struct QuotaRenewalTests {

    /// İki havuza da aynı değeri koyar: bu paketin konusu YENİLEME, havuz
    /// ayrımı değil. Ayrımı sınayan testler `lanesRenewIndependently`.
    private func makeManager(
        seconds: Double,
        periodStart: Date,
        planMinutes: Double = 30
    ) -> (QuotaManager, InMemoryQuotaStorage) {
        let storage = InMemoryQuotaStorage(
            initialSeconds: seconds,
            bootstrapped: true,
            periodStart: periodStart,
            planMinutes: planMinutes
        )
        return (QuotaManager(storage: storage, calendar: utcCalendar()), storage)
    }

    @Test("Ay dolunca bakiye plan dakikasına döner")
    func renewsAfterOneMonth() {
        let (quota, _) = makeManager(seconds: 0, periodStart: day(2026, 3, 10))
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 4, 11)) == 30)
    }

    @Test("Yenileme İKİ havuzu birden doldurur")
    func lanesRenewIndependently() {
        // Dönem ortak, değerler ayrı. Yenileme tek havuzu doldursaydı öteki
        // sonsuza kadar boş kalırdı ve bunu başka hiçbir test yakalamazdı.
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 0,
            onlineSeconds: 0,
            bootstrapped: true,
            periodStart: day(2026, 3, 10),
            offlinePlanMinutes: 3_000,
            onlinePlanMinutes: 1_200
        )
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())

        #expect(quota.getRemainingMinutes(.offline, now: day(2026, 4, 11)) == 3_000)
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 4, 11)) == 1_200)
    }

    @Test("Dönem içinde bakiye korunur")
    func doesNotRenewEarly() {
        let (quota, _) = makeManager(seconds: 300, periodStart: day(2026, 3, 10))
        #expect(quota.getRemainingSeconds(.online, now: day(2026, 3, 25)) == 300)
    }

    @Test("Yenileme bakiyeyi artırmaz, eşitler")
    func renewalResetsRatherThanAdds() {
        // Kalan 20 dakikası olan kullanıcı yeni ayda 50 değil 30 dakika görür.
        let (quota, _) = makeManager(seconds: 20 * 60, periodStart: day(2026, 3, 10))
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 4, 15)) == 30)
    }

    @Test("Pro planında yenileme plan dakikasını kullanır")
    func renewalUsesPlanMinutes() {
        let (quota, _) = makeManager(seconds: 0, periodStart: day(2026, 3, 10), planMinutes: 1_200)
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 4, 11)) == 1_200)
    }

    @Test("Yenileme sonrası aynı dönemde tekrar yenilenmez")
    func renewalIsIdempotentWithinNewPeriod() {
        let (quota, _) = makeManager(seconds: 0, periodStart: day(2026, 3, 10))
        let now = day(2026, 4, 11)

        #expect(quota.getRemainingMinutes(.online, now: now) == 30)
        try? quota.deductUsage(durationSeconds: 600, lane: .online, now: now)
        // Aynı dönemde tekrar okumak harcanan dakikayı geri getirmemeli.
        #expect(quota.getRemainingMinutes(.online, now: now) == 20)
    }

    @Test("Bakiye yazılamazsa dönem ilerlemez")
    func failedWriteKeepsPeriod() {
        // Dönem ilerleyip bakiye yazılamasaydı kullanıcı o ayı tamamen
        // kaybederdi; sıra bilinçli olarak bakiye-önce.
        let storage = FailingQuotaStorage(periodStart: day(2026, 3, 10), planMinutes: 30)
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())

        _ = quota.getRemainingSeconds(.online, now: day(2026, 4, 11))
        #expect(storage.readPeriodStart() == day(2026, 3, 10))
    }

    @Test("Sonraki yenileme tarihi bir ay ileride")
    func nextRenewalDateIsOneMonthOut() {
        let (quota, _) = makeManager(seconds: 300, periodStart: day(2026, 3, 10))
        #expect(quota.nextRenewalDate(now: day(2026, 3, 20)) == day(2026, 4, 10))
    }

    @Test("Plan değişimi bakiyeyi ve dönemi birlikte yazar")
    func setPlanWritesBoth() {
        // GÜNCELLENDİ: eskiden burada fark bekleniyordu (2970 / 1170). Satın
        // alma (`startsNewPeriod: true`, varsayılan) yeni bir fatura dönemi
        // başlatıyor ve kullanıcı o dönemin tamamını ödüyor; bakiye yeni
        // planın TAM değeri olmalı. Fark kuralı yalnız geri yükleme için
        // (`KotaPlanChangeTests.restoreKeepsPeriod`).
        let (quota, storage) = makeManager(seconds: 0, periodStart: day(2026, 3, 10))

        #expect(quota.setPlan(offlineMinutes: 3_000, onlineMinutes: 1_200, now: day(2026, 3, 20)))
        #expect(quota.getRemainingMinutes(.offline, now: day(2026, 3, 21)) == 3_000)
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 3, 21)) == 1_200)
        #expect(quota.planMonthlyMinutes(.offline) == 3_000)
        #expect(quota.planMonthlyMinutes(.online) == 1_200)
        #expect(storage.readPeriodStart() == day(2026, 3, 20))
    }
}

// MARK: - Saat dilimi kayması

private func zonedCalendar(_ identifier: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: identifier)!
    return calendar
}

/// 2026'da UTC saatiyle bir an — beklenen değerler elle yazılabilsin diye.
private func utcMoment(_ month: Int, _ dayOfMonth: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    utcCalendar().date(from: DateComponents(year: 2026, month: month, day: dayOfMonth, hour: hour, minute: minute))!
}

@Suite("Saat dilimi değişiminde yenileme", .serialized)
struct QuotaTimeZoneShiftTests {

    /// Çıpa: 15 Mart 2026 07:00 UTC = İstanbul 10:00 = Londra 07:00 (GMT;
    /// İngiltere yaz saatine 29 Mart'ta geçiyor).
    private let anchor = utcMoment(3, 15, 7)

    private func makeQuota(
        seconds: Double,
        periodStart: Date,
        readerZone: String
    ) -> (QuotaManager, InMemoryQuotaStorage) {
        let storage = InMemoryQuotaStorage(
            offlineSeconds: seconds,
            onlineSeconds: seconds,
            bootstrapped: true,
            periodStart: periodStart,
            offlinePlanMinutes: 20,
            onlinePlanMinutes: 10,
            periodAnchor: anchor
        )
        return (QuotaManager(storage: storage, calendar: zonedCalendar(readerZone)), storage)
    }

    @Test("Senaryonun ızgaraları gerçekten bir saat kayık")
    func scenarioGridsDiffer() {
        // Testlerin dayandığı varsayım: aynı çıpadan İstanbul takvimiyle
        // 07:00 UTC, Londra takvimiyle (yaz saati) 06:00 UTC çıkıyor.
        let istanbul = zonedCalendar("Europe/Istanbul")
        let london = zonedCalendar("Europe/London")
        #expect(istanbul.date(byAdding: .month, value: 1, to: anchor) == utcMoment(4, 15, 7))
        #expect(london.date(byAdding: .month, value: 1, to: anchor) == utcMoment(4, 15, 6))
    }

    @Test("İstanbul'da yazılan dönem Londra'da okununca ay dolunca dolum yapılıyor")
    func shiftedStartStillRenews() {
        // Eskiden: dönem başı (07:00) Londra ızgarasında (06:00) değil →
        // "yarım yazma" dalı → dolumsuz onarım → kullanıcı Mayıs dolumunu
        // kaybediyordu.
        let (quota, storage) = makeQuota(
            seconds: 0,
            periodStart: utcMoment(4, 15, 7),
            readerZone: "Europe/London"
        )
        let now = utcMoment(5, 16, 12)

        #expect(quota.getRemainingMinutes(.offline, now: now) == 20)
        #expect(quota.getRemainingMinutes(.online, now: now) == 10)
        // Dönem başı okuyan (Londra) ızgarasının Mayıs sınırına taşındı.
        #expect(storage.readPeriodStart() == utcMoment(5, 15, 6))
    }

    @Test("Kayma sınır geçmeden erken dolum vermiyor")
    func shiftedStartDoesNotRefillEarly() {
        let (quota, storage) = makeQuota(
            seconds: 0,
            periodStart: utcMoment(4, 15, 7),
            readerZone: "Europe/London"
        )
        let now = utcMoment(5, 1, 12)

        #expect(quota.getRemainingSeconds(.offline, now: now) == 0)
        #expect(quota.getRemainingSeconds(.online, now: now) == 0)
        // Bakiyeye dokunulmadan okuyan ızgaraya oturtuldu.
        #expect(storage.readPeriodStart() == utcMoment(4, 15, 6))
        #expect(quota.nextRenewalDate(now: now) == utcMoment(5, 15, 6))
    }

    @Test("Okuyan ızgaranın sınırı daha geçse aynı dönem iki kez dolmuyor")
    func readerBoundaryLaterDoesNotDoubleRefill() {
        // Londra'da 06:00 UTC'de yenilenmiş (300 sn kalmış), İstanbul'da
        // okunuyor: İstanbul ızgarasının Nisan sınırı 07:00 UTC. O sınır
        // geldiğinde ikinci bir Nisan dolumu OLMAMALI.
        let (quota, storage) = makeQuota(
            seconds: 300,
            periodStart: utcMoment(4, 15, 6),
            readerZone: "Europe/Istanbul"
        )
        let halfPastSix = utcMoment(4, 15, 6, 30)

        #expect(quota.getRemainingSeconds(.offline, now: halfPastSix) == 300)
        #expect(storage.readPeriodStart() == utcMoment(4, 15, 7))
        // Gösterilen yenileme, dolumun GERÇEKTEN olacağı an: 07:00 değil Mayıs.
        #expect(quota.nextRenewalDate(now: halfPastSix) == utcMoment(5, 15, 7))

        #expect(quota.getRemainingSeconds(.offline, now: utcMoment(4, 15, 8)) == 300)
        #expect(quota.getRemainingMinutes(.offline, now: utcMoment(5, 15, 8)) == 20)
    }

    @Test("Yakın sınır yalnız tolerans içinde aranıyor")
    func nearbyBoundaryRespectsTolerance() {
        let calendar = utcCalendar()
        let anchor = day(2026, 3, 10)

        #expect(QuotaManager.nearbyBoundary(
            anchor: anchor, to: day(2026, 4, 10).addingTimeInterval(3_600), calendar: calendar
        ) == day(2026, 4, 10))
        #expect(QuotaManager.nearbyBoundary(
            anchor: anchor, to: day(2026, 4, 9), calendar: calendar
        ) == day(2026, 4, 10))
        // Dört gün uzak: kayma değil, yarım kalmış yazma.
        #expect(QuotaManager.nearbyBoundary(anchor: anchor, to: day(2026, 4, 14), calendar: calendar) == nil)
        // Çıpadan önce: çıpa her takvimde aynı an, kayma olamaz.
        #expect(QuotaManager.nearbyBoundary(anchor: anchor, to: day(2026, 3, 9), calendar: calendar) == nil)
    }

    @Test("Izgaradan uzak dönem başı hâlâ yarım yazma: dolumsuz onarılıyor")
    func farOffGridStartIsStillRepairedWithoutRefill() {
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 0,
            onlineSeconds: 0,
            bootstrapped: true,
            periodStart: day(2026, 3, 25),
            offlinePlanMinutes: 20,
            onlinePlanMinutes: 10,
            periodAnchor: day(2026, 3, 10)
        )
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())
        let now = day(2026, 4, 20)

        #expect(quota.getRemainingSeconds(.offline, now: now) == 0)
        #expect(quota.getRemainingSeconds(.online, now: now) == 0)
        #expect(storage.readPeriodStart() == day(2026, 4, 10))
    }
}

// MARK: - Kurulum sırası

@Suite("Kota kurulumu")
struct QuotaBootstrapOrderTests {

    @Test("İlk açılışta ücretsiz dakika ve dönem yazılır")
    func bootstrapGrantsAndStartsPeriod() {
        let storage = InMemoryQuotaStorage()
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())

        #expect(quota.getRemainingMinutes(.offline, now: day(2026, 3, 10)) == QuotaManager.freeOfflineMinutes)
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 3, 10)) == QuotaManager.freeOnlineMinutes)
        #expect(storage.readPeriodStart() == day(2026, 3, 10))
        #expect(storage.isBootstrapped())
    }

    @Test("Bakiye yazılamazsa kurulum tamamlandı sayılmaz")
    func failedGrantIsRetriable() {
        // Eski sıra (önce bayrak, sonra bakiye) yüzünden Keychain yazımı
        // başarısız olan bir cihazda hediye bir daha ASLA verilmiyordu.
        let storage = FailingQuotaStorage()
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())

        _ = quota.getRemainingSeconds(.online, now: day(2026, 3, 10))
        #expect(!storage.isBootstrapped())

        storage.writesFail = false
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 3, 10)) == QuotaManager.freeOnlineMinutes)
        #expect(storage.isBootstrapped())
    }
}

// MARK: - Aşım toleransı

@Suite("Kayıt aşımı toleransı")
struct ProcessingOverrunTests {

    private func makeRouter(seconds: Double) -> (ProcessingRouter, QuotaManager) {
        let quota = QuotaManager(storage: InMemoryQuotaStorage(initialSeconds: seconds, bootstrapped: true))
        let router = ProcessingRouter(
            offlineEngine: OverrunStubEngine(),
            onlineEngine: OverrunStubEngine(),
            quotaManager: quota
        )
        return (router, quota)
    }

    private func request(_ duration: Double) -> ProcessingRequest {
        ProcessingRequest(
            audioFileURL: URL(fileURLWithPath: "/tmp/aura-overrun-test.wav"),
            durationSeconds: duration,
            mode: .offlineZeroCloud,
            summaryTemplate: .meetingNotes
        )
    }

    @Test("Otomatik durdurmadaki milisaniyelik aşım kaydı çöpe atmaz")
    func slightOverrunStillProcesses() async throws {
        // Kota 600 sn; kaydı 600'de kapatıyoruz ama dosyaya 600.4 sn yazılmış.
        // Eskiden bu fark 45 dakikalık toplantıyı "yetersiz kota" ile siliyordu.
        let (router, quota) = makeRouter(seconds: 600)

        let result = try await router.execute(request: request(600.4))

        // Sahip olmadığı dakika harcanmıyor: bakiye tam sıfırlanıyor.
        #expect(quota.getRemainingSeconds(.offline) == 0)
        #expect(result.usedMinutes == 10)
    }

    @Test("Gerçek yetersizlik hâlâ reddediliyor")
    func realShortfallStillRejected() async {
        let (router, quota) = makeRouter(seconds: 60)

        await #expect(throws: AuraError.self) {
            _ = try await router.execute(request: request(600))
        }
        #expect(quota.getRemainingSeconds(.offline) == 60)
    }

    @Test("Tolerans içinde kalan kayıt bakiyeyi eksiye düşürmez")
    func billingNeverGoesNegative() async throws {
        let (router, quota) = makeRouter(seconds: 100)
        _ = try await router.execute(request: request(101.5))
        #expect(quota.getRemainingSeconds(.offline) == 0)
    }
}

// MARK: - Test yardımcıları

/// Yazma işlemleri başarısız olan depo — Keychain'in reddettiği durumu taklit eder.
private final class FailingQuotaStorage: QuotaStorage, @unchecked Sendable {

    private let lock = NSLock()
    private var balances: [QuotaLane: Double] = [:]
    private var bootstrapped = false
    private var periodStart: Date?
    private var plans: [QuotaLane: Double] = [:]
    private var consumed: [QuotaLane: Double] = [:]
    private var syncedConsumed: [QuotaLane: Double] = [:]
    private var topUps: [QuotaLane: Double] = [:]
    private var periodAnchor: Date?
    private var failing = true

    var writesFail: Bool {
        get { lock.lock(); defer { lock.unlock() }; return failing }
        set { lock.lock(); defer { lock.unlock() }; failing = newValue }
    }

    init(periodStart: Date? = nil, planMinutes: Double? = nil) {
        self.periodStart = periodStart
        if let planMinutes {
            plans = [.offline: planMinutes, .online: planMinutes]
        }
    }

    func readBalanceSeconds(_ lane: QuotaLane) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return balances[lane]
    }

    @discardableResult
    func writeBalanceSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !failing else { return false }
        balances[lane] = max(0, seconds)
        return true
    }

    func isBootstrapped() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return bootstrapped
    }

    @discardableResult
    func markBootstrapped() -> Bool {
        lock.lock(); defer { lock.unlock() }
        bootstrapped = true
        return true
    }

    func readPeriodStart() -> Date? {
        lock.lock(); defer { lock.unlock() }
        return periodStart
    }

    @discardableResult
    func writePeriodStart(_ date: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !failing else { return false }
        periodStart = date
        return true
    }

    func readPlanMinutes(_ lane: QuotaLane) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return plans[lane]
    }

    @discardableResult
    func writePlanMinutes(_ minutes: Double, lane: QuotaLane) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !failing else { return false }
        plans[lane] = minutes
        return true
    }

    func readConsumedSeconds(_ lane: QuotaLane) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return consumed[lane]
    }

    @discardableResult
    func writeConsumedSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !failing else { return false }
        consumed[lane] = seconds
        return true
    }

    func readSyncedConsumedSeconds(_ lane: QuotaLane) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return syncedConsumed[lane]
    }

    @discardableResult
    func writeSyncedConsumedSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !failing else { return false }
        syncedConsumed[lane] = seconds
        return true
    }

    func readTopUpSeconds(_ lane: QuotaLane) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return topUps[lane]
    }

    @discardableResult
    func writeTopUpSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !failing else { return false }
        topUps[lane] = max(0, seconds)
        return true
    }

    func readPeriodAnchor() -> Date? {
        lock.lock(); defer { lock.unlock() }
        return periodAnchor
    }

    @discardableResult
    func writePeriodAnchor(_ date: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !failing else { return false }
        periodAnchor = date
        return true
    }
}

private struct OverrunStubEngine: ProcessingEngineProtocol {

    var isConfigured: Bool { true }

    func process(request: ProcessingRequest) async throws -> ProcessingResult {
        ProcessingResult(
            rawTranscript: "test",
            summaryMarkdown: "### Test\n- madde",
            detectedLanguage: "tr",
            usedMinutes: 0,
            processingTimeSeconds: 0
        )
    }
}

// MARK: - Faturalandırma birimi

@Suite("Faturalandırma artışı")
struct BillingIncrementTests {

    @Test("55 saniyelik kayıt tam 1 dakika düşüyor")
    func fiftyFiveSecondsBecomesOneMinute() {
        // Kullanıcının verdiği örnek: 6 saniyelik artışla 55 → 60.
        #expect(ProcessingRouter.billableSeconds(for: 55, available: 3_600) == 60)
    }

    @Test("Tam artış katları yukarı yuvarlanmıyor")
    func exactIncrementsAreNotInflated() {
        #expect(ProcessingRouter.billableSeconds(for: 60, available: 3_600) == 60)
        #expect(ProcessingRouter.billableSeconds(for: 300, available: 3_600) == 300)
    }

    @Test("Bir saniyelik aşım tam artışa çıkıyor")
    func oneSecondOverRoundsUp() {
        #expect(ProcessingRouter.billableSeconds(for: 61, available: 3_600) == 66)
    }

    @Test("Çok kısa kayıt bir artış kadar")
    func veryShortRecordingCostsOneIncrement() {
        #expect(ProcessingRouter.billableSeconds(for: 2, available: 3_600) == 6)
    }

    @Test("Bakiyeyi asla aşmıyor")
    func neverExceedsBalance() {
        // Yukarı yuvarlama, sahip olunmayan dakikayı harcatmamalı.
        #expect(ProcessingRouter.billableSeconds(for: 55, available: 50) == 50)
    }

    @Test("Sıfır süre ücretsiz")
    func zeroDurationIsFree() {
        #expect(ProcessingRouter.billableSeconds(for: 0, available: 3_600) == 0)
    }
}
