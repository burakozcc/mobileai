//
//  KotaKovaVeDonemTests.swift
//  AuraVoiceTests
//
//  Kota yöneticisinin dört düzeltmesi:
//
//  · Biletle gelen EK dakika ayrı kovada; yenileme ve senkron onu silmiyor.
//  · Sunucunun onayı GÖNDERİLEN sayaca kırpılıyor, şimdiki sayaca değil.
//  · Dönem sınırları çıpadan hesaplanıyor; ay sonu günü 28'e kaymıyor.
//  · Oku-değiştir-yaz kilit altında; eşzamanlı düşümler kaybolmuyor.
//
//  Beklenen değerler elle yazıldı; formül tekrar edilmiyor.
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

private func serverState(
    offlineBalance: Double = 1_200,
    offlineAccepted: Double = 0,
    onlineBalance: Double,
    onlineAccepted: Double = 0,
    periodStart: Date
) -> QuotaServerState {
    QuotaServerState(
        offline: QuotaLaneState(balanceSeconds: offlineBalance, acceptedConsumedSeconds: offlineAccepted, planMinutes: 20),
        online: QuotaLaneState(balanceSeconds: onlineBalance, acceptedConsumedSeconds: onlineAccepted, planMinutes: 10),
        periodStart: periodStart
    )
}

// MARK: - Ek kova

@Suite("Kota ek kovası")
struct KotaTopUpBucketTests {

    @Test("Aylık yenileme bilet dakikasını silmiyor")
    func renewalKeepsTopUp() {
        // 10 dakikalık bulut planında ayın sonuna doğru 45 dakikalık bilet
        // bozduruluyor. Eskiden yenileme bakiyeyi 10'a EŞİTLİYOR ve bilet
        // dakikası kayboluyordu.
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 0, onlineSeconds: 0,
            bootstrapped: true, periodStart: day(2026, 3, 10),
            offlinePlanMinutes: 20, onlinePlanMinutes: 10
        )
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())

        #expect(quota.addMinutes(45, lane: .online, now: day(2026, 4, 8)))
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 4, 8)) == 45)

        // Yenileme sonrası: plan kovası 10, ek kova 45.
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 4, 11)) == 55)
        #expect(quota.topUpSeconds(.online) == 2_700)
    }

    @Test("Düşüm önce plan kovasından yapılıyor")
    func deductionDrainsPlanBucketFirst() throws {
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 0, onlineSeconds: 600,
            bootstrapped: true,
            onlineTopUpSeconds: 1_200
        )
        let quota = QuotaManager(storage: storage)

        try quota.deductUsage(durationSeconds: 900, lane: .online)

        // 600'ün tamamı plandan, kalan 300 ek kovadan.
        #expect(storage.readBalanceSeconds(.online) == 0)
        #expect(quota.topUpSeconds(.online) == 900)
        #expect(quota.getRemainingSeconds(.online) == 900)
        #expect(quota.consumedTotalSeconds(.online) == 900)
    }

    @Test("İki kovanın toplamından fazlası reddediliyor")
    func deductionBeyondBothBucketsFails() {
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 0, onlineSeconds: 60,
            bootstrapped: true,
            onlineTopUpSeconds: 30
        )
        let quota = QuotaManager(storage: storage)

        #expect(throws: AuraError.insufficientQuota(requiredSeconds: 120, availableSeconds: 90, lane: .online)) {
            try quota.deductUsage(durationSeconds: 120, lane: .online)
        }
        #expect(quota.getRemainingSeconds(.online) == 90)
    }

    @Test("Sunucu senkronu bilet dakikasına dokunmuyor")
    func syncKeepsTopUp() {
        // Senkron isteğinde bozdurulan biletler yok; sunucunun bakiyesi
        // yalnızca plan kovası. Onu iki kovanın toplamı sayıp yazmak, ilk
        // senkronda bilet dakikasını silmek demekti.
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 1_200, onlineSeconds: 600,
            bootstrapped: true, periodStart: day(2026, 3, 10),
            offlinePlanMinutes: 20, onlinePlanMinutes: 10,
            onlineTopUpSeconds: 2_700
        )
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())
        let now = day(2026, 3, 12)

        #expect(quota.apply(serverState(onlineBalance: 300, periodStart: day(2026, 3, 10)), now: now))

        #expect(quota.getRemainingSeconds(.online, now: now) == 3_000)
        #expect(quota.topUpSeconds(.online) == 2_700)
    }
}

