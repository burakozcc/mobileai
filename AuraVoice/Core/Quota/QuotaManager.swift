//
//  QuotaManager.swift
//  AuraVoice
//
//  Dakika bakiyesi yönetimi — İKİ AYRI HAVUZ.
//
//  Cihaz içi işleme ile bulut işleme bize aynı şeye mal olmuyor: birincisinin
//  marjinal maliyeti sıfır (kullanıcının kendi işlemcisi), ikincisi her dakika
//  için sağlayıcıya ödenen gerçek para. Tek havuz bu farkı gizliyordu ve iki
//  yanlış sonuç doğuruyordu: bulut dakikasını bitiren kullanıcı Zero-Cloud
//  modunu da kaybediyor, cihaz içinde çalışan kullanıcı ise bize hiçbir
//  maliyeti olmayan bir işlem için ücretli kotasını yakıyordu.
//
//  Bu yüzden bakiye `QuotaLane` başına tutuluyor. Ortak kalan tek şey DÖNEM:
//  iki havuz da aynı anda, aynı takvim sınırında yenileniyor — kullanıcının
//  aklında iki farklı yenileme tarihi tutmasını istemiyoruz.
//
//  HER HAVUZDA İKİ KOVA var: PLAN kovası ve EK kova.
//
//  · Plan kovası aylık dakika. Dönem sınırında plan değerine EŞİTLENİR
//    (birikmez), plan değişince iki plan arasındaki fark kadar oynar,
//    senkronda sunucunun dediği yazılır.
//  · Ek kova imzalı biletle gelen dakika (`addMinutes`). Yenileme, plan
//    değişimi ve senkron ona DOKUNMAZ; yalnızca harcandıkça azalır.
//
//  İkisi tek alanda dururken ayın 29'unda bozdurulan 45 dakikalık bilet, iki
//  gün sonraki yenilemede plan değerinin üzerine yazılıp siliniyordu. Düşüm
//  önce plan kovasından yapılıyor: o zaten dönem sonunda yanacak, kalıcı olan
//  ek dakika en son harcanmalı.
//
//  AYNI KAYIT İKİ KEZ FATURALANMIYOR: `deductUsageOnce` faturalanan kaydın
//  anahtarını sınırlı bir Keychain defterine yazıyor (`BilledNoteLedger.swift`).
//  Sonuç üretilip not kalıcılaşmadan uygulama ölürse kullanıcı aynı kaydı
//  yeniden işliyor; ikinci başarılı işleme artık dakika düşmüyor.
//
//  Depolama enjekte edilebilir: üretimde Keychain, testte bellek içi. Bu ayrım
//  CI'da ortaya çıkan gerçek bir hatadan doğdu — eski sürüm `SecItemAdd`/
//  `SecItemUpdate` dönüş kodlarını yok sayıyordu, yazma başarısız olduğunda
//  kullanıcının bakiyesi sessizce sıfırlanıyordu.
//

import Foundation
import Security

// MARK: - Havuz köprüsü

/// `QuotaLane` App Group sınırındaki `SharedLaunchContract.swift` içinde
/// tanımlı (widget de havuz biliyor). `ProcessingMode` ise uzantı hedefine
/// girmiyor, bu yüzden köprü burada.
///
/// `ProcessingMode` kullanıcıya gösterilen SEÇİM, `QuotaLane` o seçimin
/// faturalandığı havuz. İkisi bugün birebir eşleşiyor ama aynı şey değiller:
/// bulut isteği cihaz içi motora düştüğünde seçim `online` kalır, düşülen
/// havuz `offline` olur — parayı harcamayan iş, para havuzunu da yakmamalı.
extension QuotaLane {

    public init(mode: ProcessingMode) {
        self = mode == .onlineCloudFast ? .online : .offline
    }
}

// MARK: - Depolama Sözleşmesi

public protocol QuotaStorage: Sendable {

    /// PLAN kovasının bakiyesi (saniye). Ek kova ayrı: `readTopUpSeconds`.
    func readBalanceSeconds(_ lane: QuotaLane) -> Double?
    /// `false` → yazma başarısız; çağıran bunu kullanıcıya yansıtmalı.
    @discardableResult func writeBalanceSeconds(_ seconds: Double, lane: QuotaLane) -> Bool

    /// Yürürlükteki planın o havuz için aylık dakikası. Yenilemede bakiye buna eşitleniyor.
    func readPlanMinutes(_ lane: QuotaLane) -> Double?
    @discardableResult func writePlanMinutes(_ minutes: Double, lane: QuotaLane) -> Bool

    /// Bu havuzda ŞİMDİYE KADAR harcanan toplam saniye — geri gitmeyen sayaç.
    ///
    /// Bakiyeden ayrı tutulmak zorunda: sunucuya bildirilecek olan şey bakiye
    /// DEĞİL, tüketim. Bakiye sunucunun verdiği ile cihazın harcadığının farkı
    /// ve o farkı sunucunun hesaplaması gerekiyor — cihazın söylediği bakiyeye
    /// güvenmek, kotayı cihazın beyanına bırakmak olurdu.
    func readConsumedSeconds(_ lane: QuotaLane) -> Double?
    @discardableResult func writeConsumedSeconds(_ seconds: Double, lane: QuotaLane) -> Bool

    /// Sunucunun ALDIĞINI ONAYLADIĞI sayaç değeri. Aradaki fark, henüz
    /// bildirilmemiş tüketim.
    func readSyncedConsumedSeconds(_ lane: QuotaLane) -> Double?
    @discardableResult func writeSyncedConsumedSeconds(_ seconds: Double, lane: QuotaLane) -> Bool

    func isBootstrapped() -> Bool
    @discardableResult func markBootstrapped() -> Bool

    /// İçinde bulunulan kota döneminin başlangıcı — İKİ HAVUZ İÇİN ORTAK.
    func readPeriodStart() -> Date?
    @discardableResult func writePeriodStart(_ date: Date) -> Bool

    /// Biletle gelen EK dakika kovası (saniye).
    ///
    /// Plan bakiyesinden ayrı duruyor çünkü ömürleri farklı: plan bakiyesi
    /// her dönem plan değerine eşitleniyor, ek dakika ise harcanana kadar
    /// kalıyor. Aynı alanda dururlarken yenileme bilet dakikasını siliyordu.
    func readTopUpSeconds(_ lane: QuotaLane) -> Double?
    @discardableResult func writeTopUpSeconds(_ seconds: Double, lane: QuotaLane) -> Bool

    /// Dönem ızgarasının ÇIPASI — ay sınırlarının hesaplandığı ilk tarih.
    ///
    /// `readPeriodStart` her yenilemede ilerliyor; sınırlar ondan türetilince
    /// 31 Ocak'ta başlayan dönem 28 Şubat'a kırpılıyor ve sonsuza kadar 28'de
    /// kalıyordu. Çıpa yenilemede DEĞİŞMİYOR; n. sınır her seferinde ondan
    /// hesaplanıyor (31 Oca → 28 Şub → 31 Mar).
    func readPeriodAnchor() -> Date?
    @discardableResult func writePeriodAnchor(_ date: Date) -> Bool
}

