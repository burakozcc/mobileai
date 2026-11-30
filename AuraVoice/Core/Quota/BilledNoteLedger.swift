//
//  BilledNoteLedger.swift
//  AuraVoice
//
//  Aynı kaydın İKİNCİ KEZ faturalanmasını engelleyen sınırlı defter.
//
//  SORUN: `ProcessingRouter` dakikayı sonuç üretilir üretilmez düşüyor; not ise
//  ondan SONRA kalıcılaşıyor (kayıt ekranında `DashboardViewModel`, not
//  detayında `NoteReprocessor`). Arada uygulama öldürülürse not `.processing`
//  kalıyor, açılış kurtarması onu `.failed` yapıyor ve kullanıcı "tekrar dene"
//  dediğinde AYNI kayıt için dakika bir kez daha düşüyordu. Çift dokunuş, iki
//  ekranın aynı notu aynı anda işlemesi gibi yarışlar da aynı sonuca varıyor.
//
//  KURAL (ürün kararı): tekilleştirme yalnızca aynı kaydın İKİNCİ BAŞARILI
//  faturalanmasını engeller. Başarısız bir deneme hiç faturalanmadığı için
//  deftere de girmiyor; ondan sonraki ilk başarılı tekrar normal faturalanıyor.
//
//  ANAHTAR: notun ses dosyasının adı (`rec_<UUID>.wav`). `ProcessingRequest`
//  not kimliği taşımıyor, ama her notun tek ve değişmeyen bir ses dosyası var
//  ve hem kayıt ekranı hem yeniden işleme aynı dosyayı gönderiyor. Anahtarın
//  nasıl türetildiği tek yerde: `ProcessingRouter.billingKey(for:)`.
//
//  NEDEN KEYCHAIN: korumanın asıl senaryosu uygulamanın öldürülmesi; bellek
//  içi bir küme o anda kaybolurdu. Kota sayacıyla AYNI servis ve erişim
//  sınıfı: defter, koruduğu bakiyeyle aynı ömürde yaşıyor.
//
//  NEDEN SINIRLI: her kayıt bir girdi ekliyor ve Keychain öğesi sonsuza kadar
//  büyümemeli. Yeniden işleme yalnızca yakın zamandaki `.failed` notlarda
//  anlamlı; 500 kayıt aylar demek. Sınırı aşınca EN ESKİ girdi düşüyor —
//  düşen bir notun yeniden faturalanması, defterin hiç olmadığı bugünkü
//  davranıştan daha kötü değil.
//

import Foundation
import Security

// MARK: - Defter

public struct BilledNoteLedger: Codable, Sendable, Equatable {

    /// Defterde tutulan en fazla girdi.
    public static let capacity = 500

    /// Faturalanmış kayıt anahtarları, en eskisi başta.
    public var keys: [String]

    public init(keys: [String] = []) {
        self.keys = keys
    }

    public func contains(_ key: String) -> Bool {
        keys.contains(key)
    }

    /// `key` eklenmiş kopya. Anahtar zaten varsa defter değişmez (sıra da
    /// korunur); sınır aşılırsa en eski girdiler atılır.
    public func recording(_ key: String, capacity: Int = BilledNoteLedger.capacity) -> BilledNoteLedger {
        guard !contains(key) else { return self }
        var copy = self
        copy.keys.append(key)
        // Sınır en az 1: sıfır ya da eksi bir sınır, az önce eklenen anahtarı
        // da silip tekilleştirmeyi sessizce kapatırdı.
        let limit = max(1, capacity)
        if copy.keys.count > limit {
            copy.keys.removeFirst(copy.keys.count - limit)
        }
        return copy
    }
}

// MARK: - Depolama

/// Defter okumasının üç ayrı sonucu.
///
/// "Kayıt yok" ile "okunamadı" AYRI: ilki hiç faturalanmamış temiz bir cihaz,
/// ikincisi içinde faturalanmış kayıtlar olabilecek ama şu an erişilemeyen bir
/// defter. Okunamayan defter BOŞ sayılıp üzerine yazılsaydı eski girdiler
/// silinirdi.
public enum BilledNoteLedgerReadState: Sendable, Equatable {
    case missing
    case found(Data)
    case unreadable
}

public protocol BilledNoteLedgerStorage: Sendable {
    func readBilledNotesState() -> BilledNoteLedgerReadState
    @discardableResult func writeBilledNotes(_ data: Data) -> Bool
}

public final class KeychainBilledNoteLedgerStorage: BilledNoteLedgerStorage {

    private let service: String
    private let account = "billed_notes_v1"

    /// Servis BİLEREK kota sayacınınkiyle aynı (`KeychainQuotaStorage`):
    /// defter, koruduğu bakiyeyle aynı ömürde yaşamalı. Sayaç sıfırlanırken
    /// (cihaz sıfırlama) defterin kalması zararsız ama gereksiz olurdu.
    public init(service: String = "com.auravoice.quota") {
        self.service = service
    }

    public func readBilledNotesState() -> BilledNoteLedgerReadState {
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
            // Kilitli cihaz, Keychain arızası... Defter VAR olabilir.
            print("[AuraVoice] Faturalanmış kayıt defteri okunamadı: \(Self.describe(status))")
            return .unreadable
        }
    }

    @discardableResult
    public func writeBilledNotes(_ data: Data) -> Bool {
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
            print("[AuraVoice] Faturalanmış kayıt defteri yazılamadı: \(Self.describe(status))")
            return false
        }
        return true
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // Sayaçla AYNI erişim sınıfı: arka plan işlemesinde (ilk kilit
            // açılışından sonra) okunabiliyor, yedekle başka cihaza taşınmıyor.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
    }

    private static func describe(_ status: OSStatus) -> String {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "bilinmeyen"
        return "\(status) (\(message))"
    }
}

/// Test ve önizleme deposu.
public final class InMemoryBilledNoteLedgerStorage: BilledNoteLedgerStorage, @unchecked Sendable {

    private let lock = NSLock()
    private var payload: Data?
    private var readsFail: Bool
    private var writesFail: Bool

    public init(payload: Data? = nil, readsFail: Bool = false, writesFail: Bool = false) {
        self.payload = payload
        self.readsFail = readsFail
        self.writesFail = writesFail
    }

    public func readBilledNotesState() -> BilledNoteLedgerReadState {
        lock.lock(); defer { lock.unlock() }
        guard !readsFail else { return .unreadable }
        guard let payload else { return .missing }
        return .found(payload)
    }

    @discardableResult
    public func writeBilledNotes(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !writesFail else { return false }
        payload = data
        return true
    }

    public func setReadsFail(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        readsFail = value
    }

    public func setWritesFail(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        writesFail = value
    }
}
