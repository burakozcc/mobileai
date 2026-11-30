//
//  QuotaSyncTests.swift
//  AuraVoiceTests
//
//  Çevrimdışı tüketimin sayaçlanması ve sunucuyla uzlaştırılması.
//
//  Buradaki testlerin çoğu tek bir tasarım kararını koruyor: sunucuya DELTA
//  değil KÜMÜLATİF SAYAÇ bildiriliyor. Delta bildirilseydi `CloudHTTP`in
//  kendiliğinden yaptığı üç deneme yüzünden aynı harcama birkaç kez düşerdi.
//  Bu fark testle sabitlenmezse ilk "basitleştirme" turunda kaybolur.
//

import Testing
import Foundation
@testable import AuraVoice

// MARK: - Yardımcılar

private let epoch = Date(timeIntervalSince1970: 1_760_000_000)

private func makeQuota(
    offlineSeconds: Double = 1_200,
    onlineSeconds: Double = 600,
    offlinePlanMinutes: Double? = nil,
    onlinePlanMinutes: Double? = nil,
    periodStart: Date? = nil
) -> (QuotaManager, InMemoryQuotaStorage) {
    let storage = InMemoryQuotaStorage(
        offlineSeconds: offlineSeconds,
        onlineSeconds: onlineSeconds,
        bootstrapped: true,
        periodStart: periodStart ?? epoch,
        offlinePlanMinutes: offlinePlanMinutes,
        onlinePlanMinutes: onlinePlanMinutes
    )
    return (QuotaManager(storage: storage, calendar: utcCalendarForSync()), storage)
}

private func utcCalendarForSync() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

/// `URLProtocol` içinde `httpBody` NİL geliyor — URLSession gövdeyi akışa
/// çeviriyor. Bu tuzağa düşen bir test gövdeyi hiç okumadan "boş" sanır ve
/// sessizce geçerdi; kümülatif sayaç iddiasını sınayan test tam olarak
/// gövdeye bakıyor, o yüzden bu yardımcı şart.
private func bodyData(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }

    stream.open()
    defer { stream.close() }

    var data = Data()
    let size = 4_096
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
    defer { buffer.deallocate() }

    while stream.hasBytesAvailable {
        let read = stream.read(buffer, maxLength: size)
        if read <= 0 { break }
        data.append(buffer, count: read)
    }
    return data
}

private func okResponse(
    offlineBalance: Double,
    offlineAccepted: Double,
    onlineBalance: Double,
    onlineAccepted: Double,
    offlinePlan: Double = 20,
    onlinePlan: Double = 10,
    periodStart: Date = epoch
) -> Data {
    let json = """
    { "offline": { "balanceSeconds": \(offlineBalance),
                   "acceptedConsumedSeconds": \(offlineAccepted),
                   "planMinutes": \(offlinePlan) },
      "online":  { "balanceSeconds": \(onlineBalance),
                   "acceptedConsumedSeconds": \(onlineAccepted),
                   "planMinutes": \(onlinePlan) },
      "periodStartMs": \(Int64(periodStart.timeIntervalSince1970 * 1000)) }
    """
    return Data(json.utf8)
}

private func makeService(
    quota: QuotaManager,
    token: String? = "oturum-jetonu"
) -> QuotaSyncService {
    let store = InMemoryCredentialStore()
    store.setSessionToken(token)
    return QuotaSyncService(
        quota: quota,
        baseURL: URL(string: "https://proxy.auravoice.test")!,
        store: store,
        session: MockURLProtocol.makeSession(),
        deviceId: "cihaz-1"
    )
}

// MARK: - Tüketim sayacı

@Suite("Tüketim sayacı")
struct ConsumptionOdometerTests {