// MARK: - Keychain Uygulaması

public final class KeychainQuotaStorage: QuotaStorage {

    private let service: String
    // Anahtarlar havuz adıyla türetiliyor. Tek havuzlu sürümün anahtarları
    // (`remaining_seconds_balance`) bilerek KULLANILMIYOR: aynı isme iki farklı
    // anlam yüklemek, güncellenen bir cihazda bulut bakiyesini cihaz içi
    // bakiyesi sanmak demekti. Eski kayıt varsa öksüz kalıyor, zararsız.
    private let bootstrapKey = "free_grant_issued_v2"
    private let periodKey = "quota_period_start_epoch"
    private let anchorKey = "quota_period_anchor_epoch"

    public init(service: String = "com.auravoice.quota") {
        self.service = service
    }

    private func balanceKey(_ lane: QuotaLane) -> String { "remaining_seconds_\(lane.rawValue)_v2" }
    private func planKey(_ lane: QuotaLane) -> String { "plan_minutes_\(lane.rawValue)_v2" }
    private func consumedKey(_ lane: QuotaLane) -> String { "consumed_seconds_\(lane.rawValue)_v2" }
    private func syncedKey(_ lane: QuotaLane) -> String { "synced_consumed_\(lane.rawValue)_v2" }
    private func topUpKey(_ lane: QuotaLane) -> String { "topup_seconds_\(lane.rawValue)_v2" }

    public func readBalanceSeconds(_ lane: QuotaLane) -> Double? {
        readDouble(key: balanceKey(lane))
    }

    @discardableResult
    public func writeBalanceSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        let rounded = (max(0, seconds) * 1000).rounded() / 1000
        return writeDouble(rounded, key: balanceKey(lane))
    }

    public func readPlanMinutes(_ lane: QuotaLane) -> Double? {
        readDouble(key: planKey(lane))
    }

    @discardableResult
    public func writePlanMinutes(_ minutes: Double, lane: QuotaLane) -> Bool {
        writeDouble(max(0, minutes), key: planKey(lane))
    }

    public func readConsumedSeconds(_ lane: QuotaLane) -> Double? {
        readDouble(key: consumedKey(lane))
    }

    @discardableResult
    public func writeConsumedSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        writeDouble(max(0, seconds), key: consumedKey(lane))
    }

    public func readSyncedConsumedSeconds(_ lane: QuotaLane) -> Double? {
        readDouble(key: syncedKey(lane))
    }

    @discardableResult
    public func writeSyncedConsumedSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        writeDouble(max(0, seconds), key: syncedKey(lane))
    }

    public func readPeriodStart() -> Date? {
        guard let value = readDouble(key: periodKey) else { return nil }
        return Date(timeIntervalSince1970: value)
    }

    @discardableResult
    public func writePeriodStart(_ date: Date) -> Bool {
        writeDouble(date.timeIntervalSince1970, key: periodKey)
    }

    public func readTopUpSeconds(_ lane: QuotaLane) -> Double? {
        readDouble(key: topUpKey(lane))
    }

    @discardableResult
    public func writeTopUpSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        let rounded = (max(0, seconds) * 1000).rounded() / 1000
        return writeDouble(rounded, key: topUpKey(lane))
    }

    public func readPeriodAnchor() -> Date? {
        guard let value = readDouble(key: anchorKey) else { return nil }
        return Date(timeIntervalSince1970: value)
    }

    @discardableResult
    public func writePeriodAnchor(_ date: Date) -> Bool {
        writeDouble(date.timeIntervalSince1970, key: anchorKey)
    }

    public func isBootstrapped() -> Bool {
        read(key: bootstrapKey) != nil
    }

    @discardableResult
    public func markBootstrapped() -> Bool {
        write(Data([1]), key: bootstrapKey)
    }

    // MARK: Sayısal alanlar

    private func readDouble(key: String) -> Double? {
        guard let data = read(key: key),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        return Double(text)
    }

    @discardableResult
    private func writeDouble(_ value: Double, key: String) -> Bool {
        guard let data = "\(value)".data(using: .utf8) else { return false }
        return write(data, key: key)
    }

    // MARK: Keychain temel işlemleri

    private func read(key: String) -> Data? {
        var query = baseQuery(key: key)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            return item as? Data
        case errSecItemNotFound:
            return nil
        default:
            print("[AuraVoice] Keychain okuma hatası (\(key)): \(Self.describe(status))")
            return nil
        }
    }

    @discardableResult
    private func write(_ data: Data, key: String) -> Bool {
        let query = baseQuery(key: key)
        let existing = SecItemCopyMatching(query as CFDictionary, nil)

        let status: OSStatus
        if existing == errSecSuccess {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        } else {
            var insert = query
            insert[kSecValueData as String] = data
            status = SecItemAdd(insert as CFDictionary, nil)
        }

        guard status == errSecSuccess else {
            // Eskiden bu satır yoktu: hata yutulunca bakiye sessizce kayboluyordu.
            print("[AuraVoice] Keychain yazma hatası (\(key)): \(Self.describe(status))")
            return false
        }
        return true
    }

    private func baseQuery(key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            // Cihaz ilk açılıştan sonra kilitliyken de okunabilsin (arka plan
            // işleme), ama yedeklerle başka cihaza taşınmasın.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
    }

    private static func describe(_ status: OSStatus) -> String {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "bilinmeyen"
        return "\(status) (\(message))"
    }
}

// MARK: - Bellek İçi Uygulama (test / önizleme)

public final class InMemoryQuotaStorage: QuotaStorage, @unchecked Sendable {

    private let lock = NSLock()
    private var balances: [QuotaLane: Double]
    private var plans: [QuotaLane: Double]
    private var consumed: [QuotaLane: Double] = [:]
    private var syncedConsumed: [QuotaLane: Double] = [:]
    private var topUps: [QuotaLane: Double]
    private var bootstrapped: Bool
    private var periodStart: Date?
    private var periodAnchor: Date?

    public init(
        offlineSeconds: Double? = nil,
        onlineSeconds: Double? = nil,
        bootstrapped: Bool = false,
        periodStart: Date? = nil,
        offlinePlanMinutes: Double? = nil,
        onlinePlanMinutes: Double? = nil,
        offlineTopUpSeconds: Double? = nil,
        onlineTopUpSeconds: Double? = nil,
        periodAnchor: Date? = nil
    ) {
        // Sözlüğe `nil` atamak anahtarı SİLİYOR; "yazılmamış" ile "sıfır"
        // arasındaki fark böyle korunuyor. Kurulum (`bootstrapIfNeeded`)
        // yalnızca yazılmamış havuza hediye veriyor.
        var balances: [QuotaLane: Double] = [:]
        balances[.offline] = offlineSeconds
        balances[.online] = onlineSeconds
        self.balances = balances

        var plans: [QuotaLane: Double] = [:]
        plans[.offline] = offlinePlanMinutes
        plans[.online] = onlinePlanMinutes
        self.plans = plans

        var topUps: [QuotaLane: Double] = [:]
        topUps[.offline] = offlineTopUpSeconds
        topUps[.online] = onlineTopUpSeconds
        self.topUps = topUps

        self.bootstrapped = bootstrapped
        self.periodStart = periodStart
        self.periodAnchor = periodAnchor
    }

