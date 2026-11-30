//
//  PaywallTests.swift
//  AuraVoiceTests
//
//  Abonelik kataloğu ve satın alma sonuçlarının kotaya yansıması.
//

import Testing
import Foundation
@testable import AuraVoice

// MARK: - Sahte sağlayıcı

private struct StubProvider: SubscriptionProvider {

    let plans: [SubscriptionPlan]
    let active: String?
    let purchaseResult: PurchaseOutcome
    let restoreResult: PurchaseOutcome

    init(
        plans: [SubscriptionPlan] = [],
        active: String? = nil,
        purchaseResult: PurchaseOutcome = .cancelled,
        restoreResult: PurchaseOutcome = .nothingToRestore
    ) {
        self.plans = plans
        self.active = active
        self.purchaseResult = purchaseResult
        self.restoreResult = restoreResult
    }

    func loadPlans() async -> [SubscriptionPlan] { plans }
    func activePlanID() async -> String? { active }
    func purchase(planID: String) async -> PurchaseOutcome { purchaseResult }
    func restorePurchases() async -> PurchaseOutcome { restoreResult }
}

private func makeQuota(seconds: Double = 0) -> QuotaManager {
    QuotaManager(storage: InMemoryQuotaStorage(initialSeconds: seconds, bootstrapped: true))
}

// MARK: - Katalog

@Suite("Abonelik kataloğu")
struct SubscriptionCatalogTests {

    @Test("İki plan sunuluyor ve Pro öneriliyor")
    func offersTwoPlans() async {
        let plans = await LocalSubscriptionProvider().loadPlans()

        #expect(plans.count == 2)
        #expect(plans.first?.id == LocalSubscriptionProvider.freePlanID)
        #expect(plans.last?.isRecommended == true)
    }

    @Test("Ücretsiz plan satın alınamaz")
    func freePlanIsNotPurchasable() async {
        let plans = await LocalSubscriptionProvider().loadPlans()
        let free = plans.first { $0.id == LocalSubscriptionProvider.freePlanID }

        #expect(free?.isPurchasable == false)
        #expect(free?.offlineMinutes == QuotaManager.freeOfflineMinutes)
        #expect(free?.onlineMinutes == QuotaManager.freeOnlineMinutes)
    }

    @Test("Pro her havuzda ücretsizden fazlasını veriyor")
    func proExceedsFreeInBothLanes() async {
        // Tek havuzluyken "daha fazla dakika" tek bir karşılaştırmaydı. İki
        // havuzda, birini artırıp ötekini unutan bir plan tanımı sessizce
        // düşüş olurdu.
        let plans = await LocalSubscriptionProvider().loadPlans()
        guard let free = plans.first, let pro = plans.last else {
            Issue.record("Katalog iki plan döndürmeliydi")
            return
        }
        #expect(pro.offlineMinutes > free.offlineMinutes)
        #expect(pro.onlineMinutes > free.onlineMinutes)
    }

    @Test("Plan metinleri havuz sayılarını gerçekten yazıyor", arguments: [0, 1])
    func planTextsCarryLaneNumbers(index: Int) async {
        // Sayılar metne gömülü DEĞİL, yerleştiriliyor. Bu test o bağın
        // koptuğunu yakalar: gömülü bir metin plan değiştiğinde sessizce
        // yanlış rakam gösterirdi.
        let plan = (await LocalSubscriptionProvider().loadPlans())[index]
        let offlineText = plan.features.first(where: { $0.id == "offline" })?.text ?? ""
        let onlineText = plan.features.first(where: { $0.id == "cloud" })?.text ?? ""

        #expect(offlineText.contains("\(Int(plan.offlineMinutes))"))
        #expect(onlineText.contains("\(Int(plan.onlineMinutes))"))
    }

    @Test("Kullanım bilgisi ücretsiz planda gösteriliyor")
    func usageAppearsOnFreePlan() async {
        let plans = await LocalSubscriptionProvider(usedMinutes: 18).loadPlans()
        let detail = plans.first?.features.first(where: { $0.id == "cloud" })?.detail

        #expect(detail?.contains("18") == true)
    }

    @Test("Kullanım satırı oran değil, toplam")
    func usageIsReportedAsPlainTotal() async {
        // Eskiden burada "45/30 dk" gibi bir ORAN yazıyordu ve kullanım plan
        // sınırına KIRPILIYORDU, yoksa payda paydanın üstüne çıkıyordu.
        //
        // Havuzlar ayrılınca o oranın paydası anlamını yitirdi: tek bir plan
        // sayısı yok, iki tane var. Satır artık kırpma gerektirmeyen düz bir
        // toplam — 45 dakika işlemiş bir kullanıcıya 45 yazmak doğru ve
        // yanıltıcı değil, çünkü ortada karşılaştırılacak bir payda yok.
        let plans = await LocalSubscriptionProvider(usedMinutes: 45).loadPlans()
        let detail = plans.first?.features.first(where: { $0.id == "cloud" })?.detail

        #expect(detail?.contains("45") == true)
        // Kırpma yok: plan sayıları paydaya dönmüyor.
        #expect(detail?.contains("/") == false)
    }

