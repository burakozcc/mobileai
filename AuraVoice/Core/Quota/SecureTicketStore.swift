//
//  SecureTicketStore.swift
//  AuraVoice
//
//  İmzalı dakika biletlerinin bozdurulması ve tekrar kullanımının engellenmesi.
//
//  İki saldırıya karşı savunma var:
//
//  1. TEKRAR KULLANIM (replay) — aynı bilet iki kez bozdurulamaz. Bozdurulan
//     biletlerin kimlikleri deftere yazılıyor. Defter sonsuza kadar büyümesin
//     diye süresi geçmiş kayıtlar temizleniyor; süresi geçmiş bilet zaten
//     doğrulamadan geçemediği için bu güvenliği zayıflatmıyor.
//
//     "Süresi geçmiş" kararı İMZALI zamana göre veriliyor, cihaz saatine göre
//     DEĞİL. Cihaz saatiyle budanırken saatini ileri alan kullanıcı, hâlâ
//     geçerli bir biletin defter kaydını sildirip saati geri alarak aynı
//     bileti ikinci kez bozdurabiliyordu.
//
//     Defter OKUNAMIYORSA bozdurma reddediliyor. Okunamayan defteri boş
//     saymak, bozdurulmuş bütün biletleri ve saat korumasını unutmak demekti.
//
//  2. SAAT GERİ ALMA — kullanıcı cihaz saatini geriye çekip süresi dolmuş bir
//     bileti tekrar geçerli hale getiremesin diye defterde bir "en ileri
//     görülen zaman" tutuluyor. Bu değer YALNIZCA imzalı biletin `issuedAt`
//     alanından ilerliyor; cihaz saatinden ilerleseydi, saati 2030'a alan bir
//     kullanıcı kendi uygulamasını kalıcı olarak kilitlerdi.
//

import Foundation
import Security
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Defter

public struct TicketLedger: Codable, Sendable, Equatable {

    public struct Entry: Codable, Sendable, Equatable {
        public let id: String
        public let expiresAtMillis: Int64

        public init(id: String, expiresAtMillis: Int64) {
            self.id = id
            self.expiresAtMillis = expiresAtMillis
        }
    }

    /// Bozdurulmuş ve henüz süresi dolmamış bilet kimlikleri.
    public var redeemed: [Entry]
    /// Sunucunun vouch ettiği en ileri zaman (ms).
    public var highWaterMillis: Int64
    /// Toplam kazanılmış dakika — destek ve teşhis için.
    public var grantedMinutes: Double

    public init(redeemed: [Entry] = [], highWaterMillis: Int64 = 0, grantedMinutes: Double = 0) {
        self.redeemed = redeemed
        self.highWaterMillis = highWaterMillis
        self.grantedMinutes = grantedMinutes
    }

    public func contains(_ id: String) -> Bool {
        redeemed.contains { $0.id == id }
    }

    /// Süresi geçmiş kayıtları atar.
    public func pruned(before millis: Int64) -> TicketLedger {
        var copy = self
        copy.redeemed = redeemed.filter { $0.expiresAtMillis >= millis }
        return copy
    }
}

// MARK: - Depolama

/// Defter okumasının üç ayrı sonucu.
///
/// "Kayıt yok" ile "okunamadı" AYRI olmak zorunda: ilki hiç bilet
/// bozdurulmamış temiz bir cihaz, ikincisi içinde bozdurulmuş biletler
/// olabilecek ama şu an erişilemeyen bir defter. İkisi de `nil` dönerken
/// okuma hatası defteri sessizce sıfırlıyordu.
public enum TicketLedgerReadState: Sendable, Equatable {
    case missing
    case found(Data)
    case unreadable
}

public protocol TicketLedgerStorage: Sendable {
    func readLedgerState() -> TicketLedgerReadState
    @discardableResult func writeLedger(_ data: Data) -> Bool
}

extension TicketLedgerStorage {

    /// Ham yük — yalnızca teşhis için. "Yok" ile "okunamadı"yı AYIRMIYOR;
    /// bozdurma kararı buna değil `readLedgerState()`e dayanmalı.
    public func readLedger() -> Data? {
        if case let .found(data) = readLedgerState() { return data }
        return nil
    }
}

public final class KeychainTicketLedgerStorage: TicketLedgerStorage {

    private let service: String
    private let account = "minute_ticket_ledger_v1"

    public init(service: String = "com.auravoice.tickets") {
        self.service = service
    }

