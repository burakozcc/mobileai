//
//  CloudCredentialValidator.swift
//  AuraVoice
//
//  Girilen kimlik bilgisini KAYDETMEDEN ÖNCE sağlayıcıya sorar.
//
//  "Kaydedildi" demek ucuz ve yanıltıcı: kullanıcı yanlış anahtar girip
//  Ayarlar'da yeşil tik görür, hatayı ancak 40 dakikalık bir toplantıyı
//  kaydettikten sonra öğrenir. Bunun yerine ücretsiz ve jetonsuz olan
//  `GET /v1/models` uç noktasına bir istek atıp gerçekten çalıştığını
//  doğruluyoruz.
//
//  DURUM: `CloudCredentialValidator`ın uygulamada çağrı yeri YOK. Anahtar
//  girme arayüzü bilinçli olarak açılmadı (bkz. `CloudCredentials.swift`
//  başı); doğrulayıcı yalnız `.userProvidedKey` geliştirme rotası için
//  duruyor. Proxy rotasında `GET {taban}/v1/proxy/{sağlayıcı}/v1/models`
//  yolu KURULABİLİR ama hiçbir akış onu çağırmıyor — sunucunun bu yolu
//  karşılaması gerekmiyor (PROXY-SOZLESMESI.md §3.4).
//

import Foundation

public enum CredentialValidation: Sendable, Equatable {
    case untested
    case testing
    case valid
    case invalid(String)

    public var isValid: Bool { self == .valid }
}

public extension CloudRequestBuilder {

    /// Sağlayıcının model listesi uç noktasına kimlik doğrulama isteği.
    func makeValidationRequest(provider: CloudProvider) throws -> URLRequest {
        // Her iki sağlayıcı da OpenAI uyumlu `v1/models` sunuyor; taban URL
        // farkı `directBaseURL` içinde zaten çözülmüş durumda.
        try makeRequest(provider: provider, path: "v1/models", body: nil, method: "GET")
    }
}

public struct CloudCredentialValidator: Sendable {

    private let builder: CloudRequestBuilder
    private let session: URLSession

    public init(builder: CloudRequestBuilder, session: URLSession = .shared) {
        self.builder = builder
        self.session = session
    }

    /// Sağlayıcıya ulaşıp kimliğin kabul edildiğini doğrular.
    public func validate(provider: CloudProvider) async -> CredentialValidation {
        do {
            let request = try builder.makeValidationRequest(provider: provider)
            // Doğrulama kullanıcı beklerken yapılıyor: tek deneme, geri çekilme yok.
            _ = try await CloudHTTP.perform(
                request,
                session: session,
                provider: provider.rawValue,
                maxAttempts: 1
            )
            return .valid
        } catch let error as AuraError {
            return .invalid(error.errorDescription ?? String(localized: "Doğrulanamadı"))
        } catch {
            return .invalid(error.localizedDescription)
        }
    }
}

// MARK: - Varsayılan Rota

public extension CloudRoute {

    /// Info.plist'te `AuraCloudProxyBaseURL` tanımlıysa proxy, değilse
    /// `.userProvidedKey` (yalnız geliştirme rotası; anahtar arayüzü yok,
    /// yani pratikte "bulut kullanılamıyor").
    ///
    /// Tek doğruluk kaynağı: hem işleme motoru hem Ayarlar ekranı buradan
    /// okur, aksi halde ikisi farklı moda düşüp kullanıcıyı yanıltabilir.
    static func makeDefault(bundle: Bundle = .main) -> CloudRoute {
        if let raw = bundle.object(forInfoDictionaryKey: "AuraCloudProxyBaseURL") as? String,
           let url = URL(string: raw), url.scheme == "https" {
            return .proxy(baseURL: url)
        }
        return .userProvidedKey
    }

    /// Rota doğrudan-sağlayıcı (geliştirme) rotası mı.
    ///
    /// Adı tarihsel: bireysel kullanıcıya anahtar girdiren bir yüzey hiç
    /// olmadı. Bu `true` iken arayüzün "kendi API anahtarın" demesi kullanıcıyı
    /// var olmayan bir ekrana yollar; doğru soru `isCloudReady`.
    var requiresUserKeys: Bool {
        if case .userProvidedKey = self { return true }
        return false
    }
}

public extension CloudRequestBuilder {

    /// Uygulamanın varsayılan rotası ve Keychain deposuyla kurulmuş kurucu.
    ///
    /// Dashboard ve Ayarlar "bulut kullanılabilir mi" sorusunu motorun
    /// kullandığı AYNI rota ve depo üzerinden sorabilsin diye:
    /// `CloudRequestBuilder.makeDefault().isCloudReady`.
    static func makeDefault(
        store: any CloudCredentialStore = KeychainCredentialStore(),
        bundle: Bundle = .main
    ) -> CloudRequestBuilder {
        CloudRequestBuilder(route: .makeDefault(bundle: bundle), store: store)
    }
}