    @Test("Düşüm sayacı ileri taşıyor")
    func deductionAdvancesOdometer() throws {
        let (quota, _) = makeQuota()

        try quota.deductUsage(durationSeconds: 60, lane: .offline, now: epoch)
        try quota.deductUsage(durationSeconds: 30, lane: .offline, now: epoch)

        #expect(quota.consumedTotalSeconds(.offline) == 90)
        // Bakiye düşüyor, sayaç ARTIYOR: ikisi ayrı sorulara cevap veriyor.
        #expect(quota.getRemainingSeconds(.offline, now: epoch) == 1_110)
    }

    @Test("Sayaç havuz başına ayrı tutuluyor")
    func odometerIsPerLane() throws {
        let (quota, _) = makeQuota()

        try quota.deductUsage(durationSeconds: 60, lane: .offline, now: epoch)

        #expect(quota.consumedTotalSeconds(.offline) == 60)
        #expect(quota.consumedTotalSeconds(.online) == 0)
    }

    @Test("Aylık yenileme sayacı sıfırlamıyor")
    func renewalDoesNotResetOdometer() throws {
        // Sayaç ÖMÜR BOYU toplam; bakiye dönemsel. Yenileme sayacı da
        // sıfırlasaydı sunucu, yenilemeden önce harcanan dakikaları hiç
        // öğrenemezdi.
        let (quota, _) = makeQuota(offlinePlanMinutes: 20, onlinePlanMinutes: 10)

        try quota.deductUsage(durationSeconds: 600, lane: .offline, now: epoch)
        #expect(quota.consumedTotalSeconds(.offline) == 600)

        let nextMonth = epoch.addingTimeInterval(40 * 24 * 60 * 60)
        #expect(quota.getRemainingMinutes(.offline, now: nextMonth) == 20)   // yenilendi
        #expect(quota.consumedTotalSeconds(.offline) == 600)                  // sayaç duruyor
    }

    @Test("Bildirilmemiş tüketim, sayaç eksi onaylanan")
    func unreportedIsCounterMinusAcknowledged() throws {
        let (quota, storage) = makeQuota()

        try quota.deductUsage(durationSeconds: 120, lane: .offline, now: epoch)
        #expect(quota.unreportedSeconds(.offline) == 120)
        #expect(quota.hasUnreportedUsage())

        storage.writeSyncedConsumedSeconds(120, lane: .offline)
        #expect(quota.unreportedSeconds(.offline) == 0)
        #expect(!quota.hasUnreportedUsage())
    }
}

// MARK: - Sunucu durumunu uygulama

@Suite("Sunucu durumunu uygulama")
struct QuotaServerStateTests {

    private func state(
        offlineBalance: Double, offlineAccepted: Double,
        onlineBalance: Double = 600, onlineAccepted: Double = 0,
        periodStart: Date = epoch
    ) -> QuotaServerState {
        QuotaServerState(
            offline: QuotaLaneState(
                balanceSeconds: offlineBalance,
                acceptedConsumedSeconds: offlineAccepted,
                planMinutes: 20
            ),
            online: QuotaLaneState(
                balanceSeconds: onlineBalance,
                acceptedConsumedSeconds: onlineAccepted,
                planMinutes: 10
            ),
            periodStart: periodStart
        )
    }

    @Test("Sunucu bakiyesi uygulanıyor ve tüketim bildirilmiş sayılıyor")
    func appliesServerBalance() throws {
        let (quota, _) = makeQuota()
        try quota.deductUsage(durationSeconds: 120, lane: .offline, now: epoch)

        #expect(quota.apply(state(offlineBalance: 1_080, offlineAccepted: 120)))

        #expect(quota.getRemainingSeconds(.offline, now: epoch) == 1_080)
        #expect(quota.unreportedSeconds(.offline) == 0)
    }

