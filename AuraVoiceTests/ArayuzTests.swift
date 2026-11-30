//
//  ArayuzTests.swift
//  AuraVoiceTests
//
//  Arayüz katmanının görünümden AYRILABİLEN kuralları.
//
//  Görünümlerin kendisi (SwiftUI `body`) burada sınanmıyor — simülatörde
//  çizdirmeden doğrulanamıyor. Sınananlar, görünümün çizerken sorduğu saf
//  sorular: bu metin hangi büyük harfe dönüşür, VoiceOver ne duyar, toplantı
//  bölümü hangi durumda, indirme kapısı ne zaman açılır. Her test, denetimin
//  bulduğu belirli bir hatayı sabitliyor.
//

import Testing
import Foundation
import SwiftUI
import EventKit
import UserNotifications
@testable import AuraVoice

// MARK: - Büyük harf

@Suite("Arayüz: yerel ayarlı büyük harf")
struct ArayuzCapsTests {

    @Test("Türkçede i, noktalı büyük İ oluyor")
    func turkishKeepsTheDot() {
        // Düz `uppercased()` bunların hepsini noktasız 'I' ile üretiyordu:
        // SISTEM DURUMU, İZINLER, NIS, EKI.
        let turkish = Locale(identifier: "tr_TR")

        #expect(AuraFormat.caps("Sistem Durumu", locale: turkish) == "SİSTEM DURUMU")
        #expect(AuraFormat.caps("İzinler", locale: turkish) == "İZİNLER")
        #expect(AuraFormat.caps("Nis", locale: turkish) == "NİS")
        #expect(AuraFormat.caps("Eki", locale: turkish) == "EKİ")
    }

    @Test("Türkçe kuralı başka dillere sızmıyor")
    func otherLocalesKeepPlainI() {
        // Yerel ayarı sabit "tr" yapmak hatayı tersine çevirirdi: İngilizce
        // arayüzde "SETTİNGS".
        let english = Locale(identifier: "en_US")

        #expect(AuraFormat.caps("Settings", locale: english) == "SETTINGS")
        #expect(AuraFormat.caps("Permissions", locale: english) == "PERMISSIONS")
    }
}

// MARK: - Tipografi

@Suite("Arayüz: tipografi")
struct ArayuzTypographyTests {

    @Test("Metin jetonları metin stiline bağlı, sabit punto değil")
    func tokensScaleWithDynamicType() {
        // `.system(size:)` kullanıcının metin boyutu ayarıyla ölçeklenmiyor;
        // eski jetonların hepsi öyleydi ve uygulamanın hiçbir ekranı
        // büyümüyordu.
        #expect(AuraFont.bodyLarge != Font.system(size: 17, weight: .regular))
        #expect(AuraFont.bodySmall != Font.system(size: 15, weight: .regular))
        #expect(AuraFont.labelCaps != Font.system(size: 12, weight: .semibold))

        #expect(AuraFont.displayLarge == Font.system(.largeTitle, design: .default, weight: .bold))
        #expect(AuraFont.headlineMedium == Font.system(.title2, design: .default, weight: .semibold))
        #expect(AuraFont.bodyLarge == Font.system(.body, design: .default, weight: .regular))
        #expect(AuraFont.bodySmall == Font.system(.subheadline, design: .default, weight: .regular))
        #expect(AuraFont.labelCaps == Font.system(.caption, design: .default, weight: .semibold))
        #expect(AuraFont.digitMono == Font.system(.body, design: .rounded, weight: .medium))
    }
}

// MARK: - Not kartı

@MainActor
@Suite("Arayüz: not kartı VoiceOver değeri")
struct ArayuzNoteCardAccessibilityTests {

    private func makeNote(
        state: NoteProcessingState,
        failureReason: String? = nil
    ) -> NoteSummary {
        NoteSummary(
            title: "Ürün Sync",
            durationSeconds: 125,
            mode: .offlineZeroCloud,
            template: .meetingNotes,
            summaryMarkdown: "- Lansman takvimi konuşuldu",
            rawTranscript: "",
            processingState: state,
            failureReason: failureReason
        )
    }

