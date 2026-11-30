//
//  LaunchIntentTests.swift
//  AuraVoiceTests
//
//  Siri / Kısayol / Action Button isteklerinin uygulamaya taşınması.
//

import Testing
import Foundation
import AppIntents
@testable import AuraVoice

@Suite("Kayıt isteği kutusu")
struct RecordingLaunchInboxTests {

    /// Her test kendi UserDefaults alanında çalışsın; testler birbirinin
    /// kutusunu görmesin.
    private func makeInbox() -> (RecordingLaunchInbox, String) {
        let suite = "aura.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (RecordingLaunchInbox(defaults: defaults), suite)
    }

    private func cleanUp(_ suite: String) {
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    @Test("Bırakılan istek okunur")
    func submitThenTake() {
        let (inbox, suite) = makeInbox()
        defer { cleanUp(suite) }

        inbox.submit(RecordingLaunchRequest(source: .siri, template: .quickNotes, mode: .offlineZeroCloud))
        let request = inbox.take()

        #expect(request?.source == .siri)
        #expect(request?.template == .quickNotes)
        #expect(request?.mode == .offlineZeroCloud)
    }

    @Test("Okunan istek kutuda kalmaz")
    func takeEmptiesInbox() {
        let (inbox, suite) = makeInbox()
        defer { cleanUp(suite) }

        inbox.submit(RecordingLaunchRequest(source: .actionButton))
        _ = inbox.take()

        #expect(inbox.take() == nil)
    }

    @Test("Boş kutu nil döner")
    func emptyInbox() {
        let (inbox, suite) = makeInbox()
        defer { cleanUp(suite) }
        #expect(inbox.take() == nil)
    }

    @Test("Bayat istek kayıt başlatmaz")
    func staleRequestIsIgnored() {
        let (inbox, suite) = makeInbox()
        defer { cleanUp(suite) }

        let now = Date()
        inbox.submit(RecordingLaunchRequest(
            source: .siri,
            createdAt: now.addingTimeInterval(-RecordingLaunchInbox.freshnessWindow - 1)
        ))

        #expect(inbox.take(now: now) == nil)
    }

    @Test("Pencerenin içindeki istek geçerli")
    func freshRequestSurvives() {
        let (inbox, suite) = makeInbox()
        defer { cleanUp(suite) }

        let now = Date()
        inbox.submit(RecordingLaunchRequest(source: .siri, createdAt: now.addingTimeInterval(-10)))

        #expect(inbox.take(now: now) != nil)
    }

    @Test("Gelecek tarihli istek de yok sayılır")
    func futureDatedRequestIsIgnored() {
        let (inbox, suite) = makeInbox()
        defer { cleanUp(suite) }

        let now = Date()
        // Saat oynatılmış cihazda damga ileri düşebilir; mutlak farka bakıyoruz.
        inbox.submit(RecordingLaunchRequest(
            source: .siri,
            createdAt: now.addingTimeInterval(RecordingLaunchInbox.freshnessWindow + 60)
        ))

        #expect(inbox.take(now: now) == nil)
    }

    @Test("Son istek öncekinin üstüne yazar")
    func lastRequestWins() {
        let (inbox, suite) = makeInbox()
        defer { cleanUp(suite) }

        inbox.submit(RecordingLaunchRequest(source: .siri, template: .meetingNotes))
        inbox.submit(RecordingLaunchRequest(source: .actionButton, template: .quickNotes))

        let request = inbox.take()
        #expect(request?.source == .actionButton)
        #expect(request?.template == .quickNotes)
    }

    @Test("peek kutuyu boşaltmaz")
    func peekKeepsRequest() {
        let (inbox, suite) = makeInbox()
        defer { cleanUp(suite) }

        inbox.submit(RecordingLaunchRequest(source: .widget))

        #expect(inbox.peek()?.source == .widget)
        #expect(inbox.take() != nil)
    }

    @Test("clear bekleyen isteği siler")
    func clearRemovesRequest() {
        let (inbox, suite) = makeInbox()
        defer { cleanUp(suite) }

        inbox.submit(RecordingLaunchRequest(source: .siri))
        inbox.clear()

        #expect(inbox.take() == nil)
    }

    @Test("Bozuk yük çökme yerine nil verir")
    func corruptPayloadIsSafe() {
        let suite = "aura.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        defaults.set(Data("bu json degil".utf8), forKey: "aura.recording.launchRequest")

        #expect(RecordingLaunchInbox(defaults: defaults).take() == nil)
    }

    @Test("Mod belirtilmezse panelin seçimi geçerli")
    func nilModeMeansUserChoice() {
        let (inbox, suite) = makeInbox()
        defer { cleanUp(suite) }

        inbox.submit(RecordingLaunchRequest(source: .siri))
        #expect(inbox.take()?.mode == nil)
    }
}

@Suite("Intent parametre eşlemesi")
struct IntentParameterMappingTests {