    public func readLedgerState() -> TicketLedgerReadState {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return .unreadable }
            return .found(data)
        case errSecItemNotFound:
            return .missing
        default:
            // Kilitli cihaz, Keychain arızası... Kayıt VAR olabilir; "yok"
            // demek tekrar kullanım korumasını açık tarafa düşürürdü.
            print("[AuraVoice] Bilet defteri okunamadı: \(Self.describe(status))")
            return .unreadable
        }
    }

    @discardableResult
    public func writeLedger(_ data: Data) -> Bool {
        let query = baseQuery()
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
            print("[AuraVoice] Bilet defteri yazılamadı: \(Self.describe(status))")
            return false
        }
        return true
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // Yedekten başka cihaza taşınmamalı: defter cihaza özgü.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
    }

    private static func describe(_ status: OSStatus) -> String {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "bilinmeyen"
        return "\(status) (\(message))"
    }
}

public final class InMemoryTicketLedgerStorage: TicketLedgerStorage, @unchecked Sendable {

    private let lock = NSLock()
    private var payload: Data?
    /// Testlerde yazma hatasını taklit etmek için.
    private var writesFail: Bool
    /// Testlerde OKUMA hatasını taklit etmek için (kilitli cihaz, Keychain arızası).
    private var readsFail: Bool

    public init(payload: Data? = nil, writesFail: Bool = false, readsFail: Bool = false) {
        self.payload = payload
        self.writesFail = writesFail
        self.readsFail = readsFail
    }

    public func readLedgerState() -> TicketLedgerReadState {
        lock.lock(); defer { lock.unlock() }
        guard !readsFail else { return .unreadable }
        guard let payload else { return .missing }
        return .found(payload)
    }

    @discardableResult
    public func writeLedger(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !writesFail else { return false }
        payload = data
        return true
    }

    public func setWritesFail(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        writesFail = value
    }

    public func setReadsFail(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        readsFail = value
    }
}

// MARK: - Bozdurma

