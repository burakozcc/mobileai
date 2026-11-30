//
//  QuotaInstallationID.swift
//  AuraVoice
//
//  Kota senkronunun `deviceId` olarak gönderdiği KURULUM kimliği.
//
//  SORUN: Senkron eskiden `identifierForVendor` gönderiyordu. O değer uygulama
//  silinip yeniden kurulunca değişebiliyor; oysa tüketim sayacı Keychain'de
//  duruyor ve iOS'ta Keychain öğeleri uygulama silinince KALIYOR. Sonuç: aynı
//  ömür boyu sayaç yeni bir `deviceId` altında sunucuya varıyordu. Yüksek su
//  seviyesini cihaz başına tutan bir sunucu bunu yeni bir cihaz sanır ve aynı
//  tüketimi iki kez sayardı — kullanıcı dakika kaybederdi.
//
//  ÇÖZÜM: Kimliği SAYAÇLA AYNI YERDE tutmak. Aynı Keychain servisi, aynı
//  erişim sınıfı (`…AfterFirstUnlockThisDeviceOnly`): sayaç ne zaman yaşıyorsa
//  kimlik de yaşıyor, sayaç ne zaman siliniyorsa (cihaz sıfırlama, yedekten
//  başka cihaza dönüş) kimlik de siliniyor. Böylece sunucu açısından "yeni
//  kimlik" ile "sıfırdan başlayan sayaç" hep birlikte geliyor.
//
//  Kimlik RASTGELE (UUID): donanıma ya da kullanıcıya bağlı hiçbir şey
//  taşımıyor; gizlilik duruşu `identifierForVendor`dan daha da sıkı.
//
//  KAPSAM: Yalnızca senkronun `deviceId`si. Bilet konusu (`DeviceSubject`)
//  bilerek DEĞİŞMEDİ: sunucu biletleri o değere imzalıyor ve onu değiştirmek
//  bilet sözleşmesini değiştirmek olurdu.
//

import Foundation
import Security

// MARK: - Okuma sonucu

/// Kimlik okumasının üç ayrı sonucu.
///
/// "Yok" ile "okunamadı" AYRI olmak zorunda: ilkinde yeni kimlik üretmek
/// doğru, ikincisinde YANLIŞ. Kilitli cihazda okunamayan kimliği "yok" sayıp
/// yenisini üretseydik, sayaç aynı kalırken kimlik değişirdi — tam da bu
/// dosyanın kapattığı sorun.
public enum InstallationIDReadState: Sendable, Equatable {
    case missing
    case found(String)
    case unreadable
}

// MARK: - Depolama

public protocol InstallationIDStorage: Sendable {

    func readInstallationIDState() -> InstallationIDReadState

    /// Kimliği YALNIZCA EKLER, var olanın üzerine yazmaz.
    ///
    /// Üzerine yazan bir yol olsaydı iki eşzamanlı ilk çağrı iki farklı
    /// kimlik üretip sırayla yazar, birinin gönderdiği kimlik kalıcı olanla
    /// ayrışırdı. Kayıt zaten varsa `false` döner; çağıran yeniden okur.
    @discardableResult func insertInstallationID(_ id: String) -> Bool
}

public final class KeychainInstallationIDStorage: InstallationIDStorage {

    private let service: String
    private let account = "quota_installation_id_v1"

    /// Servis BİLEREK sayacınkiyle aynı (`KeychainQuotaStorage`): iki öğenin
    /// ömrü aynı olsun diye.
    public init(service: String = "com.auravoice.quota") {
        self.service = service
    }

    public func readInstallationIDState() -> InstallationIDReadState {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            // Çözülemeyen ya da boş değer de "okunamadı": üzerine yeni kimlik
            // yazmak, sunucunun tanıdığı kimliği sessizce değiştirmek olurdu.
            guard let data = item as? Data,
                  let text = String(data: data, encoding: .utf8),
                  !text.isEmpty
            else { return .unreadable }
            return .found(text)
        case errSecItemNotFound:
            return .missing
        default:
            print("[AuraVoice] Kurulum kimliği okunamadı: \(Self.describe(status))")
            return .unreadable
        }
    }

    @discardableResult
    public func insertInstallationID(_ id: String) -> Bool {
        var insert = baseQuery()
        insert[kSecValueData as String] = Data(id.utf8)
        let status = SecItemAdd(insert as CFDictionary, nil)
        guard status == errSecSuccess else {
            // `errSecDuplicateItem` de buraya düşüyor: başka bir çağrı önce
            // davranmış. Çağıran yeniden okuyup onun kimliğini benimsiyor.
            print("[AuraVoice] Kurulum kimliği yazılamadı: \(Self.describe(status))")
            return false
        }
        return true
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // Sayaçla AYNI erişim sınıfı: yedekle başka cihaza taşınmıyor.
            // Taşınsaydı iki cihaz aynı kimlikle farklı sayaçlar bildirirdi.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
    }

    private static func describe(_ status: OSStatus) -> String {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "bilinmeyen"
        return "\(status) (\(message))"
    }
}

/// Test ve önizleme deposu.
public final class InMemoryInstallationIDStorage: InstallationIDStorage, @unchecked Sendable {

    private let lock = NSLock()
    private var stored: String?
    private var readsFail: Bool
    private var writesFail: Bool

    public init(id: String? = nil, readsFail: Bool = false, writesFail: Bool = false) {
        self.stored = id
        self.readsFail = readsFail
        self.writesFail = writesFail
    }

    public func readInstallationIDState() -> InstallationIDReadState {
        lock.lock(); defer { lock.unlock() }
        guard !readsFail else { return .unreadable }
        guard let stored else { return .missing }
        return .found(stored)
    }

    @discardableResult
    public func insertInstallationID(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        // Keychain'in `SecItemAdd` davranışıyla aynı: var olanın üzerine yazmıyor.
        guard !writesFail, stored == nil else { return false }
        stored = id
        return true
    }

    public func setReadsFail(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        readsFail = value
    }
}

// MARK: - Kimlik

public struct QuotaInstallationID: Sendable {

    private let storage: any InstallationIDStorage
    private let generate: @Sendable () -> String

    /// - Parameter generate: Testlerde sabit değer vermek için. Üretimde UUID.
    public init(
        storage: any InstallationIDStorage = KeychainInstallationIDStorage(),
        generate: @escaping @Sendable () -> String = { UUID().uuidString }
    ) {
        self.storage = storage
        self.generate = generate
    }

    /// Kalıcı kurulum kimliği; yoksa üretip saklar.
    ///
    /// `nil` → kimlik şu an GÜVENİLİR biçimde bilinmiyor (Keychain kilitli ya
    /// da yazılamadı). Çağıran bu durumda sunucuya HİÇ gitmemeli: saklanamayan
    /// bir kimlik bir sonraki çağrıda yine değişir ve sunucu her seferinde
    /// "yeni cihaz" görür. Senkron sayacı kümülatif olduğu için beklemek
    /// kayıpsız; bir sonraki denemede aynı tüketim gidiyor.
    public func resolve() -> String? {
        switch storage.readInstallationIDState() {
        case .found(let id):
            return id
        case .unreadable:
            return nil
        case .missing:
            let fresh = generate()
            if storage.insertInstallationID(fresh) { return fresh }
            // Ekleme düştü. Ya başka bir çağrı önce ekledi (o zaman onunkini
            // benimsiyoruz) ya da depo yazamıyor (o zaman kimlik yok).
            if case .found(let id) = storage.readInstallationIDState() { return id }
            return nil
        }
    }
}