    /// İki havuza da aynı değeri koyan kısayol — havuz ayrımını sınamayan
    /// testler bununla tek satırda kuruluyor.
    public convenience init(
        initialSeconds: Double,
        bootstrapped: Bool = false,
        periodStart: Date? = nil,
        planMinutes: Double? = nil
    ) {
        self.init(
            offlineSeconds: initialSeconds,
            onlineSeconds: initialSeconds,
            bootstrapped: bootstrapped,
            periodStart: periodStart,
            offlinePlanMinutes: planMinutes,
            onlinePlanMinutes: planMinutes
        )
    }

    public func readBalanceSeconds(_ lane: QuotaLane) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return balances[lane]
    }

    @discardableResult
    public func writeBalanceSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        lock.lock(); defer { lock.unlock() }
        balances[lane] = max(0, seconds)
        return true
    }

    public func readPlanMinutes(_ lane: QuotaLane) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return plans[lane]
    }

    public func readConsumedSeconds(_ lane: QuotaLane) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return consumed[lane]
    }

    @discardableResult
    public func writeConsumedSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        lock.lock(); defer { lock.unlock() }
        consumed[lane] = max(0, seconds)
        return true
    }

    public func readSyncedConsumedSeconds(_ lane: QuotaLane) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return syncedConsumed[lane]
    }

    @discardableResult
    public func writeSyncedConsumedSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        lock.lock(); defer { lock.unlock() }
        syncedConsumed[lane] = max(0, seconds)
        return true
    }

    @discardableResult
    public func writePlanMinutes(_ minutes: Double, lane: QuotaLane) -> Bool {
        lock.lock(); defer { lock.unlock() }
        plans[lane] = max(0, minutes)
        return true
    }

    public func isBootstrapped() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return bootstrapped
    }

    @discardableResult
    public func markBootstrapped() -> Bool {
        lock.lock(); defer { lock.unlock() }
        bootstrapped = true
        return true
    }

    public func readPeriodStart() -> Date? {
        lock.lock(); defer { lock.unlock() }
        return periodStart
    }

    @discardableResult
    public func writePeriodStart(_ date: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        periodStart = date
        return true
    }

    public func readTopUpSeconds(_ lane: QuotaLane) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return topUps[lane]
    }

    @discardableResult
    public func writeTopUpSeconds(_ seconds: Double, lane: QuotaLane) -> Bool {
        lock.lock(); defer { lock.unlock() }
        topUps[lane] = max(0, seconds)
        return true
    }

    public func readPeriodAnchor() -> Date? {
        lock.lock(); defer { lock.unlock() }
        return periodAnchor
    }

    @discardableResult
    public func writePeriodAnchor(_ date: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        periodAnchor = date
        return true
    }
}

// MARK: - Sunucu durumu

/// Sunucunun bir havuz için söylediği son söz.
public struct QuotaLaneState: Sendable, Equatable {

    /// Sunucunun hesapladığı PLAN bakiyesi. Cihazdaki ek dakika (bilet) bu
    /// sayının içinde değil ve `QuotaManager.apply` ona dokunmuyor.
    public let balanceSeconds: Double
    /// Sunucunun ALDIĞINI onayladığı tüketim sayacı değeri.
    ///
    /// Gönderdiğimiz değerden küçük olabilir (sunucu kısmen kabul etti) ama
    /// büyük olmamalı; `QuotaManager` büyük geleni kırpıyor.
    public let acceptedConsumedSeconds: Double
    public let planMinutes: Double

    public init(balanceSeconds: Double, acceptedConsumedSeconds: Double, planMinutes: Double) {
        self.balanceSeconds = balanceSeconds
        self.acceptedConsumedSeconds = acceptedConsumedSeconds
        self.planMinutes = planMinutes
    }
}

public struct QuotaServerState: Sendable, Equatable {

    public let offline: QuotaLaneState
    public let online: QuotaLaneState
    /// Dönem başlangıcı da sunucudan geliyor: cihaz saatine dayanan yerel
    /// yenilemenin açığını kapatan şey bu.
    public let periodStart: Date

    public init(offline: QuotaLaneState, online: QuotaLaneState, periodStart: Date) {
        self.offline = offline
        self.online = online
        self.periodStart = periodStart
    }

    public subscript(lane: QuotaLane) -> QuotaLaneState {
        lane == .online ? online : offline
    }
}

/// Senkron isteğinde sunucuya GÖNDERİLEN sayaç değerleri.
///
/// `QuotaManager.apply` onaylanan sayacı buna kırpıyor. İstek yoldayken
/// yapılan harcama bu değerlerin içinde değil; sunucu "şu kadarını aldım"
/// derken kendisine gönderilenden fazlasını kastedemez.
public struct QuotaReportedUsage: Sendable, Equatable {

    public let offlineConsumedSeconds: Double
    public let onlineConsumedSeconds: Double

    public init(offlineConsumedSeconds: Double, onlineConsumedSeconds: Double) {
        self.offlineConsumedSeconds = offlineConsumedSeconds
        self.onlineConsumedSeconds = onlineConsumedSeconds
    }

    public subscript(lane: QuotaLane) -> Double {
        lane == .online ? onlineConsumedSeconds : offlineConsumedSeconds
    }
}

// MARK: - Yönetici

/// `@unchecked Sendable`: değiştirilebilir durumun tamamı DEPODA ve ona giden
/// her oku-değiştir-yaz adımı `lock` altında. Sınıfın kendi alanlarının hepsi
/// `let`; "unchecked" yalnızca kilit alanı için.
public final class QuotaManager: @unchecked Sendable {

    /// Üretim yöneticisi. Faturalanmış kayıt defteri YALNIZCA burada bağlı:
    /// defter bakiyeyle aynı ömürde (Keychain) yaşamalı. Testlerin bellek içi
    /// bakiyesiyle Keychain'deki bir defteri eşlemek, bir testin faturaladığı
    /// kaydı başka bir testte "zaten ödendi" saymak olurdu.
    public static let shared = QuotaManager(
        storage: KeychainQuotaStorage(),
        billingLedger: KeychainBilledNoteLedgerStorage()
    )

    /// Ücretsiz planın AYLIK dakikaları.
    ///
    /// Cihaz içi rakamın büyük olması bilinçli: o dakikalar bize sağlayıcı
    /// faturası çıkarmıyor, bulut dakikası ise her biri için ödenen para.
    /// Rakamlar ürün kararı ve tek yerde duruyor — değiştirmek bu iki satırı
    /// düzenlemek demek; arayüz metinleri sayıyı buradan okuyup yerleştiriyor,
    /// çeviriye dokunmak gerekmiyor.
    public static let freeOfflineMinutes: Double = 20
    public static let freeOnlineMinutes: Double = 10

