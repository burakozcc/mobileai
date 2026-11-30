//
//  CloudCredentials.swift
//  AuraVoice
//
//  Bulut sağlayıcı kimlik bilgilerinin yönetimi.
//
//  ⚠️ GÜVENLİK KARARI — okumadan geçme:
//
//  Sağlayıcı API anahtarını (Anthropic / Groq) uygulama ikilisine gömmek
//  KIRILMIŞ bir tasarımdır. IPA dosyası herkese açıktır; anahtar `strings`
//  ile 10 saniyede çıkarılır ve senin hesabına fatura edilir. Ayrıca
//  RevenueCat ile dakika satıyorsak, anahtar cihazdayken kullanıcı bizim
//  kotamızı tamamen atlayıp doğrudan sağlayıcıya gidebilir — yani ürünün
//  gelir modeli çöker.
//
//  Bu yüzden iki rota var, ama ÜRÜN rotası tek:
//
//   1. `.proxy` (üretim) — istek AuraVoice arka ucuna gider; anahtarlar
//      orada durur, kota orada doğrulanır. Cihazda sır yok.
//   2. `.userProvidedKey` — anahtar Keychain'den okunur ve istek doğrudan
//      sağlayıcıya gider. YALNIZ test ve geliştirme rotası: uygulamada bu
//      anahtarı girecek bir arayüz YOK ve bilinçli olarak yok (bireysel
//      kullanıcıda "kendi anahtarını getir" kurgusu yok, kurumsal anahtar
//      da sunucuda saklanıyor — bkz. `EnterpriseCredentials.swift`).
//      Eskiden burada "güçlü kullanıcılar için" yazıyordu; öyle bir yüzey
//      hiç olmadı.
//
//  Sonuç: `AuraCloudProxyBaseURL` tanımlı olmadığı sürece rota
//  `.userProvidedKey`, depo boş ve bulut modu KULLANILAMAZ. Bunu kaydın
//  SONUNDA değil başında söyleyebilmek için `CloudRequestBuilder.isCloudReady`
//  var.
//

import Foundation
import Security

public enum CloudProvider: String, Sendable, CaseIterable {
    case anthropic
    case groq

    /// `.userProvidedKey` rotasında (yalnız test/geliştirme) doğrudan
    /// konuşulan ana bilgisayar. "BYOK" bir ürün özelliği değil.
    public var directBaseURL: URL {
        switch self {
        case .anthropic: return URL(string: "https://api.anthropic.com")!
        case .groq:      return URL(string: "https://api.groq.com/openai")!
        }
    }

    /// Proxy modunda arka uçtaki yol öneki.
    public var proxyPathPrefix: String {
        switch self {
        case .anthropic: return "/v1/proxy/anthropic"
        case .groq:      return "/v1/proxy/groq"
        }
    }
}

public enum CloudRoute: Sendable, Equatable {
    /// Üretim yolu: anahtarlar sunucuda, kota sunucuda doğrulanır.
    case proxy(baseURL: URL)
    /// Anahtar Keychain'den okunur, istek doğrudan sağlayıcıya gider.
    /// Yalnız test/geliştirme rotası; anahtarı girecek arayüz yok.
    case userProvidedKey
}

// MARK: - İş etiketi

/// Bir kaydın bulut işi içindeki TEK isteğin kimliği (sözleşme §2.2).
///
/// Sunucu bununla iki şeyi yapabiliyor: yeniden denenen isteği yenisinden
/// ayırmak (`jobID` + `part` aynıysa aynı iş) ve parçalı bir kaydı parça
/// parça değil İŞ olarak ölçmek. Kimlik olmadan ikisi de mümkün değildi —
/// zaman aşımına uğrayan 25 MB'lık bir yükleme sunucuda bitmiş olabilir ve
/// tekrarı ikinci kez ölçülürdü.
public struct CloudJobTag: Sendable, Equatable {

    /// Kayıt başına bir kez üretilen kimlik; tüm ses parçaları ve özet isteği
    /// için ortak.
    public let jobID: String
    /// Ses parçası için "2/5", özet isteği için "summary".
    public let part: String

    public init(jobID: String, part: String) {
        self.jobID = jobID
        self.part = part
    }