    @Test("Başarısız not durumunu ve sebebini duyuruyor")
    func failedNoteAnnouncesStateFirst() {
        // Kartın açık etiketi çocukların yerini alıyor; değer olmadan amber
        // "İşlenemedi" rozeti VoiceOver'da hiç okunmuyordu.
        let value = AuraNoteCard.voiceOverValue(
            for: makeNote(state: .failed, failureReason: "Model yüklenemedi")
        )

        #expect(value == "İşlenemedi, Model yüklenemedi")
    }

    @Test("Hazır not yalnızca önizlemeyi okuyor")
    func readyNoteReadsOnlyPreview() {
        // "Hazır" her kartta tekrar edilseydi liste gezmek gürültüye dönerdi.
        let value = AuraNoteCard.voiceOverValue(for: makeNote(state: .ready))

        #expect(value == "Lansman takvimi konuşuldu")
    }
}

// MARK: - Toplantı bölümü

@Suite("Arayüz: toplantı bölümünün durumu")
struct ArayuzMeetingSectionTests {

    @Test("Takvim izni varken bildirim reddi toplantıları gizlemiyor")
    func deniedNotificationsStillShowMeetings() {
        // Eski koşul iki izinden biri eksikse yalnız izin kartı çiziyordu:
        // yüklenen toplantı listesi ölüydü.
        let state = MeetingSectionState.resolve(calendar: .fullAccess, notifications: .denied)
        let expected = MeetingSectionState.meetings(reminders: .viaSystemSettings)

        #expect(state == expected)
    }

    @Test("Bildirim sorulmamışsa uygulama içinden istenebiliyor")
    func undeterminedNotificationsCanBeAsked() {
        let state = MeetingSectionState.resolve(calendar: .fullAccess, notifications: .notDetermined)
        let expected = MeetingSectionState.meetings(reminders: .canAsk)

        #expect(state == expected)
    }

    @Test("İki izin de varken hatırlatmalar planlı")
    func bothGrantedMeansScheduled() {
        let state = MeetingSectionState.resolve(calendar: .fullAccess, notifications: .authorized)
        let expected = MeetingSectionState.meetings(reminders: .scheduled)

        #expect(state == expected)
    }

    @Test("Takvim sorulmamışsa izin kartı uygulama içinden soruyor")
    func undeterminedCalendarAsksInApp() {
        let state = MeetingSectionState.resolve(calendar: .notDetermined, notifications: .authorized)
        let expected = MeetingSectionState.calendarAccessNeeded(viaSystemSettings: false)

        #expect(state == expected)
    }

    @Test("Reddedilmiş ya da kısıtlı takvim sistem Ayarları'na gönderiyor")
    func deniedCalendarGoesToSystemSettings() {
        // iOS reddedilen izni uygulama içinden tekrar sordurtmuyor; "İZİN VER"
        // düğmesi o durumda yalnızca aynı uyarıyı açan bir çıkmazdı.
        let expected = MeetingSectionState.calendarAccessNeeded(viaSystemSettings: true)

        let denied = MeetingSectionState.resolve(calendar: .denied, notifications: .authorized)
        let restricted = MeetingSectionState.resolve(calendar: .restricted, notifications: .notDetermined)
        // Yalnız-yazma erişimi etkinlikleri OKUYAMIYOR; toplantı listesi için
        // izin yok demek.
        let writeOnly = MeetingSectionState.resolve(calendar: .writeOnly, notifications: .denied)

        #expect(denied == expected)
        #expect(restricted == expected)
        #expect(writeOnly == expected)
    }
}

// MARK: - Hatırlatma sayacı

@Suite("Arayüz: hatırlatma sayacı kendi penceresini söylüyor")
struct ArayuzReminderCounterTests {

    @Test("72 saatlik ufuk '3 gün' olarak söyleniyor")
    func seventyTwoHoursReadsAsThreeDays() {
        // Eski başlık yalnız "2 hatırlatma" diyordu; altında 12 saatlik liste
        // "toplantı görünmüyor" yazınca ikisi çelişiyordu.
        #expect(MeetingReminderCounter.make(count: 2, horizonHours: 72) == .days(3, count: 2))
    }

    @Test("Hatırlatma yoksa sayaç çizilmiyor")
    func zeroCountHidesCounter() {
        #expect(MeetingReminderCounter.make(count: 0, horizonHours: 72) == nil)
    }