    @Test("Yanıt yoldayken yapılan harcama ayrıca düşülüyor")
    func usageDuringRoundTripIsSubtracted() throws {
        // Senkron isteği 120 saniyelik tüketimi bildirdi. Yanıt gelene kadar
        // kullanıcı 60 saniye daha harcadı. Sunucunun bakiyesi o 60 saniyeyi
        // BİLMİYOR; olduğu gibi yazılsaydı kullanıcı o kaydı bedavaya yapardı.
        let (quota, _) = makeQuota()
        try quota.deductUsage(durationSeconds: 120, lane: .offline, now: epoch)
        try quota.deductUsage(durationSeconds: 60, lane: .offline, now: epoch)

        #expect(quota.apply(state(offlineBalance: 1_080, offlineAccepted: 120)))

        // 1080 − (180 − 120) = 1020
        #expect(quota.getRemainingSeconds(.offline, now: epoch) == 1_020)
        // O 60 saniye hâlâ bildirilmemiş; bir sonraki senkronda gidecek.
        #expect(quota.unreportedSeconds(.offline) == 60)
    }

    @Test("Sunucu gönderilenden fazlasını onaylayamıyor")
    func acceptedIsClampedToReported() throws {
        // Hatalı ya da kötü niyetli bir sunucu, hiç bildirmediğimiz tüketimi
        // "aldım" diyerek kaydımızdan silebilirdi.
        let (quota, _) = makeQuota()
        try quota.deductUsage(durationSeconds: 60, lane: .offline, now: epoch)

        #expect(quota.apply(state(offlineBalance: 1_140, offlineAccepted: 9_999)))

        #expect(quota.unreportedSeconds(.offline) == 0)
        // Kırpma olmasaydı `unreported` negatiften sıfıra düşerdi ve
        // sayaç−onaylanan farkı kalıcı olarak bozulurdu.
        #expect(quota.consumedTotalSeconds(.offline) == 60)
        #expect(quota.getRemainingSeconds(.offline, now: epoch) == 1_140)
    }

    @Test("Bakiye hiçbir koşulda negatife düşmüyor")
    func balanceNeverGoesNegative() throws {
        let (quota, _) = makeQuota()
        try quota.deductUsage(durationSeconds: 600, lane: .offline, now: epoch)

        // Sunucu 0 diyor ama cihaz o arada 600 saniye daha harcamış.
        #expect(quota.apply(state(offlineBalance: 0, offlineAccepted: 0)))
        #expect(quota.getRemainingSeconds(.offline, now: epoch) == 0)
    }