    /// `index` SIFIRDAN başlar; başlıkta insan okur biçimde 1'den yazılır.
    public static func audioPart(jobID: String, index: Int, count: Int) -> CloudJobTag {
        CloudJobTag(jobID: jobID, part: "\(index + 1)/\(max(1, count))")
    }

    public static func summary(jobID: String) -> CloudJobTag {
        CloudJobTag(jobID: jobID, part: "summary")
    }
}

// MARK: - Anahtar Deposu

public protocol CloudCredentialStore: Sendable {
    func key(for provider: CloudProvider) -> String?
    @discardableResult func setKey(_ key: String?, for provider: CloudProvider) -> Bool
    /// Proxy modunda kullanıcı oturum jetonu (RevenueCat App User ID'ye bağlı).
    func sessionToken() -> String?
    @discardableResult func setSessionToken(_ token: String?) -> Bool
}

public final class KeychainCredentialStore: CloudCredentialStore {

    private let service: String

    public init(service: String = "com.auravoice.cloud") {
        self.service = service
    }

    public func key(for provider: CloudProvider) -> String? {
        read(account: "provider.\(provider.rawValue)")
    }

    @discardableResult
    public func setKey(_ key: String?, for provider: CloudProvider) -> Bool {
        write(key, account: "provider.\(provider.rawValue)")
    }

    public func sessionToken() -> String? {
        read(account: "session.token")
    }

    @discardableResult
    public func setSessionToken(_ token: String?) -> Bool {
        write(token, account: "session.token")
    }

    // MARK: Keychain

    private func read(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty
        else { return nil }
        return text
    }

    @discardableResult
    private func write(_ value: String?, account: String) -> Bool {
        let query = baseQuery(account: account)

        guard let value, !value.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        guard let data = value.data(using: .utf8) else { return false }

        if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
            return SecItemUpdate(
                query as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            ) == errSecSuccess
        }
        var insert = query
        insert[kSecValueData as String] = data
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
    }
}

/// Testler için bellek içi depo.
public final class InMemoryCredentialStore: CloudCredentialStore, @unchecked Sendable {

    private let lock = NSLock()
    private var keys: [String: String] = [:]
    private var token: String?

    public init(keys: [CloudProvider: String] = [:], sessionToken: String? = nil) {
        for (provider, value) in keys { self.keys[provider.rawValue] = value }
        self.token = sessionToken
    }

    public func key(for provider: CloudProvider) -> String? {
        lock.lock(); defer { lock.unlock() }
        return keys[provider.rawValue]
    }

    @discardableResult
    public func setKey(_ key: String?, for provider: CloudProvider) -> Bool {
        lock.lock(); defer { lock.unlock() }
        keys[provider.rawValue] = key
        return true
    }

    public func sessionToken() -> String? {
        lock.lock(); defer { lock.unlock() }
        return token
    }

    @discardableResult
    public func setSessionToken(_ token: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        self.token = token
        return true
    }
}

// MARK: - İstek Kurucu

/// Rota ve kimlik bilgisine göre doğru URL ve başlıkları üretir.
public struct CloudRequestBuilder: Sendable {

    public let route: CloudRoute
    let store: any CloudCredentialStore

    public init(route: CloudRoute, store: any CloudCredentialStore) {
        self.route = route
        self.store = store
    }

    /// Anthropic API sürümü. Proxy rotasında da gönderiliyor (aşağıya bak).
    static let anthropicVersion = "2023-06-01"