    @Test("Mod seçimi işleme moduna eşlenir", arguments: zip(
        [RecordingModeChoice.offline, .online],
        [ProcessingMode.offlineZeroCloud, .onlineCloudFast]
    ))
    func modeMapping(choice: RecordingModeChoice, expected: ProcessingMode) {
        #expect(choice.processingMode == expected)
    }

    @Test("Şablon seçimi özet şablonuna eşlenir", arguments: zip(
        [RecordingTemplateChoice.meeting, .call, .quickNote],
        [SummaryTemplate.meetingNotes, .phoneCallSummary, .quickNotes]
    ))
    func templateMapping(choice: RecordingTemplateChoice, expected: SummaryTemplate) {
        #expect(choice.summaryTemplate == expected)
    }

    @Test("Her mod seçeneğinin görünen adı var")
    func everyModeHasDisplayName() {
        for choice in RecordingModeChoice.allCases {
            #expect(RecordingModeChoice.caseDisplayRepresentations[choice] != nil)
        }
    }

    @Test("Her şablon seçeneğinin görünen adı var")
    func everyTemplateHasDisplayName() {
        for choice in RecordingTemplateChoice.allCases {
            #expect(RecordingTemplateChoice.caseDisplayRepresentations[choice] != nil)
        }
    }
}

@Suite("Uzantı sözleşmesi")
struct SharedContractValueTests {

    @Test("Uzantının elle yazdığı ham değerler enum'larla aynı")
    func rawValuesMatchAppEnums() {
        // Uzantı uygulamanın enum'larını göremiyor ve bu String'leri elle
        // taşıyor. Enum ham değeri değişip burası unutulursa widget düğmesi
        // sessizce yanlış şablonla kayıt açardı — bu test onu yakalar.
        #expect(AuraSharedContract.Values.widgetSource == RecordingTriggerSource.widget.rawValue)
        #expect(AuraSharedContract.Values.meetingTemplate == SummaryTemplate.meetingNotes.rawValue)
        #expect(AuraSharedContract.Values.offlineMode == ProcessingMode.offlineZeroCloud.rawValue)
    }

    @Test("Sınır dönüşümü kayıpsız")
    func boundaryRoundTrip() {
        let original = RecordingLaunchRequest(
            source: .actionButton,
            template: .phoneCallSummary,
            mode: .onlineCloudFast,
            contextTitle: "Müşteri görüşmesi"
        )
        let restored = RecordingLaunchRequest(original.shared)

        #expect(restored == original)
    }

    @Test("Tanınmayan değerler güvenli varsayılana düşer")
    func unknownValuesFallBack() {
        let request = RecordingLaunchRequest(SharedLaunchRequest(
            source: "gelecekteki-kaynak",
            template: "bilinmeyen-sablon",
            mode: "bilinmeyen-mod"
        ))

        #expect(request.source == .widget)
        #expect(request.template == .meetingNotes)
        // Mod tanınmadıysa nil kalıyor: kullanıcının panel seçimi kazanır,
        // yanlış modda kayıt açmaktansa mevcut tercihi korunur.
        #expect(request.mode == nil)
    }

    /// Etkin havuzu doğrudan kuran yardımcı — bu testlerin konusu halkanın
    /// matematiği, havuz seçimi değil.
    private func snapshot(
        lane: QuotaLane = .online,
        remaining: Double,
        plan: Double
    ) -> SharedQuotaSnapshot {
        SharedQuotaSnapshot(
            lane: lane,
            offlineRemainingMinutes: lane == .offline ? remaining : 0,
            offlinePlanMinutes: lane == .offline ? plan : 0,
            onlineRemainingMinutes: lane == .online ? remaining : 0,
            onlinePlanMinutes: lane == .online ? plan : 0
        )
    }