    public static func freeMinutes(_ lane: QuotaLane) -> Double {
        switch lane {
        case .offline: return freeOfflineMinutes
        case .online:  return freeOnlineMinutes
        }
    }

    /// İki plan dakikası bu kadar yakınsa AYNI plan sayılıyor. Değerler
    /// Keychain'e metin olarak yazılıp geri okunuyor; tam eşitlik aramak,
    /// yuvarlama farkını plan değişimi sanmak olurdu.
    private static let planTolerance: Double = 0.0001

    private let storage: any QuotaStorage
    private let calendar: Calendar

    /// Bakiye "oku → hesapla → yaz" ile değişiyor ve üç ayrı bağlamdan
    /// çağrılıyor: düşüm işleme yönlendiricisinin arka plan bağlamından,
    /// yenileme ana aktördeki tazelemeden, `apply` senkron aktöründen.
    /// Kilit olmadan uzun bir işlemenin bitişi ağın geri gelişiyle çakışınca
    /// ya düşüm ya da sunucunun bakiyesi sessizce kayboluyordu.
    ///
    /// KURAL: kilidi yalnızca `public` yöntemler alır; adı `Locked` ile biten
    /// yardımcılar kilidin ZATEN alındığını varsayar ve bir daha almaz.
    /// `NSLock` yeniden girilemez: aynı iş parçacığında ikinci `lock()`
    /// sonsuza kadar bekler.
    private let lock = NSLock()

    /// Aynı kaydın ikinci kez faturalanmasını engelleyen defter
    /// (`BilledNoteLedger.swift`). `nil` → tekilleştirme YOK, her başarılı
    /// düşüm faturalanır (bu sürümden önceki davranış).
    private let billingLedger: (any BilledNoteLedgerStorage)?

    /// - Parameter billingLedger: Varsayılanı `nil`: yalnızca `shared`
    ///   Keychain defteriyle kuruluyor. Varsayılan bellek içi bir defter
    ///   olsaydı aynı ses yolunu iki kez işleyen mevcut testler sessizce
    ///   ikinci düşümü kaybederdi.
    public init(
        storage: any QuotaStorage,
        calendar: Calendar = .current,
        billingLedger: (any BilledNoteLedgerStorage)? = nil
    ) {
        self.storage = storage
        self.calendar = calendar
        self.billingLedger = billingLedger
    }

    // MARK: Okuma

    /// Havuzda kullanılabilir toplam: plan kovası + ek kova.
    public func getRemainingSeconds(_ lane: QuotaLane, now: Date = Date()) -> Double {
        lock.lock(); defer { lock.unlock() }
        prepareLocked(now: now)
        return planBalanceLocked(lane) + topUpLocked(lane)
    }

    public func getRemainingMinutes(_ lane: QuotaLane, now: Date = Date()) -> Double {
        getRemainingSeconds(lane, now: now) / 60.0
    }

    public func canProcess(durationSeconds: Double, lane: QuotaLane, now: Date = Date()) -> Bool {
        getRemainingSeconds(lane, now: now) >= durationSeconds
    }

    /// Yürürlükteki planın o havuz için aylık dakikası. Plan yazılmamışsa ücretsiz plan.
    public func planMonthlyMinutes(_ lane: QuotaLane) -> Double {
        storage.readPlanMinutes(lane) ?? Self.freeMinutes(lane)
    }

    /// Ek kovada (biletle gelen, dönem sonunda yanmayan) kalan saniye.
    public func topUpSeconds(_ lane: QuotaLane) -> Double {
        max(0, storage.readTopUpSeconds(lane) ?? 0)
    }

    /// Bu havuzda şimdiye kadar harcanan toplam saniye. Geri gitmeyen sayaç.
    public func consumedTotalSeconds(_ lane: QuotaLane) -> Double {
        max(0, storage.readConsumedSeconds(lane) ?? 0)
    }

    /// Sunucuya henüz bildirilmemiş tüketim.
    ///
    /// Cihaz içi işleme sunucuya hiç uğramadığı için sunucu o havuzu ölçemiyor;
    /// tek kaynağı bu sayı. Bağlantı geldiğinde `QuotaSyncService` bunu
    /// bildiriyor ve sunucu gerçek bakiyeyi geri yolluyor.
    public func unreportedSeconds(_ lane: QuotaLane) -> Double {
        let synced = max(0, storage.readSyncedConsumedSeconds(lane) ?? 0)
        return max(0, consumedTotalSeconds(lane) - synced)
    }

    public func unreportedMinutes(_ lane: QuotaLane) -> Double {
        unreportedSeconds(lane) / 60.0
    }

    /// Herhangi bir havuzda bildirilmemiş tüketim var mı — senkron gerekli mi.
    public func hasUnreportedUsage() -> Bool {
        QuotaLane.allCases.contains { unreportedSeconds($0) > 0 }
    }

    /// İçinde bulunulan dönemin başlangıcı.
    ///
    /// Senkron bunu sunucuya gönderiyor ki sunucu kendi dönemiyle çelişkiyi
    /// görebilsin. Kurulum yapılmamışsa `nil`.
    public func periodStart(now: Date = Date()) -> Date? {
        lock.lock(); defer { lock.unlock() }
        bootstrapIfNeededLocked(now: now)
        guard let start = storage.readPeriodStart() else { return nil }
        let anchor = periodAnchorLocked(fallback: start)
        return Self.currentPeriodStart(anchor: anchor, now: now, calendar: calendar)
    }

    /// Bakiyenin bir sonraki yenileneceği an — paywall ve panel bunu gösteriyor.
    ///
    /// Havuz parametresi YOK: dönem ikisi için ortak. Havuz başına ayrı tarih
    /// olsaydı kullanıcı iki yenileme günü ezberlemek zorunda kalırdı.
    ///
    /// Yenilenen yalnızca PLAN kovası; ek kova bu tarihte değişmiyor.
    ///
    /// Hesap `now`dan DEĞİL, `max(now, dönemBaşı)`ndan yapılıyor. Yenileme
    /// ancak `currentPeriodStart > dönemBaşı` olunca oluyor; dönem başı
    /// `now`ın ilerisindeyse (saat dilimi kaymasında okuyan ızgaraya
    /// oturtulan sınır, ya da geri alınmış saat) `now`dan sonraki ilk sınırda
    /// dolum OLMUYOR. O tarihi göstermek widget'a ve paywall'a gerçekleşmeyecek
    /// bir yenileme vaat etmekti.
    public func nextRenewalDate(now: Date = Date()) -> Date? {
        lock.lock(); defer { lock.unlock() }
        bootstrapIfNeededLocked(now: now)
        guard let start = storage.readPeriodStart() else { return nil }
        let anchor = periodAnchorLocked(fallback: start)
        return Self.nextPeriodStart(anchor: anchor, now: max(now, start), calendar: calendar)
    }