    public func makeRequest(
        provider: CloudProvider,
        path: String,
        body: Data?,
        extraHeaders: [String: String] = [:],
        method: String = "POST",
        job: CloudJobTag? = nil
    ) throws -> URLRequest {

        let url: URL
        // Varsayılan önce, çağıranın başlıkları sonra: multipart isteklerin
        // kendi Content-Type'ı (boundary ile) ezilmesin.
        var headers: [String: String] = ["Content-Type": "application/json"]
        for (field, value) in extraHeaders { headers[field] = value }

        switch route {
        case let .proxy(baseURL):
            url = Self.url(base: baseURL, appending: [provider.proxyPathPrefix, path])
            // Boş jeton da eksik sayılıyor: "Bearer " ile giden istek
            // sunucudan 401 alır ve kullanıcı "oturumun düşmüş olabilir"
            // görürdü — oysa hiç oturum yoktu.
            guard let token = store.sessionToken(), !token.isEmpty else {
                throw AuraError.cloudCredentialsMissing(provider: provider.rawValue)
            }
            // Anahtar değil, kullanıcı oturum jetonu. Kota sunucuda düşülür.
            headers["Authorization"] = "Bearer \(token)"

            // `anthropic-version` proxy rotasında da gidiyor. API biçimini
            // bilen taraf istemci: gövdeyi bu sürüme göre kuran o. Sunucu
            // yalnızca kimliği değiştiriyor (`Authorization`ı silip
            // `x-api-key` koyuyor); sürümü de ona bıraksaydık gövde ile sürüm
            // iki ayrı yerde yaşar ve sessizce ayrışırdı.
            if provider == .anthropic {
                headers["anthropic-version"] = Self.anthropicVersion
            }

            // İş başlıkları YALNIZ proxy rotasında: bunlar AuraVoice
            // sunucusuna yazılmış notlar, üçüncü taraf sağlayıcıya
            // gönderilecek şeyler değil.
            if let job {
                headers[CloudHTTP.jobIDHeader] = job.jobID
                headers[CloudHTTP.partHeader] = job.part
            }

        case .userProvidedKey:
            url = Self.url(base: provider.directBaseURL, appending: [path])
            guard let key = store.key(for: provider), !key.isEmpty else {
                throw AuraError.cloudCredentialsMissing(provider: provider.rawValue)
            }
            switch provider {
            case .anthropic:
                headers["x-api-key"] = key
                headers["anthropic-version"] = Self.anthropicVersion
            case .groq:
                headers["Authorization"] = "Bearer \(key)"
            }
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 120
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    /// Taban adresin sonuna yol parçalarını TEK eğik çizgiyle ekler.
    ///
    /// Eskiden `appendingPathComponent` zinciri kullanılıyordu ve proxy öneki
    /// baştaki eğik çizgiyle ("/v1/proxy/groq") veriliyordu. Taban adres "/"
    /// ile bittiğinde ya da kendi alt yolu olduğunda sonucun çift eğik çizgi
    /// içerip içermediği Foundation sürümüne bağlıydı — ve sözleşmenin en
    /// merkezi satırı (`{taban}/v1/proxy/groq/v1/audio/transcriptions`) buna
    /// dayanıyordu. Parçalar burada açıkça bölünüp yeniden birleştiriliyor;
    /// sonuç girdinin yazımından bağımsız.
    static func url(base: URL, appending parts: [String]) -> URL {
        // Bileşenlere ayrılamayan bir taban adres beklenmiyor; yine de
        // çökmek yerine eski davranışa düşüyoruz.
        let fallback = parts.reduce(base) { $0.appendingPathComponent($1) }

        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return fallback
        }

        var segments: [String] = []
        for piece in [components.path] + parts {
            // Boş alt diziler atılıyor: "//" ve baştaki/sondaki "/" kaybolur.
            for segment in piece.split(whereSeparator: { $0 == "/" }) {
                segments.append(String(segment))
            }
        }
        components.path = "/" + segments.joined(separator: "/")
        return components.url ?? fallback
    }

    public func hasCredentials(for provider: CloudProvider) -> Bool {
        // `makeRequest` ile AYNI kural (boş değer de eksik): ikisi ayrışırsa
        // "hazır" görünen bir rota ilk istekte `cloudCredentialsMissing`
        // fırlatırdı.
        switch route {
        case .proxy:
            return !(store.sessionToken() ?? "").isEmpty
        case .userProvidedKey:
            return !(store.key(for: provider) ?? "").isEmpty
        }
    }

    /// Bulut boru hattının İKİ ayağı da (deşifre + özetleme) kimliğe sahip mi.
    ///
    /// Bulut modunun "seçilebilir / kayda başlanabilir" olup olmadığının TEK
    /// kaynağı bu olmalı. Eskiden Dashboard yalnızca ağa bakıyordu: kullanıcı
    /// Online kartını seçip 45 dakika kaydediyor, işleme kesin olarak
    /// `cloudCredentialsMissing` ile düşüyordu. Kodun kendi ilkesi "hazırlık
    /// kaydın başında denetlenir" ve bulut için uygulanmamıştı.
    public var isCloudReady: Bool {
        CloudProvider.allCases.allSatisfy { hasCredentials(for: $0) }
    }
}