    @Test("Kota oranı 0...1 aralığında kalır", arguments: zip(
        [30.0, 0.0, 45.0, 10.0],
        [30.0, 30.0, 30.0, 0.0]
    ))
    func snapshotFractionIsClamped(remaining: Double, plan: Double) {
        #expect(snapshot(remaining: remaining, plan: plan).fraction >= 0)
        #expect(snapshot(remaining: remaining, plan: plan).fraction <= 1)
    }

    @Test("Plan tanımsızsa oran sıfır — yanlış güven verilmez")
    func unknownPlanMeansEmptyRing() {
        #expect(snapshot(remaining: 45, plan: 0).fraction == 0)
    }

    @Test("Yarım dakikanın altı boş sayılır")
    func nearlyZeroIsEmpty() {
        #expect(snapshot(remaining: 0.4, plan: 30).isEmpty)
        #expect(!snapshot(remaining: 0.6, plan: 30).isEmpty)
    }

    @Test("Gösterilen sayı etkin havuzdan geliyor", arguments: QuotaLane.allCases)
    func snapshotShowsActiveLane(lane: QuotaLane) {
        // Widget kotayı kendi hesaplamıyor; hangi havuzu göstereceğini de
        // seçmiyor. Bu eşleme bozulursa uzantı doğru sayıyı yanlış etiketle
        // gösterirdi ve bunu fark ettirecek başka bir yer yok.
        let snapshot = SharedQuotaSnapshot(
            lane: lane,
            offlineRemainingMinutes: 84,
            offlinePlanMinutes: 120,
            onlineRemainingMinutes: 12,
            onlinePlanMinutes: 30
        )
        #expect(snapshot.remainingMinutes == (lane == .online ? 12 : 84))
        #expect(snapshot.planMinutes == (lane == .online ? 30 : 120))
    }

    @Test("Tek havuzlu eski anlık görüntü çözülebiliyor")
    func legacySnapshotStillDecodes() throws {
        // Uygulama güncellendiğinde App Group'ta eski biçimli bir kayıt
        // duruyor olabilir. Çözümleme patlarsa widget bir sonraki tazelemeye
        // kadar TAMAMEN boş kalırdı.
        let legacy = Data("""
        {"remainingMinutes":12,"planMinutes":30,"updatedAt":768000,"offlineAvailable":true}
        """.utf8)

        let decoded = try JSONDecoder().decode(SharedQuotaSnapshot.self, from: legacy)
        #expect(decoded.remainingMinutes == 12)
        #expect(decoded.lane == .offline)
        // Havuz alanları yokken etkin değerden kopyalanıyor: uygulama bir kez
        // tazeleyene kadar bilinen tek gerçek o.
        #expect(decoded.offlineRemainingMinutes == 12)
        #expect(decoded.onlineRemainingMinutes == 12)
        // Yenileme tarihi eski biçimde yok: bilinmiyor, "vadesi geldi" değil.
        #expect(decoded.nextRenewalAt == nil)
        #expect(!decoded.isRenewalDue(at: Date(timeIntervalSince1970: 9_999_999_999)))
    }

    @Test("Dönem sınırı geçince anlık görüntü bayat sayılıyor")
    func renewalDueAfterBoundary() {
        // Widget kotası biten kullanıcıya, dönem yenilendikten sonra da
        // uygulama açılana kadar "kota bitti" diyordu.
        let renewal = Date(timeIntervalSince1970: 1_800_000_000)
        let snapshot = SharedQuotaSnapshot(
            lane: .online,
            offlineRemainingMinutes: 0,
            offlinePlanMinutes: 20,
            onlineRemainingMinutes: 0,
            onlinePlanMinutes: 10,
            nextRenewalAt: renewal
        )

        #expect(!snapshot.isRenewalDue(at: renewal.addingTimeInterval(-1)))
        #expect(snapshot.isRenewalDue(at: renewal))
        #expect(snapshot.isRenewalDue(at: renewal.addingTimeInterval(86_400)))
    }