    @Test("Zero-Cloud maddesi her iki planda da var")
    func zeroCloudInBothPlans() async {
        let plans = await LocalSubscriptionProvider().loadPlans()
        for plan in plans {
            let offline = plan.features.first { $0.id == "offline" }
            #expect(offline?.isIncluded == true)
        }
    }

    @Test("Satın alma bağlanmadan sahte başarı dönmüyor")
    func purchaseIsHonestlyUnavailable() async {
        let outcome = await LocalSubscriptionProvider().purchase(planID: LocalSubscriptionProvider.proPlanID)

        guard case .unavailable(let reason) = outcome else {
            Issue.record("Sağlayıcı hazır değilken satın alma başarılı dönemez: \(outcome)")
            return
        }
        #expect(!reason.isEmpty)
    }
}

// MARK: - ViewModel

@MainActor
@Suite("Paywall akışı", .serialized)
struct PaywallViewModelTests {

    @Test("Planlar yükleniyor")
    func loadsPlans() async {
        let plans = await LocalSubscriptionProvider().loadPlans()
        let viewModel = PaywallViewModel(
            provider: StubProvider(plans: plans, active: LocalSubscriptionProvider.freePlanID),
            quotaManager: makeQuota()
        )

        await viewModel.load()

        #expect(viewModel.plans.count == 2)
        #expect(viewModel.activePlanID == LocalSubscriptionProvider.freePlanID)
        #expect(!viewModel.isLoading)
    }

    @Test("Satın alma iki planın farkını her havuza ekliyor")
    func purchaseAddsPlanDifference() async {
        let quota = makeQuota(seconds: 0)
        let plans = await LocalSubscriptionProvider().loadPlans()
        let viewModel = PaywallViewModel(
            provider: StubProvider(
                plans: plans,
                purchaseResult: .purchased(
                    planID: "aura.pro.monthly",
                    offlineMinutes: 3_000,
                    onlineMinutes: 1_200
                )
            ),
            quotaManager: quota
        )

        await viewModel.load()
        await viewModel.purchase(plans[1])

        // Plan yazılmamış depo ücretsiz plan (20 / 10 dk) sayılıyor ve bakiye
        // sıfır: ücretsiz dakikanın tamamı bu dönem harcanmış. Yeni planda da
        // harcanmış sayılıyor → 3000 − 20 ve 1200 − 10.
        #expect(quota.getRemainingMinutes(.offline) == 2_980)
        #expect(quota.getRemainingMinutes(.online) == 1_190)
        #expect(viewModel.activePlanID == "aura.pro.monthly")
        #expect(viewModel.message != nil)
    }

    @Test("İptal edilen satın alma kotaya dokunmuyor")
    func cancelledPurchaseLeavesQuota() async {
        let quota = makeQuota(seconds: 600)
        let plans = await LocalSubscriptionProvider().loadPlans()
        let viewModel = PaywallViewModel(
            provider: StubProvider(plans: plans, purchaseResult: .cancelled),
            quotaManager: quota
        )

        await viewModel.load()
        await viewModel.purchase(plans[1])

        #expect(quota.getRemainingMinutes(.offline) == 10)
        #expect(quota.getRemainingMinutes(.online) == 10)
        // İptal kullanıcının kendi kararı; uyarı göstermek gürültü olurdu.
        #expect(viewModel.message == nil)
    }

    @Test("Kullanılamıyorsa sebep kullanıcıya iletiliyor")
    func unavailableSurfacesReason() async {
        let quota = makeQuota()
        let plans = await LocalSubscriptionProvider().loadPlans()
        let viewModel = PaywallViewModel(
            provider: StubProvider(plans: plans, purchaseResult: .unavailable(reason: "Mağaza yanıt vermedi")),
            quotaManager: quota
        )

        await viewModel.load()
        await viewModel.purchase(plans[1])

        #expect(viewModel.message == "Mağaza yanıt vermedi")
        #expect(quota.getRemainingMinutes(.online) == 0)
    }

    @Test("Geri yükleme yoksa kullanıcı bilgilendiriliyor")
    func nothingToRestore() async {
        let viewModel = PaywallViewModel(
            provider: StubProvider(restoreResult: .nothingToRestore),
            quotaManager: makeQuota()
        )

        await viewModel.restore()
        #expect(viewModel.message?.isEmpty == false)
    }

    @Test("Geri yükleme kotayı tanımlıyor")
    func restoreGrantsMinutes() async {
        let quota = makeQuota()
        let viewModel = PaywallViewModel(
            provider: StubProvider(restoreResult: .restored(
                planID: "aura.pro.monthly",
                offlineMinutes: 1_500,
                onlineMinutes: 600
            )),
            quotaManager: quota
        )

        await viewModel.restore()

        // Ücretsizden (20 / 10 dk) geri yüklenen plana geçiş: fark ekleniyor.
        #expect(quota.getRemainingMinutes(.offline) == 1_480)
        #expect(quota.getRemainingMinutes(.online) == 590)
        #expect(quota.planMonthlyMinutes(.offline) == 1_500)
        #expect(viewModel.activePlanID == "aura.pro.monthly")
    }