    @Test("Tam güne bölünmeyen ya da kısa ufuk saat olarak söyleniyor")
    func oddHorizonFallsBackToHours() {
        #expect(MeetingReminderCounter.make(count: 4, horizonHours: 60) == .hours(60, count: 4))
        // "1 gün" yerine "24 saat": tekil/çoğul uyumsuz kalıp çıkmasın.
        #expect(MeetingReminderCounter.make(count: 1, horizonHours: 24) == .hours(24, count: 1))
    }

    @Test("Varsayılan ufuk planlayıcının sabitinden okunuyor")
    func defaultHorizonFollowsNotificationManager() {
        // Metne gömülü bir "3 gün", ufuk değişince yine yanlış pencereyi
        // söylerdi; varsayılan argüman sabiti izlemeli.
        let viaDefault = MeetingReminderCounter.make(count: 5)
        let viaConstant = MeetingReminderCounter.make(
            count: 5,
            horizonHours: NotificationManager.reminderHorizonHours
        )
        #expect(viaDefault == viaConstant)
        // Bugünkü sabit (72 saat) ile beklenen değer:
        #expect(viaDefault == .days(3, count: 5))
    }

    @Test("Metinde gün ve sayı yer değiştirmiyor")
    func textKeepsArgumentOrder() {
        // Farklı iki sayı: argümanlar karışsaydı "5 gün içinde 3 hatırlatma"
        // çıkardı.
        let text = MeetingReminderCounter.days(3, count: 5).text
        #expect(text == String(localized: "\(3) gün içinde \(5) hatırlatma"))
        #expect(text != String(localized: "\(5) gün içinde \(3) hatırlatma"))
    }
}

// MARK: - Bulut erişimi

@MainActor
@Suite("Arayüz: bulut erişimi")
struct ArayuzCloudAvailabilityTests {

    @Test("Anahtarsız kurulumda bulut yapılandırılmamış sayılıyor")
    func byokWithoutKeysIsNotConfigured() {
        // Bugünkü derlemenin durumu: proxy yok, anahtar girilecek yüzey yok.
        let configured = CloudAvailability.isConfigured(
            route: .userProvidedKey, store: InMemoryCredentialStore()
        )

        #expect(!configured)
    }

    @Test("İki sağlayıcıdan yalnız biri varken yapılandırılmış sayılmıyor")
    func oneKeyIsNotEnough() {
        // Boru hattı iki adım: deşifre (Groq) + özet (Anthropic). Yalnız biri
        // varken başlayan kayıt öteki adımda yine kimlik hatasıyla düşerdi.
        let onlyGroq = CloudAvailability.isConfigured(
            route: .userProvidedKey, store: InMemoryCredentialStore(keys: [.groq: "g"])
        )
        let onlyAnthropic = CloudAvailability.isConfigured(
            route: .userProvidedKey, store: InMemoryCredentialStore(keys: [.anthropic: "a"])
        )
        let both = CloudAvailability.isConfigured(
            route: .userProvidedKey,
            store: InMemoryCredentialStore(keys: [.groq: "g", .anthropic: "a"])
        )

        #expect(!onlyGroq)
        #expect(!onlyAnthropic)
        #expect(both)
    }

    @Test("Proxy rotasında ölçüt oturum jetonu")
    func proxyNeedsSessionToken() throws {
        let baseURL = try #require(URL(string: "https://api.example.test"))

        let withoutToken = CloudAvailability.isConfigured(
            route: .proxy(baseURL: baseURL), store: InMemoryCredentialStore()
        )
        let withToken = CloudAvailability.isConfigured(
            route: .proxy(baseURL: baseURL), store: InMemoryCredentialStore(sessionToken: "t")
        )

        #expect(!withoutToken)
        #expect(withToken)
    }

    @Test("Ayarlar anahtar yüzeyi yokken 'Kendi API anahtarın' demiyor")
    func settingsSubtitleDoesNotPointAtMissingSurface() throws {
        // Eski metin, bireysel kullanıcının giremeyeceği bir anahtara işaret
        // ediyordu: satırın eylemi yok, anahtar ekranı da yok.
        let unavailable = SettingsViewModel.cloudSubtitle(route: .userProvidedKey, isConfigured: false)
        #expect(unavailable == "Bu sürümde etkin değil")

        // Anahtar gerçekten varken (geliştirme kurulumu) cümle doğru.
        let developer = SettingsViewModel.cloudSubtitle(route: .userProvidedKey, isConfigured: true)
        #expect(developer == "Kendi API anahtarın")

        let baseURL = try #require(URL(string: "https://api.example.test"))
        let proxy = SettingsViewModel.cloudSubtitle(route: .proxy(baseURL: baseURL), isConfigured: false)
        #expect(proxy == "AuraVoice hesabı")
    }
}