    @Test("Yenileme tarihi gidiş-dönüşte korunuyor")
    func renewalDateRoundTrips() throws {
        let original = SharedQuotaSnapshot(
            lane: .offline,
            offlineRemainingMinutes: 5,
            offlinePlanMinutes: 20,
            onlineRemainingMinutes: 1,
            onlinePlanMinutes: 10,
            updatedAt: Date(timeIntervalSince1970: 1_790_000_000),
            nextRenewalAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let decoded = try JSONDecoder().decode(
            SharedQuotaSnapshot.self,
            from: JSONEncoder().encode(original)
        )
        #expect(decoded == original)
        #expect(decoded.nextRenewalAt == Date(timeIntervalSince1970: 1_800_000_000))
    }
}

// MARK: - Widget gösterim kararı

@Suite("Widget: veri yok, bayatlık ve kilit kararı")
struct QuotaWidgetStateTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(
        remaining: Double,
        confirmedHoursAgo: Double?,
        renewal: Date? = nil
    ) -> SharedQuotaSnapshot {
        SharedQuotaSnapshot(
            lane: .offline,
            offlineRemainingMinutes: remaining,
            offlinePlanMinutes: 20,
            onlineRemainingMinutes: 4,
            onlinePlanMinutes: 10,
            updatedAt: now.addingTimeInterval(-40 * 3600),
            nextRenewalAt: renewal,
            confirmedAt: confirmedHoursAgo.map { now.addingTimeInterval(-$0 * 3600) }
        )
    }

    @Test("Anlık görüntü hiç yazılmamışsa 'kota bitti' denmez, düğme kilitlenmez")
    func missingSnapshotDoesNotLock() {
        // Kusur: `nil` sıfır sayılıyordu; App Group yanlış kurulursa (ilk Mac
        // oturumunda en olası hata) widget kalıcı olarak "kota bitti" diyordu.
        let state = QuotaWidgetState(snapshot: nil, at: now)

        #expect(state == .unknown)
        #expect(state.snapshot == nil)
        #expect(!state.isConfirmedEmpty)
        #expect(state.canRecord)
    }

    @Test("Güncel ve boş bakiye düğmeyi kilitler")
    func freshEmptyLocks() {
        let state = QuotaWidgetState(snapshot: snapshot(remaining: 0, confirmedHoursAgo: 1), at: now)

        #expect(!state.isStale)
        #expect(state.isConfirmedEmpty)
        #expect(!state.canRecord)
    }

    @Test("Bir günden eski doğrulanmış sayı bayat; boş olsa da kilitlemez")
    func staleSnapshotIsMarkedAndDoesNotLock() {
        let stale = snapshot(remaining: 0, confirmedHoursAgo: 25)
        let state = QuotaWidgetState(snapshot: stale, at: now)

        #expect(state == .known(stale, isStale: true))
        // Sayı hâlâ gösteriliyor (bilgi kaybolmasın), ama "şu an" iddiası yok.
        #expect(state.snapshot?.remainingMinutes == 0)
        #expect(!state.isConfirmedEmpty)
        #expect(state.canRecord)
    }

    @Test("Bayatlık sınırı tam 24 saat", arguments: zip(
        [23.99, 24.0, 30.0],
        [false, true, true]
    ))
    func staleBoundary(hoursAgo: Double, expected: Bool) {
        #expect(snapshot(remaining: 12, confirmedHoursAgo: hoursAgo).isStale(at: now) == expected)
    }

    @Test("Doğrulama anı bilinmiyorsa bayatlık iddia edilmez")
    func unknownConfirmationIsNeverStale() {
        // Bugünkü yayıncı değer değişmedikçe yazmıyor; `updatedAt` son
        // DEĞİŞİKLİK anı. Ona bakılsaydı her gün uygulamayı açan ama kayıt
        // almayan kullanıcıya doğru sayının yanında "güncel değil" yazılırdı.
        let unconfirmed = snapshot(remaining: 12, confirmedHoursAgo: nil)

        #expect(!unconfirmed.isStale(at: now.addingTimeInterval(365 * 86_400)))
        #expect(QuotaWidgetState(snapshot: unconfirmed, at: now) == .known(unconfirmed, isStale: false))
    }

    @Test("Saat geri alınmışsa (doğrulama gelecekte) bayat sayılmaz")
    func futureConfirmationIsNotStale() {
        #expect(!snapshot(remaining: 12, confirmedHoursAgo: -5).isStale(at: now))
    }

