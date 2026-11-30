//
//  QuotaSyncService.swift
//  AuraVoice
//
//  Çevrimdışı harcanan dakikaların sunucuyla uzlaştırılması.
//
//  SORUN: Cihaz içi işleme sunucuya HİÇ uğramıyor. Uçaktaki kullanıcı kayıt
//  alıp özet çıkarıyor, dakikası cihazda düşüyor ve sunucu bundan haberdar
//  olmuyor. Bağlantı geri geldiğinde iki taraf ayrışmış oluyor: sunucu hâlâ
//  eski bakiyeyi biliyor.
//
//  ÇÖZÜM: Cihaz DELTA değil KİLOMETRE SAYACI bildiriyor — "şu havuzda bugüne
//  kadar toplam şu kadar saniye harcadım". Sunucu `verilen − bildirilen`
//  hesabını yapıp gerçek bakiyeyi geri yolluyor.
//
//  NEDEN SAYAÇ, NEDEN DELTA DEĞİL: `CloudHTTP` 408/409/429/5xx kodlarında
//  kendiliğinden üç kez deniyor. "12 dakika harcadım" iki kez ulaşırsa 24
//  dakika düşerdi; yanıt kaybolursa hiç düşmezdi. Kümülatif sayaçta tekrar
//  zararsız: sunucu gördüğü en yüksek değeri saklıyor. Aynı desen bilet
//  defterinde de var (`TicketLedger.highWaterMillis`).
//
//  KAPSAM: Bu servis kota İNFAZ ETMİYOR, uzlaştırıyor. İnfaz cihazda kalmak
//  zorunda çünkü cihaz içi mod ağsız çalışıyor ve soracak kimse yok.
//
//  KİMLİK: `deviceId` Keychain'deki kurulum kimliği (`QuotaInstallationID`),
//  sayaçla aynı ömürde. Sayaç yeniden kurulumda kalırken kimliğin değişmesi
//  sunucuya aynı tüketimi iki "cihaz" altında gösterirdi.
//
//  BİLET DAKİKASI senkrona GİRMİYOR: istekte bozdurulan biletler yok ve
//  `QuotaManager.apply` sunucu bakiyesini yalnızca PLAN kovasına yazıyor.
//
//  Sunucu tarafı sözleşmesi: PROXY-SOZLESMESI.md §5.3.
//

import Foundation

// MARK: - Sonuç

public enum QuotaSyncOutcome: Sendable, Equatable {

    /// Sunucu durumu alındı ve uygulandı.
    case synced(reportedSeconds: Double)
    /// Bildirilecek bir şey yoktu ve tazeleme zamanı da gelmemişti.
    case upToDate
    /// Proxy adresi tanımlı değil — sunucu henüz yok. Sayaç birikmeye devam eder.
    case unavailable
    /// Oturum jetonu yok. Kullanıcı hesabına bağlanmadan senkron yapılamıyor.
    case unauthenticated
    /// Deneme yapıldı ve başarısız oldu. Sayaç duruyor, bir sonraki denemede
    /// aynı değer gidecek — kayıp yok.
    ///
    /// Taşıdığı metin TEŞHİS amaçlı, arayüz metni değil: senkron arka plan işi
    /// ve sonucu kullanıcıya gösterilmiyor. Bu yüzden çevrilmiyor — görünmeyen
    /// bir metni sekiz dile dağıtmak katalogda ölü anahtar bırakırdı. Gün
    /// gelir de ekrana çıkarsa çevrilmesi gereken yer burası olur.
    case failed(String)
    /// Çok sık denendi; kısa devre.
    case throttled
}

// MARK: - Aktarım sözleşmesi

/// `POST {taban}/v1/quota/sync` gövdesi.
struct QuotaSyncRequest: Encodable {

    struct LaneReport: Encodable {
        /// Kümülatif — delta değil. Tekrar gönderilmesi zararsız.
        let consumedSeconds: Double
    }

    let deviceId: String
    let offline: LaneReport
    let online: LaneReport
    /// Cihazın bildiği dönem başlangıcı. Sunucu kendi dönemiyle çelişirse
    /// kendi değerini yolluyor ve cihaz onu benimsiyor.
    let periodStartMs: Int64?
}

/// Sunucu yanıtı.
struct QuotaSyncResponse: Decodable {

    struct LaneState: Decodable {
        let balanceSeconds: Double
        /// Sunucunun aldığını onayladığı sayaç değeri. Gönderdiğimizden
        /// büyük gelirse `QuotaManager.apply` kırpıyor.
        let acceptedConsumedSeconds: Double
        let planMinutes: Double
    }