public actor SecureTicketStore {

    private let verifier: TicketVerifier
    private let storage: any TicketLedgerStorage
    private let quota: QuotaManager
    private let subject: String

    public init(
        verifier: TicketVerifier,
        storage: any TicketLedgerStorage,
        quota: QuotaManager,
        subject: String
    ) {
        self.verifier = verifier
        self.storage = storage
        self.quota = quota
        self.subject = subject
    }

    /// Uygulamanın varsayılan kurulumu. Info.plist'te açık anahtar yoksa nil
    /// döner — bilet özelliği kapalı demektir, uygulama çalışmaya devam eder.
    @MainActor
    public static func makeDefault(
        bundle: Bundle = .main,
        quota: QuotaManager = .shared,
        subject: String = DeviceSubject.current()
    ) -> SecureTicketStore? {
        guard let verifier = TicketVerifier.makeDefault(bundle: bundle) else { return nil }
        return SecureTicketStore(
            verifier: verifier,
            storage: KeychainTicketLedgerStorage(),
            quota: quota,
            subject: subject
        )
    }

    // MARK: Okuma

    /// Defterin teşhis amaçlı görünümü. Okunamayan defter burada BOŞ görünür;
    /// bozdurma ise aynı durumda reddediliyor (`redeem`).
    public func ledger() -> TicketLedger {
        (try? loadLedger()) ?? TicketLedger()
    }

    /// Cihaz saati geriye alınmış olsa bile güvenilebilecek zaman.
    ///
    /// Defter okunamıyorsa cihaz saatine düşüyor — bu yalnızca bir GÖSTERİM
    /// değeri; bozdurma okunamayan defterle hiç ilerlemiyor.
    public func trustedNow(deviceNow: Date = Date()) -> Date {
        let highWater = MinuteTicket.date(fromMillis: ledger().highWaterMillis)
        return max(deviceNow, highWater)
    }

    // MARK: Yazma

    /// Bileti doğrular, deftere işler ve dakikaları bakiyeye ekler.
    @discardableResult
    public func redeem(_ signed: SignedTicket, deviceNow: Date = Date()) throws -> MinuteTicket {

        // Defter okunamıyorsa BURADA durulur (`ledgerUnreadable`). Boş
        // defterle devam etmek, aşağıdaki yazmayla eski kayıtların ve "en
        // ileri görülen zaman"ın üzerine yazıp ikisini de silmek olurdu.
        var ledger = try loadLedger()
        let now = max(deviceNow, MinuteTicket.date(fromMillis: ledger.highWaterMillis))

        let ticket = try verifier.verify(signed, subject: subject, now: now)

        guard !ledger.contains(ticket.id) else { throw TicketError.alreadyRedeemed }

        // Budama eşiği İMZALI zaman: defterdeki en ileri `issuedAt` ile bu
        // biletinki. Cihaz saati (`now`) eşik olsaydı, saatini ileri alan
        // kullanıcı hâlâ geçerli bir kaydı sildirir, saati geri alıp o bileti
        // yeniden bozdururdu. Bu eşiğin altında kalan bilet ise doğrulamadan
        // zaten geçemez: `now` hiçbir zaman en ileri imzalı zamanın gerisine
        // düşmüyor.
        let signedHorizon = max(ledger.highWaterMillis, ticket.issuedAtMillis)
        ledger = ledger.pruned(before: signedHorizon)
        ledger.redeemed.append(TicketLedger.Entry(id: ticket.id, expiresAtMillis: ticket.expiresAtMillis))
        // Yalnızca imzalı `issuedAt` ile ilerliyor — cihaz saatiyle değil.
        ledger.highWaterMillis = max(ledger.highWaterMillis, ticket.issuedAtMillis)
        ledger.grantedMinutes += ticket.minutes

        // Önce defter, sonra bakiye. Ters sırada olsaydı defter yazımı
        // başarısız olduğunda aynı bilet tekrar tekrar bozdurulabilirdi.
        guard let data = try? JSONEncoder().encode(ledger), storage.writeLedger(data) else {
            throw TicketError.storageUnavailable
        }

        // Havuzu bilet söylüyor, uygulama seçmiyor: `lane` imzalı gövdenin
        // parçası olduğu için cihaz, bulut dakikasını cihaz içi havuza
        // taşıyamaz.
        guard quota.addMinutes(ticket.minutes, lane: ticket.lane) else {
            // Defter işlendi ama bakiye yazılamadı: kullanıcı dakikayı
            // kaybediyor. Sessizce başarılı dönmektense söylüyoruz; sunucu
            // yeniden bilet düzenleyebilir.
            throw AuraError.quotaStorageUnavailable
        }

        return ticket
    }

    /// Ham JSON yükünü (sunucu yanıtı, derin bağlantı, QR) bozdurur.
    @discardableResult
    public func redeem(payload: Data, deviceNow: Date = Date()) throws -> MinuteTicket {
        try redeem(SignedTicket.decode(payload), deviceNow: deviceNow)
    }

    // MARK: Yardımcı

    /// Defteri okur. "Hiç yazılmamış" boş defterdir; "okunamadı" ve
    /// "çözülemedi" ise HATA — ikisinde de içeride bozdurulmuş biletler
    /// olabilir ve onları yok saymak korumayı açık tarafa düşürür.
    private func loadLedger() throws -> TicketLedger {
        switch storage.readLedgerState() {
        case .missing:
            return TicketLedger()
        case .found(let data):
            guard let ledger = try? JSONDecoder().decode(TicketLedger.self, from: data) else {
                throw TicketError.ledgerUnreadable
            }
            return ledger
        case .unreadable:
            throw TicketError.ledgerUnreadable
        }
    }
}

// MARK: - Cihaz kimliği

public enum DeviceSubject {

    /// Biletin bağlandığı cihaz kimliği.
    ///
    /// `identifierForVendor` uygulama kaldırılıp yeniden kurulduğunda
    /// değişebiliyor; bu kabul edilebilir çünkü o durumda sunucu zaten yeni
    /// bilet düzenliyor. Kalıcı bir donanım kimliği kullanmak ise hem App
    /// Store kurallarına hem de gizlilik duruşumuza aykırı olurdu.
    ///
    /// Kota SENKRONU bunu KULLANMIYOR (`QuotaInstallationID`): senkronun
    /// kimliği Keychain'deki sayaçla aynı ömürde olmalı, bu değer ise yeniden
    /// kurulumda değişebiliyor. Bilet için değişmesi zararsız, sayaç için değil.
    ///
    /// `UIDevice` ana aktöre bağlı olduğu için bu çağrı da öyle — kurulum
    /// zaten uygulama açılışında ana aktörde yapılıyor.
    @MainActor
    public static func current() -> String {
        #if canImport(UIKit)
        return UIDevice.current.identifierForVendor?.uuidString ?? "unknown-device"
        #else
        return "unknown-device"
        #endif
    }
}