// MARK: - Model indirme

@Suite("Arayüz: indirme yeniden giriş kapısı")
struct ArayuzDownloadGateTests {

    @Test("İptal edilen indirme bitse de kapı temizlik bitene kadar kapalı")
    func gateStaysClosedUntilCleanupFinishes() {
        // Hatanın birebir sırası: indir → iptal → (iptal edilen görev biter)
        // → kullanıcı hemen tekrar "İndir"e basar. Eski kodda görev biterken
        // temizliğin tutamağını siliyor, kapı burada açılıyordu; sonra uyanan
        // temizlik YENİ indirmenin klasörünü siliyordu.
        var gate = DownloadReentryGate<String>()

        let started = gate.beginDownload("base")
        #expect(started)

        let cleanupStarted = gate.beginCleanup("base")
        #expect(cleanupStarted)

        gate.finishDownload("base")
        #expect(!gate.canStart("base"))
        let restartedTooEarly = gate.beginDownload("base")
        #expect(!restartedTooEarly)

        gate.finishCleanup("base")
        #expect(gate.canStart("base"))
        let restarted = gate.beginDownload("base")
        #expect(restarted)
    }

    @Test("Süren indirme ikinci kez başlatılamıyor")
    func runningDownloadCannotBeStartedTwice() {
        var gate = DownloadReentryGate<String>()

        let first = gate.beginDownload("large")
        let second = gate.beginDownload("large")

        #expect(first)
        #expect(!second)
    }

    @Test("Bir satırın temizliği öteki satırı kilitlemiyor")
    func keysAreIndependent() {
        var gate = DownloadReentryGate<String>()

        _ = gate.beginDownload("base")
        _ = gate.beginCleanup("base")

        #expect(gate.canStart("diarization"))
    }

    @Test("Süren indirme yokken ya da ikinci dokunuşta temizlik başlamıyor")
    func cleanupNeedsARunningDownloadAndRunsOnce() {
        var gate = DownloadReentryGate<String>()

        let withoutDownload = gate.beginCleanup("base")
        #expect(!withoutDownload)
        // Reddedilen temizlik kapıyı kapalı bırakmamalı.
        #expect(gate.canStart("base"))

        _ = gate.beginDownload("base")
        let firstCancel = gate.beginCleanup("base")
        let secondCancel = gate.beginCleanup("base")

        #expect(firstCancel)
        #expect(!secondCancel)
    }

    @Test("Normal biten indirmeden sonra kapı açık")
    func finishedDownloadReopensGate() {
        var gate = DownloadReentryGate<String>()

        _ = gate.beginDownload("small")
        gate.finishDownload("small")

        #expect(gate.canStart("small"))
    }
}

@MainActor
@Suite("Arayüz: önerilen model")
struct ArayuzRecommendedModelTests {

    @Test("Rozet ile alt başlık aynı modeli öneriyor")
    func badgeAndSubtitleAgree() {
        // Rozet Base satırındaydı, "önerilen" diyen metin ise large-v3-turbo'da:
        // kullanıcı aynı listede iki çelişen öneri görüyordu.
        #expect(ModelDownloadViewModel.recommendedVariant == .largeV3Turbo)

        // Testler Türkçe arayüzle koşuyor (-testLanguage tr).
        let recommendedBySubtitle = WhisperKitEngine.Variant.allCases.filter { variant in
            ModelDownloadViewModel.subtitle(for: variant)
                .localizedCaseInsensitiveContains("önerilen")
        }

        #expect(recommendedBySubtitle == [.largeV3Turbo])
    }
}

// MARK: - Paywall kataloğu

@Suite("Arayüz: plan kataloğu")
struct ArayuzPlanCatalogTests {

    @Test("Planlar var olmayan dışa aktarmayı listelemiyor")
    func plansDoNotSellMissingExport() async {
        // "Gelişmiş dışa aktarma (PDF, SRT, TXT)" Pro'nun gerekçesi olarak
        // listeleniyordu; uygulamada bu biçimlerden birini üreten kod yok.
        let plans = await LocalSubscriptionProvider().loadPlans()

        #expect(plans.count == 2)
        for plan in plans {
            let featureIDs = plan.features.map(\.id)
            #expect(featureIDs == ["offline", "cloud"])
            // Listelenen her madde gerçekten plana dahil: "dahil değil" diye
            // gösterilen tek madde dışa aktarmaydı.
            let allIncluded = plan.features.allSatisfy(\.isIncluded)
            #expect(allIncluded)
        }
    }
}