    let offline: LaneState
    let online: LaneState
    let periodStartMs: Int64

    func serverState() -> QuotaServerState {
        QuotaServerState(
            offline: QuotaLaneState(
                balanceSeconds: offline.balanceSeconds,
                acceptedConsumedSeconds: offline.acceptedConsumedSeconds,
                planMinutes: offline.planMinutes
            ),
            online: QuotaLaneState(
                balanceSeconds: online.balanceSeconds,
                acceptedConsumedSeconds: online.acceptedConsumedSeconds,
                planMinutes: online.planMinutes
            ),
            periodStart: Date(timeIntervalSince1970: Double(periodStartMs) / 1000)
        )
    }
}

// MARK: - Servis

public actor QuotaSyncService {

    /// İki deneme arasındaki en kısa süre.
    ///
    /// Ağ izleyicisi metroda, asansörde, otel Wi-Fi'ında saniyede birkaç kez
    /// durum değiştirebiliyor. Kısa devre olmasaydı her dalgalanma bir istek
    /// üretirdi.
    public static let minimumAttemptInterval: TimeInterval = 60

    /// Bildirilecek bir şey olmasa bile sunucuya uğrama aralığı.
    ///
    /// Yalnızca tüketim olduğunda senkronlansaydı, cihaz içi dakikasını hiç
    /// kullanmayan bir kullanıcı abonelik yenilemesini ya da plan değişikliğini
    /// hiç görmezdi.
    public static let refreshInterval: TimeInterval = 60 * 60

    /// `deviceId`nin nereden geldiği.
    ///
    /// Üretimde Keychain'deki kurulum kimliği (`QuotaInstallationID`): sayaçla
    /// aynı ömre sahip olduğu için yeniden kurulumda DEĞİŞMİYOR. Eskiden
    /// `identifierForVendor` gönderiliyordu; o yeniden kurulumda değişirken
    /// Keychain'deki sayaç kalıyordu ve sunucu aynı ömür boyu tüketimi "yeni
    /// cihaz" altında ikinci kez görüyordu. Sabit değer yalnızca testler için.
    private enum DeviceIdSource: Sendable {
        case fixed(String)
        case installation(QuotaInstallationID)
    }

    private let quota: QuotaManager
    private let baseURL: URL
    private let store: any CloudCredentialStore
    private let session: URLSession
    private let deviceIdSource: DeviceIdSource

    private var lastAttempt: Date?
    private var lastSuccess: Date?

    /// Sabit kimlikli kurulum — testler kullanıyor.
    public init(
        quota: QuotaManager,
        baseURL: URL,
        store: any CloudCredentialStore,
        session: URLSession = .shared,
        deviceId: String
    ) {
        self.quota = quota
        self.baseURL = baseURL
        self.store = store
        self.session = session
        self.deviceIdSource = .fixed(deviceId)
    }

    /// Kalıcı kurulum kimlikli kurulum — üretim yolu (`makeDefault`).
    ///
    /// Kimlik kurulumda değil HER SENKRONDA çözülüyor: uygulama cihaz kilitliyken
    /// arka planda açılmışsa Keychain o an okunamıyor; kurulumda okunup
    /// bir kez kaçırılsaydı servis ömrü boyunca kimliksiz kalırdı.
    public init(
        quota: QuotaManager,
        baseURL: URL,
        store: any CloudCredentialStore,
        session: URLSession = .shared,
        installationID: QuotaInstallationID
    ) {
        self.quota = quota
        self.baseURL = baseURL
        self.store = store
        self.session = session
        self.deviceIdSource = .installation(installationID)
    }

    /// Uygulamanın varsayılan kurulumu.
    ///
    /// Proxy rotası yoksa `nil` dönüyor — sunucu henüz yok demektir ve
    /// uygulama çalışmaya devam eder. Sayaç birikmeye devam ettiği için
    /// sunucu geldiğinde tek bir senkronla geçmiş tüketim de bildiriliyor.
    ///
    /// `deviceId` artık `DeviceSubject.current()` (identifierForVendor) DEĞİL,
    /// Keychain'deki kurulum kimliği. Bilet konusu `DeviceSubject` olarak kaldı;
    /// değişen yalnızca senkronun kimliği.
    @MainActor
    public static func makeDefault(
        quota: QuotaManager = .shared,
        route: CloudRoute = .makeDefault(),
        store: any CloudCredentialStore = KeychainCredentialStore(),
        session: URLSession = .shared,
        installationID: QuotaInstallationID = QuotaInstallationID()
    ) -> QuotaSyncService? {
        guard case let .proxy(baseURL) = route else { return nil }
        return QuotaSyncService(
            quota: quota,
            baseURL: baseURL,
            store: store,
            session: session,
            installationID: installationID
        )
    }

    /// `nil` → kimlik şu an güvenilir biçimde bilinmiyor; senkron yapılmamalı.
    private func resolveDeviceId() -> String? {
        switch deviceIdSource {
        case .fixed(let id):
            return id
        case .installation(let installation):
            return installation.resolve()
        }
    }

    // MARK: Senkron

    @discardableResult
    public func sync(now: Date = Date(), force: Bool = false) async -> QuotaSyncOutcome {

        if !force, let lastAttempt, now.timeIntervalSince(lastAttempt) < Self.minimumAttemptInterval {
            return .throttled
        }

        let hasUsage = quota.hasUnreportedUsage()
        let isStale = lastSuccess.map { now.timeIntervalSince($0) >= Self.refreshInterval } ?? true
        guard force || hasUsage || isStale else { return .upToDate }

        guard let token = store.sessionToken(), !token.isEmpty else {
            return .unauthenticated
        }

        lastAttempt = now

        // Kimlik okunamıyorsa (kilitli Keychain) ya da saklanamıyorsa sunucuya
        // GİDİLMİYOR. Geçici bir kimlikle gitmek, sunucuya aynı sayacı yeni
        // bir cihaz adıyla göstermek olurdu. Sayaç kümülatif: bekleyen tüketim
        // bir sonraki denemede kayıpsız gidiyor. Metin teşhis amaçlı (bkz.
        // `QuotaSyncOutcome.failed`), arayüze çıkmıyor.
        guard let deviceId = resolveDeviceId() else {
            return .failed("Kurulum kimliği okunamadı.")
        }

        // Sayaç İSTEKTEN ÖNCE okunuyor; yanıt yoldayken kullanıcı kayıt
        // yapabilir ve o tüketim bu raporun dışında kalır. `QuotaManager.apply`
        // aradaki farkı ayrıca düşüyor.
        let offlineConsumed = quota.consumedTotalSeconds(.offline)
        let onlineConsumed = quota.consumedTotalSeconds(.online)
        let reported = quota.unreportedSeconds(.offline) + quota.unreportedSeconds(.online)

        let body = QuotaSyncRequest(
            deviceId: deviceId,
            offline: .init(consumedSeconds: offlineConsumed),
            online: .init(consumedSeconds: onlineConsumed),
            periodStartMs: quota.periodStart(now: now).map {
                Int64($0.timeIntervalSince1970 * 1000)
            }
        )

        guard let encoded = try? JSONEncoder().encode(body) else {
            return .failed("Senkron isteği hazırlanamadı.")
        }

        // Sağlayıcı geçişi ve kurumsal uç noktalarla AYNI birleştirici: taban
        // adres "/" ile bitse ya da alt yolu olsa da sonuç tek eğik çizgili.
        var request = URLRequest(url: CloudRequestBuilder.url(base: baseURL, appending: ["v1/quota/sync"]))
        request.httpMethod = "POST"
        request.httpBody = encoded
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        do {
            let data = try await CloudHTTP.perform(request, session: session, provider: "AuraVoice")
            let decoded = try JSONDecoder().decode(QuotaSyncResponse.self, from: data)

            // GÖNDERİLEN sayaçlar da veriliyor: sunucunun onayı bunlara
            // kırpılıyor. Şimdiki sayaca kırpılsaydı, yanıt yoldayken yapılan
            // harcama hatalı bir yanıtla "bildirildi" sayılıp kaybolurdu.
            let sent = QuotaReportedUsage(
                offlineConsumedSeconds: offlineConsumed,
                onlineConsumedSeconds: onlineConsumed
            )
            guard quota.apply(decoded.serverState(), reported: sent, now: now) else {
                return .failed(AuraError.quotaStorageUnavailable.errorDescription ?? "")
            }

            lastSuccess = now
            return .synced(reportedSeconds: reported)

        } catch is DecodingError {
            return .failed("Sunucu yanıtı çözümlenemedi.")
        } catch {
            // Sayaca DOKUNULMUYOR: bir sonraki denemede aynı değer gidecek.
            // Kümülatif olmasının asıl faydası burada.
            return .failed((error as? AuraError)?.errorDescription ?? error.localizedDescription)
        }
    }
}