    // MARK: Yazma

    public func deductUsage(durationSeconds: Double, lane: QuotaLane, now: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        try deductLocked(durationSeconds: durationSeconds, lane: lane, now: now)
    }

    // MARK: Tekilleştirilmiş faturalama

    /// Bu kayıt daha önce BAŞARIYLA faturalandı mı.
    ///
    /// Defter bağlı değilse ya da okunamıyorsa `false`: kanıtlanamayan bir "zaten
    /// ödendi" kararı kullanıcıya bedava işleme verirdi; belirsizlikte bu
    /// sürümden önceki davranışa (faturala) dönülüyor.
    public func hasBilled(_ billingKey: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return readBillingLedgerLocked()?.contains(billingKey) ?? false
    }

    /// `deductUsage` ile aynı düşüm, ama aynı `billingKey` için EN FAZLA BİR KEZ.
    ///
    /// Kontrol, defter yazımı ve düşüm TEK kilit altında: aynı notu iki
    /// ekran aynı anda bitirirse ikincisi defteri kesin olarak dolu görüyor.
    ///
    /// Sıra: önce defter, sonra bakiye. Düşüm hata verirse defter girdisi geri
    /// alınıyor — sonuç kullanıcıya verilmeyecek ve bir sonraki deneme
    /// faturalanmalı. Geri alma da yazılamazsa kullanıcı o kaydı bir kez
    /// bedava işler; depo arızasında kaybeden taraf biz olmalıyız (aynı ilke
    /// düşümdeki bakiye → sayaç sırasında, `deductLocked`).
    ///
    /// - Returns: Düşüm yapıldıysa `true`; kayıt daha önce faturalanmışsa
    ///   hiçbir şeye dokunmadan `false`.
    @discardableResult
    public func deductUsageOnce(
        durationSeconds: Double,
        lane: QuotaLane,
        billingKey: String,
        now: Date = Date()
    ) throws -> Bool {
        lock.lock(); defer { lock.unlock() }

        // Defter bağlı değilse ya da okunamıyorsa tekilleştirme yapılamaz:
        // düz düşüme dönülüyor ve okunamayan defterin ÜZERİNE YAZILMIYOR —
        // boş bir defter yazmak içindeki bütün girdileri silerdi.
        guard let billingLedger, let ledger = readBillingLedgerLocked() else {
            try deductLocked(durationSeconds: durationSeconds, lane: lane, now: now)
            return true
        }

        guard !ledger.contains(billingKey) else { return false }

        let recorded = writeBillingLedgerLocked(ledger.recording(billingKey), to: billingLedger)
        do {
            try deductLocked(durationSeconds: durationSeconds, lane: lane, now: now)
        } catch {
            if recorded {
                writeBillingLedgerLocked(ledger, to: billingLedger)
            }
            throw error
        }
        return true
    }

    /// Defter; yoksa boş, okunamıyor ya da çözülemiyorsa `nil`.
    private func readBillingLedgerLocked() -> BilledNoteLedger? {
        guard let billingLedger else { return nil }
        switch billingLedger.readBilledNotesState() {
        case .missing:
            return BilledNoteLedger()
        case .found(let data):
            return try? JSONDecoder().decode(BilledNoteLedger.self, from: data)
        case .unreadable:
            return nil
        }
    }

    @discardableResult
    private func writeBillingLedgerLocked(
        _ ledger: BilledNoteLedger,
        to billingLedger: any BilledNoteLedgerStorage
    ) -> Bool {
        guard let data = try? JSONEncoder().encode(ledger) else { return false }
        return billingLedger.writeBilledNotes(data)
    }

    /// Düşümün kendisi. Kilidin ALINMIŞ olduğunu varsayar.
    private func deductLocked(durationSeconds: Double, lane: QuotaLane, now: Date) throws {
        prepareLocked(now: now)

        let planBalance = planBalanceLocked(lane)
        let topUp = topUpLocked(lane)
        let available = planBalance + topUp
        guard available >= durationSeconds else {
            throw AuraError.insufficientQuota(
                requiredSeconds: durationSeconds,
                availableSeconds: available,
                lane: lane
            )
        }

        // ÖNCE plan kovası, yetmezse ek kova. Plan dakikası dönem sonunda
        // zaten yanacak; kalıcı olan ek dakikayı önce harcamak, kullanıcının
        // biletle aldığını boşa yakmak olurdu.
        let duration = max(0, durationSeconds)
        let fromPlan = min(planBalance, duration)
        let fromTopUp = max(0, duration - fromPlan)

        guard storage.writeBalanceSeconds(planBalance - fromPlan, lane: lane) else {
            throw AuraError.quotaStorageUnavailable
        }
        if fromTopUp > 0 {
            guard storage.writeTopUpSeconds(max(0, topUp - fromTopUp), lane: lane) else {
                // İkinci kova yazılamadı: çağıran hata alacak ve sonucu
                // kullanıcıya vermeyecek. Plan kovasındaki düşümü geri
                // alıyoruz ki sonuçsuz kalan iş için dakika da gitmesin.
                storage.writeBalanceSeconds(planBalance, lane: lane)
                throw AuraError.quotaStorageUnavailable
            }
        }

        // SIRA BİLİNÇLİ: önce bakiye, sonra sayaç.
        //
        // Sayaç yazılamazsa bu harcama sunucuya hiç bildirilmiyor; kullanıcı
        // dakikayı ödemiş oluyor ama biz alacağımızı kaybediyoruz. Ters sırada
        // olsaydı sayaç "harcandı" derken bakiye düşmemiş olurdu ve `guard`
        // hata fırlattığı için kullanıcı hem sonucunu hem dakikasını
        // kaybederdi. Depo arızalandığında kaybeden taraf biz olmalıyız.
        bumpConsumedLocked(duration, lane: lane)
    }

    /// Sayacı yalnızca İLERİ taşır — tasarımı gereği geri gitmiyor.
    private func bumpConsumedLocked(_ seconds: Double, lane: QuotaLane) {
        guard seconds > 0 else { return }
        storage.writeConsumedSeconds(consumedTotalSeconds(lane) + seconds, lane: lane)
    }

    /// Tek havuzun EK kovasına dakika ekler — imzalı bilet bunu çağırıyor.
    ///
    /// Plan kovasına değil ek kovaya: plan kovası her dönem plan değerine
    /// eşitleniyor ve oraya eklenen bilet dakikası ilk yenilemede silinirdi.
    @discardableResult
    public func addMinutes(_ minutes: Double, lane: QuotaLane, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        prepareLocked(now: now)
        return storage.writeTopUpSeconds(topUpLocked(lane) + (minutes * 60.0), lane: lane)
    }