// MARK: - Nöral özetleyici satırı

@MainActor
@Suite("Arayüz: nöral özetleyici satırının durumu")
struct ArayuzNeuralRowStateTests {

    @Test("Desteklenmeyen cihazda satır indirme sunmuyor")
    func unsupportedDeviceOffersNoDownload() {
        // Eskiden satır her cihazda `.available` çiziliyordu: kullanıcı
        // "İndir"e basıyor ve ancak o zaman bellek hatası alıyordu.
        let state = ModelDownloadViewModel.neuralFallbackState(isInstalled: false, isSupported: false)
        guard case let .unsupported(reason) = state else {
            Issue.record("Beklenen .unsupported, gelen \(state)")
            return
        }
        #expect(!reason.isEmpty)
    }

    @Test("Kurulu model, cihaz desteklemese de kurulu görünüyor")
    func installedWinsOverUnsupported() {
        // Aksi halde kullanıcı diskteki 1,28 GB'ı silecek menüyü göremezdi.
        #expect(ModelDownloadViewModel.neuralFallbackState(isInstalled: true, isSupported: false) == .installed)
    }

    @Test("Destekleyen cihazda kurulu değilse indirilebilir")
    func supportedAndMissingIsAvailable() {
        #expect(ModelDownloadViewModel.neuralFallbackState(isInstalled: false, isSupported: true) == .available)
        #expect(ModelDownloadViewModel.neuralFallbackState(isInstalled: true, isSupported: true) == .installed)
    }
}

// MARK: - Paywall erişilebilirliği

@Suite("Arayüz: plan maddesinin VoiceOver değeri")
struct ArayuzPlanFeatureAccessibilityTests {

    @Test("Dahil olan ve olmayan madde farklı, doğru yönde okunuyor")
    func inclusionValueFollowsFlag() {
        let included = PlanFeature(id: "a", text: "Özellik", isIncluded: true)
        let excluded = PlanFeature(id: "b", text: "Özellik", isIncluded: false)

        // Ters bağlanma, VoiceOver kullanıcısına planı tam tersi anlatırdı.
        #expect(included.inclusionAccessibilityValue == String(localized: "Planda dahil"))
        #expect(excluded.inclusionAccessibilityValue == String(localized: "Planda dahil değil"))
        #expect(included.inclusionAccessibilityValue != excluded.inclusionAccessibilityValue)
    }
}

// MARK: - Detaydan dönüş

@MainActor
@Suite("Arayüz: panel detaydan dönünce tazeleniyor")
struct ArayuzDashboardReloadTests {

    @Test("reloadNotes depodaki değişikliği listeye ve aylık dakikaya taşıyor")
    func reloadNotesPicksUpRepositoryChanges() async throws {
        let suite = "aura.arayuz.reload.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let repository = InMemoryNoteRepository()
        let viewModel = DashboardViewModel(
            quotaManager: QuotaManager(
                storage: InMemoryQuotaStorage(
                    offlineSeconds: 600, onlineSeconds: 600, bootstrapped: true
                )
            ),
            repository: repository,
            launchInbox: RecordingLaunchInbox(defaults: defaults),
            defaults: defaults,
            cloudAvailability: { false }
        )
        #expect(viewModel.notes.isEmpty)

        // Detay ekranının yaptığı şeyin yerine geçiyor: depo, görünüm
        // modelinin haberi olmadan değişti (yeniden işleme sonucu hazır not).
        let note = NoteSummary(
            title: "Yeniden işlendi",
            durationSeconds: 180,
            mode: .offlineZeroCloud,
            template: .meetingNotes,
            summaryMarkdown: "### Özet",
            rawTranscript: "metin",
            processingState: .ready
        )
        _ = await repository.insert(note)

        await viewModel.reloadNotes()

        #expect(viewModel.notes.map(\.id) == [note.id])
        // 180 sn hazır not → 3 dakika.
        #expect(abs(viewModel.minutesUsedThisMonth - 3.0) < 0.001)
    }
}