    @Test("Plan ve dönem de sunucudan geliyor")
    func planAndPeriodComeFromServer() {
        // Cihaz saatine dayanan yerel yenilemenin açığını kapatan şey bu:
        // sunucu konuştuğunda dönem onun dediği oluyor.
        let (quota, storage) = makeQuota()
        let serverPeriod = epoch.addingTimeInterval(5 * 24 * 60 * 60)
        let now = serverPeriod.addingTimeInterval(24 * 60 * 60)

        #expect(quota.apply(
            state(offlineBalance: 1_200, offlineAccepted: 0, periodStart: serverPeriod),
            now: now
        ))

        #expect(quota.planMonthlyMinutes(.offline) == 20)
        #expect(quota.planMonthlyMinutes(.online) == 10)
        // Dönem bir aydan taze: normalleştirme onu değiştirmiyor.
        #expect(storage.readPeriodStart() == serverPeriod)
    }

    @Test("Eski dönem çıpası sunucu bakiyesini sildirmiyor")
    func staleServerPeriodDoesNotTriggerLocalRenewal() {
        // Sunucu yürürlükteki dönem başı yerine 40 gün önceki bir çıpa yolladı
        // ve bakiyenin BİTTİĞİNİ söyledi. Dönem ham yazılsaydı bir sonraki
        // okumada yerel yenileme "ay doldu" deyip iki havuzu da tam plana
        // çevirirdi — her senkron bedava bir aylık dolum.
        let (quota, storage) = makeQuota()
        let now = epoch.addingTimeInterval(50 * 24 * 60 * 60)
        let staleAnchor = now.addingTimeInterval(-40 * 24 * 60 * 60)

        #expect(quota.apply(
            state(offlineBalance: 0, offlineAccepted: 0, onlineBalance: 0, periodStart: staleAnchor),
            now: now
        ))

        // Bakiye depodan değil YÖNETİCİDEN okunuyor: yenileme mantığı ancak
        // bu yoldan geçince çalışıyor, hata da tam orada saklanıyordu.
        #expect(quota.getRemainingSeconds(.offline, now: now) == 0)
        #expect(quota.getRemainingSeconds(.online, now: now) == 0)

        // Yazılan dönem çıpanın kendisi değil, bugüne en yakın ay sınırı.
        let stored = storage.readPeriodStart()
        #expect(stored != nil && stored! > staleAnchor && stored! <= now)
    }

    @Test("Yarım kalmış çıpa/dönem yazması bedava dolum vermiyor")
    func tornAnchorWriteDoesNotRefill() {
        // `apply` çıpayı yazdı, dönem başı yazması düştü: çıpa yeni, dönem başı
        // eski kaldı ve iki değer artık aynı ızgarada değil. Sunucu bakiyesi 0.
        // Yerel yenileme bunu "ay doldu" diye okusaydı iki havuzu tam plana
        // doldururdu.
        let now = epoch.addingTimeInterval(50 * 24 * 60 * 60)
        let (quota, storage) = makeQuota(
            offlineSeconds: 0, onlineSeconds: 0,
            offlinePlanMinutes: 20, onlinePlanMinutes: 10,
            periodStart: epoch
        )
        // Yeni çıpa: 7 gün önce. Eski dönem başı (epoch) bu ızgarada sınır değil.
        let newAnchor = now.addingTimeInterval(-7 * 24 * 60 * 60)
        storage.writePeriodAnchor(newAnchor)

        #expect(quota.getRemainingSeconds(.offline, now: now) == 0)
        #expect(quota.getRemainingSeconds(.online, now: now) == 0)
        // Dönem başı yeni ızgaraya onarıldı.
        #expect(storage.readPeriodStart() == newAnchor)
    }
}

// MARK: - Senkron servisi

@Suite("Kota senkronu", .serialized)
struct QuotaSyncServiceTests {

    @Test("Oturum jetonu yoksa istek hiç yapılmıyor")
    func withoutTokenNoRequest() async throws {
        let bodies = BodyRecorder()
        MockURLProtocol.setHandler { request in
            bodies.append(bodyData(request))
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    okResponse(offlineBalance: 0, offlineAccepted: 0, onlineBalance: 0, onlineAccepted: 0))
        }
        defer { MockURLProtocol.setHandler(nil) }

        let (quota, _) = makeQuota()
        try quota.deductUsage(durationSeconds: 60, lane: .offline, now: epoch)
        let service = makeService(quota: quota, token: nil)

        let outcome = await service.sync(now: epoch)