// MARK: - Onay kırpması

@Suite("Kota senkron onayı")
struct KotaAcceptedClampTests {

    @Test("Yanıt yoldayken yapılan harcama hatalı onayla kaybolmuyor")
    func inFlightUsageSurvivesOverAcceptance() throws {
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 1_200, onlineSeconds: 600,
            bootstrapped: true, periodStart: day(2026, 3, 10)
        )
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())
        let now = day(2026, 3, 12)

        // İstekte 120 saniye gönderildi.
        try quota.deductUsage(durationSeconds: 120, lane: .offline, now: now)
        let sent = QuotaReportedUsage(offlineConsumedSeconds: 120, onlineConsumedSeconds: 0)

        // Yanıt yoldayken 60 saniye daha harcandı.
        try quota.deductUsage(durationSeconds: 60, lane: .offline, now: now)

        // Hatalı sunucu gönderilenden çok büyük bir onay dönüyor.
        let state = serverState(
            offlineBalance: 1_080, offlineAccepted: 9_999,
            onlineBalance: 600, periodStart: day(2026, 3, 10)
        )
        #expect(quota.apply(state, reported: sent, now: now))

        // Onay 120'ye kırpılıyor: uçuştaki 60 saniye hem bakiyeden düşüyor
        // hem bir sonraki senkronda bildirilmek üzere bekliyor.
        #expect(quota.getRemainingSeconds(.offline, now: now) == 1_020)
        #expect(quota.unreportedSeconds(.offline) == 60)
    }

    @Test("Sunucu gönderilenden azını onaylarsa fark bildirilmemiş kalıyor")
    func partialAcceptanceKeepsRemainder() throws {
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 1_200, onlineSeconds: 600,
            bootstrapped: true, periodStart: day(2026, 3, 10)
        )
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())
        let now = day(2026, 3, 12)

        try quota.deductUsage(durationSeconds: 300, lane: .offline, now: now)
        let sent = QuotaReportedUsage(offlineConsumedSeconds: 300, onlineConsumedSeconds: 0)

        let state = serverState(
            offlineBalance: 1_000, offlineAccepted: 200,
            onlineBalance: 600, periodStart: day(2026, 3, 10)
        )
        #expect(quota.apply(state, reported: sent, now: now))

        // 1000 − (300 − 200)
        #expect(quota.getRemainingSeconds(.offline, now: now) == 900)
        #expect(quota.unreportedSeconds(.offline) == 100)
    }
}

// MARK: - Dönem çıpası

@Suite("Kota dönem çıpası")
struct KotaPeriodAnchorTests {

    private let calendar = utcCalendar()

    @Test("31 Ocak çıpası Mart'ta yine 31'ine dönüyor")
    func monthEndAnchorDoesNotDrift() {
        let anchor = day(2026, 1, 31)
        #expect(QuotaManager.currentPeriodStart(anchor: anchor, now: day(2026, 3, 1), calendar: calendar) == day(2026, 2, 28))
        #expect(QuotaManager.currentPeriodStart(anchor: anchor, now: day(2026, 3, 30), calendar: calendar) == day(2026, 2, 28))
        #expect(QuotaManager.currentPeriodStart(anchor: anchor, now: day(2026, 3, 31), calendar: calendar) == day(2026, 3, 31))
        #expect(QuotaManager.currentPeriodStart(anchor: anchor, now: day(2026, 5, 2), calendar: calendar) == day(2026, 4, 30))
        #expect(QuotaManager.currentPeriodStart(anchor: anchor, now: day(2026, 6, 1), calendar: calendar) == day(2026, 5, 31))
    }