    /// Abonelik değiştiğinde iki havuzun planını yazar.
    ///
    /// TEKRARLANABİLİR: plan dakikaları zaten bu değerlerdeyse HİÇBİR ŞEYE
    /// dokunmaz. Eskiden her çağrı iki havuzu tam plana doldurup dönemi
    /// bugüne taşıyordu; "Satın alımları geri yükle" de bunu çağırdığı için
    /// dakikası biten abone düğmeye basarak sınırsız dolum alabiliyordu.
    ///
    /// Plan DEĞİŞTİYSE bakiyenin ne olacağı dönemin başlayıp başlamadığına bağlı:
    ///
    /// - `startsNewPeriod == true` (SATIN ALMA): mağaza bugün yeni bir fatura
    ///   dönemi kesti ve kullanıcı o dönemin parasını ödedi. Bu, dönem
    ///   yenilemesiyle aynı olay; iki havuzun plan kovası da yeni planın TAM
    ///   değerine eşitleniyor. Eskiden burada da fark uygulanıyordu: ücretsiz
    ///   dakikasını bitirmiş (bakiye 0) kullanıcı Pro alınca 3000 yerine
    ///   3000 − 20 alıyordu, oysa ekrandaki mesaj tam plan sayısını vaat ediyor.
    /// - `startsNewPeriod == false` (GERİ YÜKLEME, dönem ortası değişim): yeni
    ///   bir dönem başlamadı; bakiye yeni plana eşitlenmiyor, iki plan
    ///   arasındaki FARK kadar oynuyor. Bu dönem harcanan dakika yeni planda
    ///   da harcanmış sayılıyor; yükseltme farkı ekliyor, iniş aynı farkı geri
    ///   alıyor (sıfırın altına inmeden) — git-gel yaparak dakika kazanılamıyor.
    ///
    /// Ek kova (bilet dakikası) plandan bağımsız; iki yolda da ona dokunulmuyor.
    ///
    /// Sıra: bakiye → plan → çıpa → dönem. Bakiye plandan ÖNCE, çünkü plan
    /// yazılıp bakiye yazılamasaydı tekrar deneme "plan zaten bu" deyip
    /// dakikayı hiç vermezdi; depo arızasında kaybeden kullanıcı olmamalı.
    /// Dönem en sonda: ondan önceki bir yazma düşerse dönem ilerlememeli.
    ///
    /// - Parameter startsNewPeriod: `false` → dönem ve çıpa yerinde kalır.
    ///   "Geri yükle" bunu kullanıyor: geri yüklenen abonelik zaten sürüyordu,
    ///   mağaza bugün yeni bir fatura dönemi BAŞLATMADI; dönemi bugüne taşımak
    ///   kullanıcının yenileme gününü sebepsiz kaydırırdı.
    @discardableResult
    public func setPlan(
        offlineMinutes: Double,
        onlineMinutes: Double,
        startsNewPeriod: Bool = true,
        now: Date = Date()
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }
        prepareLocked(now: now)

        // Sözlük değil DİZİ: sözlük üzerinde yineleme sırası belirsiz ve
        // yazma yarıda kaldığında hangi havuzun yazılmış olduğu çalıştırmadan
        // çalıştırmaya değişirdi.
        let requested: [(lane: QuotaLane, minutes: Double)] = [
            (lane: .offline, minutes: max(0, offlineMinutes)),
            (lane: .online, minutes: max(0, onlineMinutes))
        ]

        var changes: [(lane: QuotaLane, minutes: Double, deltaSeconds: Double)] = []
        for item in requested {
            let current = planMonthlyMinutes(item.lane)
            if abs(current - item.minutes) > Self.planTolerance {
                changes.append((
                    lane: item.lane,
                    minutes: item.minutes,
                    deltaSeconds: (item.minutes - current) * 60
                ))
            }
        }
        // Plan aynıysa HİÇBİR ŞEY yapılmıyor — satın alma yolunda da. Aynı
        // planı yeniden "satın almak" ya da geri yüklemek bedava dolum
        // vermemeli; tam dolum yalnızca gerçek bir plan değişiminin hakkı.
        guard !changes.isEmpty else { return true }

        guard startsNewPeriod else {
            for change in changes {
                let balance = max(0, planBalanceLocked(change.lane) + change.deltaSeconds)
                guard storage.writeBalanceSeconds(balance, lane: change.lane) else { return false }
                guard storage.writePlanMinutes(change.minutes, lane: change.lane) else { return false }
            }
            return true
        }

        // Yeni dönem: İKİ havuz da tam plan değerine — `renewIfNeededLocked`
        // ile aynı kural. Planı değişmeyen havuz da dolduruluyor, çünkü dönem
        // başı bugüne taşınıyor; doldurulmasaydı o havuzun bir sonraki dolumu
        // eski yenileme gününden yeni yenileme gününe ertelenmiş olurdu ve
        // kullanıcı ödediği dönemin dakikasını beklerdi. EŞİTLEME (artırma
        // değil) olduğu için yarıda kalan bir yazmanın tekrarı zararsız.
        for item in requested {
            guard storage.writeBalanceSeconds(item.minutes * 60, lane: item.lane) else { return false }
        }
        for change in changes {
            guard storage.writePlanMinutes(change.minutes, lane: change.lane) else { return false }
        }