        #expect(outcome == .unauthenticated)
        // Jeton yokken ağa hiç çıkılmadığını GÖVDE sayısı kanıtlıyor;
        // yalnızca sonuca bakmak, isteğin atılıp sonra atılmamış sayılması
        // durumunu ayırt etmezdi.
        #expect(bodies.decoded().isEmpty)
    }

    @Test("Başarılı senkron sunucu bakiyesini uyguluyor")
    func successAppliesServerBalance() async throws {
        MockURLProtocol.setHandler { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
             okResponse(offlineBalance: 900, offlineAccepted: 300,
                        onlineBalance: 600, onlineAccepted: 0))
        }
        defer { MockURLProtocol.setHandler(nil) }

        let (quota, _) = makeQuota()
        try quota.deductUsage(durationSeconds: 300, lane: .offline, now: epoch)

        let service = makeService(quota: quota)
        let outcome = await service.sync(now: epoch)

        #expect(outcome == .synced(reportedSeconds: 300))
        #expect(quota.getRemainingSeconds(.offline, now: epoch) == 900)
        #expect(quota.unreportedSeconds(.offline) == 0)
    }

    @Test("Gönderilen sayaç KÜMÜLATİF, delta değil")
    func reportsCumulativeCounter() async throws {
        // Bu testin koruduğu şey tasarımın kendisi. `CloudHTTP` 429/5xx'te
        // kendiliğinden üç kez deniyor; delta gönderilseydi aynı harcama
        // birden çok kez düşerdi. Kümülatif sayaçta tekrar zararsız.
        let bodies = BodyRecorder()
        MockURLProtocol.setHandler { request in
            bodies.append(bodyData(request))
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    okResponse(offlineBalance: 900, offlineAccepted: 300,
                               onlineBalance: 600, onlineAccepted: 0))
        }
        defer { MockURLProtocol.setHandler(nil) }

        let (quota, _) = makeQuota()
        let service = makeService(quota: quota)

        try quota.deductUsage(durationSeconds: 300, lane: .offline, now: epoch)
        _ = await service.sync(now: epoch)

        try quota.deductUsage(durationSeconds: 120, lane: .offline, now: epoch)
        // Kısa devreyi aşmak için ileri bir an.
        _ = await service.sync(now: epoch.addingTimeInterval(120))

        let sent = bodies.decoded()
        #expect(sent.count == 2)
        #expect(sent.first?["offline"] == 300)
        // Delta olsaydı 120 olurdu; kümülatif olduğu için 420.
        #expect(sent.last?["offline"] == 420)
    }

    @Test("Kısa aralıkla ikinci çağrı kısa devre")
    func secondCallIsThrottled() async throws {
        MockURLProtocol.setHandler { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
             okResponse(offlineBalance: 900, offlineAccepted: 300,
                        onlineBalance: 600, onlineAccepted: 0))
        }
        defer { MockURLProtocol.setHandler(nil) }

        let (quota, _) = makeQuota()
        try quota.deductUsage(durationSeconds: 300, lane: .offline, now: epoch)
        let service = makeService(quota: quota)

        _ = await service.sync(now: epoch)
        // Ağ durumu metroda saniyede birkaç kez değişiyor; her dalgalanma bir
        // istek üretseydi sunucuyu biz döverdik.
        let second = await service.sync(now: epoch.addingTimeInterval(5))
        #expect(second == .throttled)
    }

    @Test("Bildirilecek bir şey yoksa ve tazeyse istek yapılmıyor")
    func nothingToReportSkips() async throws {
        MockURLProtocol.setHandler { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
             okResponse(offlineBalance: 1_200, offlineAccepted: 0,
                        onlineBalance: 600, onlineAccepted: 0))
        }
        defer { MockURLProtocol.setHandler(nil) }

        let (quota, _) = makeQuota()
        let service = makeService(quota: quota)

        // İlk senkron her zaman yapılıyor (hiç konuşulmamış).
        _ = await service.sync(now: epoch)
        // Tüketim yok ve tazeleme aralığı dolmadı.
        let second = await service.sync(now: epoch.addingTimeInterval(120))
        #expect(second == .upToDate)
    }

    @Test("Başarısız senkron sayaca dokunmuyor")
    func failureLeavesCounterIntact() async throws {
        // 401 yeniden DENENMEYEN bir kod; testi hızlı tutuyor ve asıl
        // iddiayı da bozmuyor.
        MockURLProtocol.setHandler { request in
            (HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!,
             Data("{}".utf8))
        }
        defer { MockURLProtocol.setHandler(nil) }

        let (quota, _) = makeQuota()
        try quota.deductUsage(durationSeconds: 300, lane: .offline, now: epoch)
        let service = makeService(quota: quota)

        let outcome = await service.sync(now: epoch)
        guard case .failed = outcome else {
            Issue.record("Başarısız senkron .failed dönmeliydi: \(outcome)")
            return
        }

        // Kayıp yok: bir sonraki denemede aynı değer gidecek.
        #expect(quota.unreportedSeconds(.offline) == 300)
        #expect(quota.consumedTotalSeconds(.offline) == 300)
    }

    @Test("Proxy rotası yokken servis kurulmuyor")
    @MainActor
    func noProxyMeansNoService() {
        // Bugünkü durum bu: `AuraCloudProxyBaseURL` tanımlı değil. Servis nil
        // dönüyor, sayaç birikmeye devam ediyor ve sunucu geldiğinde tek
        // senkronla geçmiş tüketim de bildiriliyor.
        let (quota, _) = makeQuota()
        #expect(QuotaSyncService.makeDefault(quota: quota, route: .userProvidedKey) == nil)
    }

    @Test("Senkron Keychain'deki kurulum kimliğini gönderiyor")
    func sendsPersistentInstallationID() async throws {
        // Eskiden `identifierForVendor` gidiyordu: yeniden kurulumda değişiyor,
        // Keychain'deki sayaç ise kalıyordu. Kimlik artık sayaçla aynı depoda.
        let bodies = BodyRecorder()
        MockURLProtocol.setHandler { request in
            bodies.append(bodyData(request))
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    okResponse(offlineBalance: 900, offlineAccepted: 300,
                               onlineBalance: 600, onlineAccepted: 0))
        }
        defer { MockURLProtocol.setHandler(nil) }

        let (quota, _) = makeQuota()
        try quota.deductUsage(durationSeconds: 300, lane: .offline, now: epoch)

        let store = InMemoryCredentialStore()
        store.setSessionToken("oturum-jetonu")
        let service = QuotaSyncService(
            quota: quota,
            baseURL: URL(string: "https://proxy.auravoice.test")!,
            store: store,
            session: MockURLProtocol.makeSession(),
            installationID: QuotaInstallationID(
                storage: InMemoryInstallationIDStorage(id: "kurulum-123"),
                generate: { "OLMAMALI" }
            )
        )

        let outcome = await service.sync(now: epoch)

        #expect(outcome == .synced(reportedSeconds: 300))
        // Saklı kimlik gitti; üretici hiç çağrılmadı.
        #expect(bodies.deviceIds() == ["kurulum-123"])
    }

    @Test("Kurulum kimliği okunamıyorsa istek yapılmıyor ve sayaç duruyor")
    func unreadableInstallationIDSkipsRequest() async throws {
        // Kilitli Keychain'de geçici bir kimlikle gitmek, aynı sayacı sunucuya
        // yeni bir cihaz adıyla göstermek olurdu.
        let bodies = BodyRecorder()
        MockURLProtocol.setHandler { request in
            bodies.append(bodyData(request))
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    okResponse(offlineBalance: 900, offlineAccepted: 300,
                               onlineBalance: 600, onlineAccepted: 0))
        }
        defer { MockURLProtocol.setHandler(nil) }

        let (quota, _) = makeQuota()
        try quota.deductUsage(durationSeconds: 300, lane: .offline, now: epoch)

        let idStorage = InMemoryInstallationIDStorage(readsFail: true)
        let store = InMemoryCredentialStore()
        store.setSessionToken("oturum-jetonu")
        let service = QuotaSyncService(
            quota: quota,
            baseURL: URL(string: "https://proxy.auravoice.test")!,
            store: store,
            session: MockURLProtocol.makeSession(),
            installationID: QuotaInstallationID(storage: idStorage, generate: { "gecici" })
        )

        let outcome = await service.sync(now: epoch)

        guard case .failed = outcome else {
            Issue.record("Okunamayan kimlikte senkron .failed dönmeliydi: \(outcome)")
            return
        }
        #expect(bodies.deviceIds().isEmpty)
        #expect(quota.unreportedSeconds(.offline) == 300)
        // Okunamayan depoya yeni kimlik YAZILMADI.
        idStorage.setReadsFail(false)
        #expect(idStorage.readInstallationIDState() == .missing)
    }
}