    @Test("Sonraki sınır da çıpadan hesaplanıyor")
    func nextBoundaryUsesAnchor() {
        let anchor = day(2026, 1, 31)
        #expect(QuotaManager.nextPeriodStart(anchor: anchor, now: day(2026, 3, 1), calendar: calendar) == day(2026, 3, 31))
        #expect(QuotaManager.nextPeriodStart(anchor: anchor, now: day(2026, 1, 31), calendar: calendar) == day(2026, 2, 28))
    }

    @Test("Yenileme günü kısa aydan sonra 28'e kaymıyor")
    func renewalDayDoesNotDriftThroughManager() throws {
        // Eskiden dönem adım adım ilerliyordu: 31 Oca → 28 Şub → 28 Mar.
        // Kullanıcı 28 Mart'ta erken bir yenileme alıyor ve yenileme günü
        // kalıcı olarak 28'e iniyordu.
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 0, onlineSeconds: 0,
            bootstrapped: true, periodStart: day(2026, 1, 31),
            offlinePlanMinutes: 30, onlinePlanMinutes: 30
        )
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())

        // 1 Mart: Şubat sınırı geçti, plan kovası 30.
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 3, 1)) == 30)
        try quota.deductUsage(durationSeconds: 600, lane: .online, now: day(2026, 3, 1))

        // 29 Mart: yeni bir yenileme YOK, harcanan 10 dakika geri gelmiyor.
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 3, 29)) == 20)
        #expect(quota.nextRenewalDate(now: day(2026, 3, 29)) == day(2026, 3, 31))

        // 31 Mart: yenileme.
        #expect(quota.getRemainingMinutes(.online, now: day(2026, 3, 31)) == 30)
        #expect(storage.readPeriodStart() == day(2026, 3, 31))
    }

    @Test("Çıpa alanı olmayan eski kurulum dönem başını çıpa sayıyor")
    func legacyInstallAdoptsPeriodStartAsAnchor() {
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 0, onlineSeconds: 0,
            bootstrapped: true, periodStart: day(2026, 3, 10),
            offlinePlanMinutes: 30, onlinePlanMinutes: 30
        )
        let quota = QuotaManager(storage: storage, calendar: utcCalendar())

        #expect(quota.nextRenewalDate(now: day(2026, 3, 20)) == day(2026, 4, 10))
        #expect(storage.readPeriodAnchor() == day(2026, 3, 10))
    }
}

// MARK: - Eşzamanlılık

@Suite("Kota eşzamanlılığı")
struct KotaConcurrencyTests {

    @Test("Paralel düşümler birbirini ezmiyor")
    func parallelDeductionsAreNotLost() async {
        // Kilit yokken iki görev aynı bakiyeyi okuyup ikisi de "eksi bir"
        // yazınca bir düşüm kayboluyordu.
        let quota = QuotaManager(storage: InMemoryQuotaStorage(initialSeconds: 600, bootstrapped: true))

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<200 {
                group.addTask {
                    try? quota.deductUsage(durationSeconds: 1, lane: .offline)
                }
            }
        }

        #expect(quota.getRemainingSeconds(.offline) == 400)
        #expect(quota.consumedTotalSeconds(.offline) == 200)
        #expect(quota.getRemainingSeconds(.online) == 600)
    }

    @Test("Paralel bilet eklemeleri birbirini ezmiyor")
    func parallelTopUpsAreNotLost() async {
        let quota = QuotaManager(storage: InMemoryQuotaStorage(initialSeconds: 0, bootstrapped: true))

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    _ = quota.addMinutes(1, lane: .online)
                }
            }
        }

        #expect(quota.topUpSeconds(.online) == 6_000)
    }
}