    @Test("Dönem yenilemesi bayatlıktan önce gelir")
    func renewalWinsOverStaleness() {
        let state = QuotaWidgetState(
            snapshot: snapshot(remaining: 0, confirmedHoursAgo: 48, renewal: now.addingTimeInterval(-3600)),
            at: now
        )
        #expect(state == .renewed)
        #expect(state.canRecord)
    }

    @Test("Zaman çizelgesi sınırları: gelecektekiler, sıralı")
    func boundariesAreFutureAndSorted() {
        let renewal = now.addingTimeInterval(30 * 3600)
        // 2 saat önce doğrulandı → 22 saat sonra bayatlıyor.
        let boundaries = snapshot(remaining: 12, confirmedHoursAgo: 2, renewal: renewal)
            .displayBoundaries(after: now)

        #expect(boundaries == [now.addingTimeInterval(22 * 3600), renewal])
    }

    @Test("Geçmişteki sınır çizelgeye girmez")
    func pastBoundariesAreDropped() {
        let boundaries = snapshot(
            remaining: 12,
            confirmedHoursAgo: 30,
            renewal: now.addingTimeInterval(-60)
        ).displayBoundaries(after: now)

        #expect(boundaries.isEmpty)
    }

    @Test("Doğrulama anı gidiş-dönüşte korunur, eski biçimde yok sayılır")
    func confirmationRoundTrips() throws {
        let original = snapshot(remaining: 7, confirmedHoursAgo: 3)
        let decoded = try JSONDecoder().decode(
            SharedQuotaSnapshot.self,
            from: JSONEncoder().encode(original)
        )
        #expect(decoded.confirmedAt == now.addingTimeInterval(-3 * 3600))

        let legacy = Data("""
        {"remainingMinutes":12,"planMinutes":30,"updatedAt":768000,"offlineAvailable":true}
        """.utf8)
        #expect(try JSONDecoder().decode(SharedQuotaSnapshot.self, from: legacy).confirmedAt == nil)
    }
}

// MARK: - Widget ve Kontrol Merkezi niyetleri

@Suite("Widget / Kontrol niyetleri uygulama hedefinde")
struct WidgetLaunchIntentTests {

    // Bu testlerin derlenmesi, niyetlerin UYGULAMA hedefinde de bulunduğunun
    // kanıtı: eskiden yalnızca uzantıdaydılar ve `openAppWhenRun` niyeti
    // uygulamayı öne getirmeyebiliyordu.

    @Test("Widget düğmesinin isteği uygulamada mod belirtmeden açılır")
    func widgetRequestMapsToPanelMode() {
        let createdAt = Date(timeIntervalSince1970: 1_800_000_000)
        let request = RecordingLaunchRequest(
            StartRecordingFromWidgetIntent.launchRequest(createdAt: createdAt)
        )

        #expect(request.source == .widget)
        #expect(request.template == .meetingNotes)
        #expect(request.mode == nil)
        #expect(request.createdAt == createdAt)
    }

    @Test("Kontrol Merkezi düğmesinin isteği Zero-Cloud'a sabit")
    func controlRequestIsOffline() {
        let request = RecordingLaunchRequest(
            StartOfflineRecordingFromControlIntent.launchRequest()
        )

        #expect(request.source == .widget)
        #expect(request.mode == .offlineZeroCloud)
    }

    @Test("Düğme niyetleri Kısayollar'da ikinci bir 'Kaydı Başlat' olarak görünmez")
    func buttonIntentsAreHiddenFromShortcuts() {
        // Uygulamanın kendi Siri niyeti (`StartRecordingIntent`) aynı adı
        // taşıyor; bunlar artık uygulamada da derlendiği için gizlenmeseler
        // Kısayollar'da aynı adlı iki eylem çıkardı.
        #expect(!StartRecordingFromWidgetIntent.isDiscoverable)
        #expect(!StartOfflineRecordingFromControlIntent.isDiscoverable)
        // Uygulamayı açmaları ise şart: kaydı Dashboard başlatıyor.
        #expect(StartRecordingFromWidgetIntent.openAppWhenRun)
        #expect(StartOfflineRecordingFromControlIntent.openAppWhenRun)
    }
}