        // Dönem yeni planın başladığı güne taşınıyor: mağaza faturayı bu
        // tarihten kesiyor, kullanıcının gördüğü yenileme günü de bu olmalı.
        guard storage.writePeriodAnchor(now) else { return false }
        return storage.writePeriodStart(now)
    }

    // MARK: Senkron

    /// Sunucunun söylediği durumu yerel duruma uygular.
    ///
    /// Bakiye doğrudan yazılmıyor, UZLAŞTIRILIYOR. Sunucu yanıtı yoldayken
    /// kullanıcı kayıt yapmış olabilir; o tüketim sunucunun hesabına dahil
    /// değil. Yanıtı olduğu gibi yazmak o kaydı ücretsiz yapardı.
    ///
    /// Formül: `sunucununBakiyesi − (şimdikiSayaç − sunucununKabulEttiğiSayaç)`
    ///
    /// Sunucunun bakiyesi PLAN kovasına yazılıyor; EK kovaya (bilet dakikası)
    /// DOKUNULMUYOR. Senkron isteğinde bozdurulan biletler yok, yani sunucu
    /// cihazdaki ek dakikayı bilmiyor; onun bakiyesini iki kovanın toplamı
    /// sayıp yazmak, ilk senkronda bilet dakikasını silmek demekti.
    ///
    /// - Parameter reported: İstekte GÖNDERİLEN sayaçlar. Onaylanan değer buna
    ///   kırpılıyor: sunucu, kendisine hiç gönderilmemiş tüketimi onaylayamaz.
    ///   Kırpma şimdiki sayaca yapılsaydı, istek yoldayken yapılan harcama
    ///   hatalı bir yanıtla "bildirildi" sayılır, hem bakiyeden düşmez hem de
    ///   bir daha bildirilmezdi. `nil` → gönderilen bilinmiyor, tavan şimdiki
    ///   sayaç.
    ///
    /// DÖNEM olduğu gibi yazılmıyor, `now`a göre NORMALLEŞTİRİLİYOR. Sunucunun
    /// yolladığı tarih bir aydan eskiyse (abonelik çıpası göndermiş olabilir,
    /// ya da cihaz saati ileridedir) ham yazılan değer, hemen ardından çalışan
    /// yerel yenilemeyi tetikler ve az önce yazılan sunucu bakiyesi iki
    /// havuzda birden tam plana çevrilirdi — her senkron bedava bir aylık
    /// dolum demek. Sunucunun ham tarihi ÇIPA olarak saklanıyor; sınırlar
    /// ondan hesaplandığı için normalleştirilmiş değerde yerel yenileme
    /// tetiklenmiyor.
    ///
    /// Dönem burada GERİYE de gidebilir ve bu bilinçli: sunucu konuştuğunda
    /// son söz onun. Saatini ileri alıp erken yenileme koparan cihazda harcama
    /// yine sayaca işliyor; bir sonraki senkronda sunucu o tüketimi görüp
    /// bakiyeyi buna göre yolluyor.
    @discardableResult
    public func apply(
        _ state: QuotaServerState,
        reported: QuotaReportedUsage? = nil,
        now: Date = Date()
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }

        for lane in QuotaLane.allCases {
            let laneState = state[lane]
            let consumed = consumedTotalSeconds(lane)

            // Sunucu gönderdiğimizden FAZLASINI onaylayamaz. Kırpılmasaydı,
            // hatalı bir sunucu yanıtı hiç bildirmediğimiz tüketimi
            // "bildirildi" sayar ve kaydımızdan silerdi.
            let ceiling = min(consumed, max(0, reported?[lane] ?? consumed))
            let accepted = min(max(0, laneState.acceptedConsumedSeconds), ceiling)
            let sinceAccepted = max(0, consumed - accepted)
            let reconciled = max(0, laneState.balanceSeconds - sinceAccepted)

            guard storage.writePlanMinutes(laneState.planMinutes, lane: lane) else { return false }
            guard storage.writeBalanceSeconds(reconciled, lane: lane) else { return false }
            guard storage.writeSyncedConsumedSeconds(accepted, lane: lane) else { return false }
        }

        // Dönem en sonda: önceki yazmalardan biri düşerse dönem ilerlemesin.
        // Çıpa yazılıp dönem yazılamazsa iki değer ayrı ızgaralarda kalıyor;
        // `renewIfNeededLocked` bunu yarım kalmış yazma olarak tanıyıp
        // bakiyeye dokunmadan yalnız dönem başını onarıyor.
        let normalized = Self.currentPeriodStart(anchor: state.periodStart, now: now, calendar: calendar)
        guard storage.writePeriodAnchor(state.periodStart) else { return false }
        return storage.writePeriodStart(normalized)
    }

    // MARK: Kilit altındaki yardımcılar

    /// Her okuma ve yazmadan önce: ilk kurulum, ardından gerekiyorsa yenileme.
    private func prepareLocked(now: Date) {
        bootstrapIfNeededLocked(now: now)
        renewIfNeededLocked(now: now)
    }

    private func planBalanceLocked(_ lane: QuotaLane) -> Double {
        max(0, storage.readBalanceSeconds(lane) ?? 0)
    }

    private func topUpLocked(_ lane: QuotaLane) -> Double {
        max(0, storage.readTopUpSeconds(lane) ?? 0)
    }

    /// Dönem ızgarasının çıpası.
    ///
    /// Çıpa alanı sonradan eklendi; yazılmamışsa o anki dönem başlangıcı çıpa
    /// sayılıyor ve kalıcılaştırılıyor ki bundan sonraki sınırlar hep aynı
    /// tarihten hesaplansın. Yazma başarısız olursa değer yine dönüyor — bir
    /// sonraki çağrı tekrar dener.
    private func periodAnchorLocked(fallback start: Date) -> Date {
        if let anchor = storage.readPeriodAnchor() { return anchor }
        storage.writePeriodAnchor(start)
        return start
    }

    // MARK: Aylık yenileme

    /// Dönem dolduysa İKİ havuzun PLAN kovasını kendi plan dakikasına eşitler.
    ///
    /// Uykuda kalan kullanıcı biriktiremez: kaç ay geçmiş olursa olsun plan
    /// kovası TEK dönemlik değere çekilir ve dönem başlangıcı bugüne en yakın
    /// sınıra taşınır. EK kovaya dokunulmaz: bilet dakikası aylık değil,
    /// harcanana kadar kullanıcının.
    ///
    /// Bilinen sınır: cihaz saatini ileri alan kullanıcı erken yenileme
    /// alabilir. Bunun gerçek savunması sunucu tarafı (imzalı dakika bileti,
    /// `SecureTicketStore`); cihazda güvenilir bir saat kaynağı yok. Saati
    /// geriye almak ise işe yaramıyor — dönem başlangıcı YEREL yenilemede asla
    /// geri gitmiyor. Onu geri çekebilen tek şey sunucu senkronu (`apply`).
    private func renewIfNeededLocked(now: Date) {
        guard let stored = storage.readPeriodStart() else { return }

        let anchor = periodAnchorLocked(fallback: stored)
        let current = Self.currentPeriodStart(anchor: anchor, now: now, calendar: calendar)

        // Dönem başı çıpanın ızgarasında bir sınır değilse iki ayrı sebep var:
        //
        // 1) SAAT DİLİMİ / TAKVİM KAYMASI. Ay sınırları cihazın takvimiyle
        //    hesaplanıyor ve `date(byAdding: .month)` YEREL saati koruyor:
        //    İstanbul takvimiyle yazılmış sınır, aynı çıpadan Londra
        //    takvimiyle hesaplanan sınırdan bir saat (yaz saati) ya da bir
        //    gün (ay sonu kırpması) uzakta kalıyor.
        //    Değer aslında bir sınır; yalnızca okuyan ızgaraya göre biraz
        //    kaymış. Bunu yarım yazma sayıp dolumsuz onarmak, o ay sınır
        //    geçmişse kullanıcının bir aylık plan dakikasını yakmaktı.
        //    Çözüm: okuyan ızgarada ona yakın sınıra OTURTUP normal yenileme
        //    kuralını o değerle işletmek.
        //
        // 2) YARIM KALMIŞ YAZMA. Çıpa ile dönem başı her yazma yolunda
        //    (kurulum, `setPlan`, `apply`, bu yenileme) birlikte yazılıyor.
        //    Yeni çıpa yazılıp dönem başı yazılamamışsa eski değer yeni
        //    ızgarayla ilgisiz bir yerde kalır. Bunu "ay doldu" diye okumak
        //    `apply`ın az önce yazdığı sunucu bakiyesini silip bedava bir
        //    aylık dolum vermek olurdu; bakiyeye DOKUNMADAN yalnız dönem başı
        //    onarılıyor.
        //
        // İkisini ayıran, sınıra uzaklık (`gridShiftTolerance`). Takvim
        // ŞU AN sabit UTC'ye geçirilmedi: bu, kurulu her cihazın ızgarasını
        // bir kez kaydırır ve ay sonuna yakın çıpalarda kullanıcıya gösterilen
        // yenileme gününü bir gün oynatırdı; oturtma iki durumu da çözüyor.
        var start = stored
        let startOnGrid = Self.currentPeriodStart(anchor: anchor, now: stored, calendar: calendar)
        if abs(startOnGrid.timeIntervalSince(stored)) >= 1 {
            guard let shifted = Self.nearbyBoundary(anchor: anchor, to: stored, calendar: calendar) else {
                storage.writePeriodStart(current)
                return
            }
            start = shifted
        }

        guard current > start else {
            // Sınır geçmedi; kaymış değer okuyan ızgaraya kalıcılaştırılıyor ki
            // her okumada aynı yoldan geçilmesin. Oturtulan sınır `now`dan
            // sonra olabilir (yazan ızgaranın sınırı okuyanınkinden önce
            // düşmüşse): bu bilinçli — o dönemin dolumu yazan takvimle zaten
            // yapıldı, ikincisi bir SONRAKİ sınırda gelmeli.
            if start != stored {
                storage.writePeriodStart(start)
            }
            return
        }

        // Önce iki bakiye, sonra dönem. Ters sırada olsaydı bakiye yazımı
        // başarısız olduğunda dönem ilerler ve kullanıcı o ayı kaybederdi.
        // Yazma bakiyeyi ARTIRMIYOR, plan değerine EŞİTLİYOR; yarıda kalıp
        // tekrar denenmesi bu yüzden zararsız.
        for lane in QuotaLane.allCases {
            guard storage.writeBalanceSeconds(planMonthlyMinutes(lane) * 60, lane: lane) else { return }
        }
        // ÇIPA yazılmıyor: sınırlar hep ilk tarihten hesaplanmalı (bkz. `periodIndex`).
        storage.writePeriodStart(current)
    }

    /// Kaymış bir dönem başının hâlâ "bir sınır" sayıldığı en büyük uzaklık.
    ///
    /// Aynı çıpadan iki farklı saat dilimindeki takvimle hesaplanan sınırlar
    /// arasındaki fark: yaz saati farkı (birkaç saat) + ay sonu kırpmasının
    /// farklı güne düşmesi (en aşırı dilim çiftinde iki gün). Üç gün bunu
    /// kapsıyor. Daha büyük olsaydı yarım kalmış bir yazma (eski ızgaranın
    /// rastgele bir günü) yanlışlıkla kayma sanılıp dolum tetikleyebilirdi.
    static let gridShiftTolerance: TimeInterval = 3 * 24 * 60 * 60

    /// `start`a `gridShiftTolerance` içinde kalan, okuyan takvimin
    /// ızgarasındaki en yakın sınır; yoksa `nil` (yarım kalmış yazma).
    ///
    /// Çıpanın kendisi (0. sınır) her takvimde AYNI an; ondan önceki bir
    /// dönem başı saat dilimi kayması olamaz, ancak yarım yazma olabilir.
    static func nearbyBoundary(anchor: Date, to start: Date, calendar: Calendar) -> Date? {
        guard start >= anchor else { return nil }
        var candidates: [Date] = [currentPeriodStart(anchor: anchor, now: start, calendar: calendar)]
        if let next = nextPeriodStart(anchor: anchor, now: start, calendar: calendar) {
            candidates.append(next)
        }
        let nearest = candidates.min { lhs, rhs in
            abs(lhs.timeIntervalSince(start)) < abs(rhs.timeIntervalSince(start))
        }
        guard let nearest, abs(nearest.timeIntervalSince(start)) <= gridShiftTolerance else { return nil }
        return nearest
    }

    /// `anchor`dan `now`a kadar TAMAMLANMIŞ ay sayısı.
    ///
    /// Sınırlar adım adım (önceki sınır + 1 ay) değil, her seferinde ÇIPADAN
    /// hesaplanıyor. Adım adım gidildiğinde 31 Ocak + 1 ay = 28 Şubat oluyor,
    /// sonraki adım 28 Şubat'tan sürüyor ve dönem günü kalıcı olarak 28'e
    /// iniyordu. Çıpadan hesaplanınca 31 Ocak + 2 ay = 31 Mart.
    static func periodIndex(anchor: Date, now: Date, calendar: Calendar) -> Int {
        guard now > anchor else { return 0 }

        // Takvimin kendi ay farkı yalnızca BAŞLANGIÇ tahmini: yıllardır kurulu
        // bir cihazda her okumada ay ay yürümemek için. Tahmin bir eksik ya da
        // bir fazla çıkarsa aşağıdaki iki döngü onu düzeltiyor; doğruluk
        // tahmine değil döngülere dayanıyor.
        var months = max(0, calendar.dateComponents([.month], from: anchor, to: now).month ?? 0)

        while months > 0,
              let candidate = calendar.date(byAdding: .month, value: months, to: anchor),
              candidate > now {
            months -= 1
        }
        while let next = calendar.date(byAdding: .month, value: months + 1, to: anchor), next <= now {
            months += 1
        }
        return months
    }

    /// `anchor`'dan başlayarak `now`u geçmeyen en son ay sınırı.
    ///
    /// Ay uzunlukları eşit olmadığı için sabit 30 gün eklenemiyor; takvim
    /// ayı kullanıcının beklediği davranış.
    static func currentPeriodStart(anchor: Date, now: Date, calendar: Calendar) -> Date {
        let months = periodIndex(anchor: anchor, now: now, calendar: calendar)
        guard months > 0 else { return anchor }
        return calendar.date(byAdding: .month, value: months, to: anchor) ?? anchor
    }

    /// `now`dan SONRAKİ ilk ay sınırı — o da çıpadan hesaplanıyor.
    static func nextPeriodStart(anchor: Date, now: Date, calendar: Calendar) -> Date? {
        let months = periodIndex(anchor: anchor, now: now, calendar: calendar)
        return calendar.date(byAdding: .month, value: months + 1, to: anchor)
    }

    // MARK: Kurulum

    /// İlk açılışta bir kez ücretsiz dakikaları yükler ve ilk dönemi başlatır.
    ///
    /// Sıra önemli: önce bakiyeler yazılıyor, yazma BAŞARILIYSA bayrak konuyor.
    /// Tersi olsaydı (eski hali) Keychain yazımı başarısız olan bir cihazda
    /// hediye bir daha asla verilmezdi — cihaz ilk kilit açılmadan arka planda
    /// başlatıldığında bu gerçekten olabiliyor.
    private func bootstrapIfNeededLocked(now: Date) {
        guard !storage.isBootstrapped() else { return }

        for lane in QuotaLane.allCases where storage.readBalanceSeconds(lane) == nil {
            guard storage.writeBalanceSeconds(Self.freeMinutes(lane) * 60, lane: lane) else { return }
        }
        guard storage.writePeriodAnchor(now) else { return }
        guard storage.writePeriodStart(now) else { return }
        storage.markBootstrapped()
    }
}