// MARK: - Kurulum kimliği

@Suite("Kota kurulum kimliği")
struct QuotaInstallationIDTests {

    @Test("İlk çağrı üretip saklıyor, sonrakiler aynısını dönüyor")
    func generatesOnceThenReuses() {
        let storage = InMemoryInstallationIDStorage()

        let first = QuotaInstallationID(storage: storage, generate: { "kurulum-A" })
        #expect(first.resolve() == "kurulum-A")

        // Yeniden kurulumun benzeri: yeni bir örnek, AYNI depo. Üretici farklı
        // değer verse de saklı kimlik dönmeli.
        let second = QuotaInstallationID(storage: storage, generate: { "kurulum-B" })
        #expect(second.resolve() == "kurulum-A")
        #expect(storage.readInstallationIDState() == .found("kurulum-A"))
    }

    @Test("Okunamayan depoda yeni kimlik üretilmiyor")
    func unreadableDoesNotGenerate() {
        let storage = InMemoryInstallationIDStorage(id: "kurulum-A", readsFail: true)
        let identity = QuotaInstallationID(storage: storage, generate: { "kurulum-B" })

        #expect(identity.resolve() == nil)

        // Kilit açılınca eski kimlik yerinde.
        storage.setReadsFail(false)
        #expect(identity.resolve() == "kurulum-A")
    }