    @Test("İki kez geri yükleme bakiyeyi artırmaz")
    func repeatedRestoreDoesNotRefill() async throws {
        // Eskiden her geri yükleme iki havuzu tam plana dolduruyordu: dakikası
        // biten abone düğmeye basarak sınırsız dolum alabilirdi.
        let quota = makeQuota()
        let viewModel = PaywallViewModel(
            provider: StubProvider(restoreResult: .restored(
                planID: "aura.pro.monthly",
                offlineMinutes: 1_500,
                onlineMinutes: 600
            )),
            quotaManager: quota
        )

        await viewModel.restore()
        // 590 dakikanın 500'ü harcanıyor.
        try quota.deductUsage(durationSeconds: 30_000, lane: .online)
        #expect(quota.getRemainingMinutes(.online) == 90)

        await viewModel.restore()

        #expect(quota.getRemainingMinutes(.online) == 90)
        #expect(quota.getRemainingMinutes(.offline) == 1_480)
    }

    @Test("Aynı planı tekrar satın almak bakiyeyi yenilemez")
    func repeatedPurchaseDoesNotRefill() async throws {
        let quota = makeQuota()
        let plans = await LocalSubscriptionProvider().loadPlans()
        let viewModel = PaywallViewModel(
            provider: StubProvider(
                plans: plans,
                purchaseResult: .purchased(planID: "aura.pro.monthly", offlineMinutes: 3_000, onlineMinutes: 1_200)
            ),
            quotaManager: quota
        )

        await viewModel.purchase(plans[1])
        try quota.deductUsage(durationSeconds: 60_000, lane: .offline)
        #expect(quota.getRemainingMinutes(.offline) == 1_980)

        await viewModel.purchase(plans[1])
        #expect(quota.getRemainingMinutes(.offline) == 1_980)
    }
}

// MARK: - Plan değişimi (yönetici)

@Suite("Plan değişimi")
struct KotaPlanChangeTests {

    private func utc() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func day(_ month: Int, _ dayOfMonth: Int) -> Date {
        utc().date(from: DateComponents(year: 2026, month: month, day: dayOfMonth))!
    }

    @Test("Geri yükleme dönemi bugüne taşımıyor")
    func restoreKeepsPeriod() {
        let storage = InMemoryQuotaStorage(
            initialSeconds: 0, bootstrapped: true, periodStart: day(3, 10), planMinutes: 30
        )
        let quota = QuotaManager(storage: storage, calendar: utc())

        #expect(quota.setPlan(offlineMinutes: 60, onlineMinutes: 60, startsNewPeriod: false, now: day(3, 20)))

        #expect(storage.readPeriodStart() == day(3, 10))
        #expect(quota.nextRenewalDate(now: day(3, 20)) == day(4, 10))
        // Fark yine ekleniyor: 0 + (60 − 30) dk.
        #expect(quota.getRemainingMinutes(.online, now: day(3, 20)) == 30)
    }

    @Test("Ücretsize iniş farkı geri alıyor, sıfırın altına inmiyor")
    func downgradeSubtractsDifference() {
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 100 * 60, onlineSeconds: 5_000 * 60,
            bootstrapped: true, periodStart: day(3, 10),
            offlinePlanMinutes: 3_000, onlinePlanMinutes: 1_200
        )
        let quota = QuotaManager(storage: storage, calendar: utc())

        #expect(quota.setPlan(offlineMinutes: 20, onlineMinutes: 10, now: day(3, 20)))

        // 100 − 2980 → 0 (kırpılıyor); 5000 − 1190 = 3810
        #expect(quota.getRemainingMinutes(.offline, now: day(3, 20)) == 0)
        #expect(quota.getRemainingMinutes(.online, now: day(3, 20)) == 3_810)
    }

    @Test("Plan değişimi bilet dakikasına dokunmuyor")
    func planChangeKeepsTopUp() {
        let storage = InMemoryQuotaStorage(
            offlineSeconds: 0, onlineSeconds: 0,
            bootstrapped: true, periodStart: day(3, 10),
            offlinePlanMinutes: 20, onlinePlanMinutes: 10,
            onlineTopUpSeconds: 45 * 60
        )
        let quota = QuotaManager(storage: storage, calendar: utc())

        #expect(quota.setPlan(offlineMinutes: 20, onlineMinutes: 20, now: day(3, 20)))

        // Plan kovası 0 + 10 dk, ek kova 45 dk.
        #expect(quota.getRemainingMinutes(.online, now: day(3, 20)) == 55)
        #expect(quota.topUpSeconds(.online) == 2_700)
    }
}