    @Test("Saklanamayan kimlik döndürülmüyor")
    func unwritableReturnsNil() {
        // Saklanamayan kimlik bir sonraki çağrıda yine değişirdi; sunucu her
        // senkronda "yeni cihaz" görürdü.
        let storage = InMemoryInstallationIDStorage(writesFail: true)
        let identity = QuotaInstallationID(storage: storage, generate: { "kurulum-A" })

        #expect(identity.resolve() == nil)
        #expect(storage.readInstallationIDState() == .missing)
    }

    @Test("Eklemeyi kaybeden çağrı öbürünün kimliğini benimsiyor")
    func losingInsertAdoptsExisting() {
        // İlk okuma "yok" dedi, ama ekleme anında başka bir çağrı kimliği
        // yazmıştı. Kendi ürettiğini değil, saklı olanı dönmeli.
        let storage = RacingInstallationIDStorage(winner: "kurulum-kazanan")
        let identity = QuotaInstallationID(storage: storage, generate: { "kurulum-kaybeden" })

        #expect(identity.resolve() == "kurulum-kazanan")
    }
}

/// İlk okumada boş görünen, eklemeyi ise "zaten var" diye reddeden depo —
/// iki eşzamanlı ilk çağrının yarışını taklit ediyor.
private final class RacingInstallationIDStorage: InstallationIDStorage, @unchecked Sendable {

    private let lock = NSLock()
    private let winner: String
    private var reads = 0

    init(winner: String) {
        self.winner = winner
    }

    func readInstallationIDState() -> InstallationIDReadState {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        return reads == 1 ? .missing : .found(winner)
    }

    func insertInstallationID(_ id: String) -> Bool {
        false
    }
}

// MARK: - Test yardımcı tipleri

/// Gövdeleri kaydeden, kilitli kutu. Handler `@Sendable` olduğu için şart.
private final class BodyRecorder: @unchecked Sendable {

    private let lock = NSLock()
    private var bodies: [Data] = []

    func append(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        bodies.append(data)
    }

    /// Her gövdeden havuz başına `consumedSeconds` değerini çıkarır.
    func decoded() -> [[String: Double]] {
        lock.lock(); defer { lock.unlock() }
        return bodies.compactMap { data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            var out: [String: Double] = [:]
            for lane in ["offline", "online"] {
                if let laneObject = object[lane] as? [String: Any],
                   let seconds = laneObject["consumedSeconds"] as? Double {
                    out[lane] = seconds
                }
            }
            return out
        }
    }

    /// Her gövdedeki `deviceId`.
    func deviceIds() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return bodies.compactMap { data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return object["deviceId"] as? String
        }
    }
}
