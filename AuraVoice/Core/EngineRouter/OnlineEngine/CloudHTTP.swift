//
//  CloudHTTP.swift
//  AuraVoice
//
//  Bulut istekleri için ortak taşıma katmanı: durum kodu eşlemesi, sunucunun
//  `retry-after` başlığına saygılı yeniden deneme ve okunabilir hata mesajları.
//
//  Buradaki her kural PROXY-SOZLESMESI.md §2.1 ve §7'de sunucuya söz olarak
//  yazılı; birini değiştiren öbürünü de değiştirmeli.
//

import Foundation

public enum CloudHTTP {

    /// Yeniden denenebilir durumlar: hız sınırı, geçici sunucu hataları.
    ///
    /// 402 (kota tükendi) BİLEREK burada değil: sunucu aynı yanıtı üç kez
    /// verirdi ve kullanıcı sonucu görmek için boşuna beklerdi.
    static let retryableStatusCodes: Set<Int> = [408, 409, 429, 500, 502, 503, 504, 529]

    /// İlk istek DAHİL toplam deneme sayısı (yani en çok 2 tekrar).
    public static let maxAttempts = 3

    // MARK: İş kimliği başlıkları

    /// Bir kaydın tüm bulut istekleri (ses parçaları + özet) için ortak kimlik.
    ///
    /// Sözleşme sunucudan "aynı işi iki kez ölçme" istiyor; kimlik olmadan
    /// sunucunun tekrarlanan bir isteği yenisinden ayırmasının yolu yoktu.
    public static let jobIDHeader = "X-Aura-Job-Id"
    /// İşin içindeki parça: ses için "2/5", özet için "summary".
    public static let partHeader = "X-Aura-Part"
    /// Aynı parçanın kaçıncı denemesi (1'den başlar).
    public static let attemptHeader = "X-Aura-Attempt"

    // MARK: Bekleme

    /// Yeniden denemeler arasındaki bekleme. Saniye alır.
    public typealias Sleeper = @Sendable (Double) async throws -> Void

    /// Gerçek bekleme. Testler kendi kapanışını veriyor: döngünün kaç kez
    /// döndüğünü ve ne kadar beklemek istediğini saniyelerce uyumadan
    /// sınayabilmek için.
    public static let defaultSleep: Sleeper = { seconds in
        try await Task.sleep(for: .seconds(seconds))
    }

    // MARK: İstek

    @discardableResult
    public static func perform(
        _ request: URLRequest,
        session: URLSession,
        provider: String,
        maxAttempts: Int = maxAttempts,
        sleep: @escaping Sleeper = defaultSleep
    ) async throws -> Data {

        let attempts = max(1, maxAttempts)
        var lastError: Error = AuraError.engineFailure(String(localized: "\(provider): istek gönderilemedi."))

        // Deneme numarası yalnızca iş kimliği taşıyan isteklere ekleniyor.
        // İş kimliğini yalnız proxy rotası koyuyor (bkz. `CloudRequestBuilder`);
        // böylece kendi başlıklarımız üçüncü taraf sağlayıcıya sızmıyor.
        let carriesJobID = request.value(forHTTPHeaderField: jobIDHeader) != nil

        for attempt in 1...attempts {
            // İptal edilmiş bir iş için yeni istek açma.
            try Task.checkCancellation()

            var attemptRequest = request
            if carriesJobID {
                attemptRequest.setValue(String(attempt), forHTTPHeaderField: attemptHeader)
            }

            do {
                let (data, response) = try await session.data(for: attemptRequest)
                guard let http = response as? HTTPURLResponse else {
                    throw AuraError.engineFailure(String(localized: "\(provider): beklenmeyen yanıt tipi."))
                }

                if (200..<300).contains(http.statusCode) {
                    return data
                }

                let error = mapError(status: http.statusCode, data: data, provider: provider)

                guard retryableStatusCodes.contains(http.statusCode), attempt < attempts else {
                    throw error
                }
                lastError = error
                let delay = backoffSeconds(attempt: attempt, response: http)
                try await sleep(delay)

            } catch let error as AuraError {
                // Yeniden denenmeyecek hatalar doğrudan yukarı çıkar.
                throw error
            } catch let urlError as URLError {
                // İPTAL bir ağ hatası DEĞİL. Eskiden `default` dalına düşüp
                // "ağ hatası — cancelled" oluyor, üstüne yeniden deneniyordu.
                // Sonuç: "VAZGEÇ" diyen kullanıcı için ya cihaz içi yedek
                // özet üretilip dakika düşülüyor ya da ekranda "İşleme
                // durduruldu" yerine ağ hatası görünüyordu.
                if urlError.code == .cancelled || Task.isCancelled {
                    throw CancellationError()
                }

                let mapped: AuraError = switch urlError.code {
                case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                    .networkUnavailable
                case .timedOut:
                    .engineFailure(String(localized: "\(provider): istek zaman aşımına uğradı."))
                default:
                    .engineFailure(String(localized: "\(provider): ağ hatası — \(urlError.localizedDescription)"))
                }
                guard attempt < attempts, urlError.code != .notConnectedToInternet else {
                    throw mapped
                }
                lastError = mapped
                try await sleep(backoffSeconds(attempt: attempt, response: nil))
            }
        }

        throw lastError
    }

    // MARK: Hata eşlemesi

    static func mapError(status: Int, data: Data, provider: String) -> AuraError {
        let detail = extractMessage(from: data) ?? "HTTP \(status)"

        switch status {
        case 401, 403:
            return .cloudAuthenticationFailed(provider: provider)
        case 402:
            // Sunucunun "bulut dakikan bitti" kodu (sözleşme §7.1). Ayrı bir
            // hata: yeniden denenmiyor ve cihaz içi motora yedeklenmiyor.
            return .cloudQuotaExhausted
        case 413:
            return .engineFailure(String(localized: "\(provider): istek çok büyük. Kayıt parçalanmalı."))
        case 429:
            return .cloudRateLimited(provider: provider)
        case 500...599:
            return .engineFailure(String(localized: "\(provider) geçici olarak hizmet veremiyor (\(status)). Offline moda geçebilirsin."))
        default:
            return .engineFailure("\(provider): \(detail)")
        }
    }

    /// Hata gövdesinden kullanıcıya gösterilebilir metni çıkarır.
    ///
    /// Üç biçim tanınıyor:
    ///   • `{"error": {"message": "…"}}` — Anthropic, Groq/OpenAI ve AuraVoice
    ///     proxy'sinin KENDİ uç noktaları (sözleşme §7.2'deki kanonik biçim).
    ///   • `{"error": "…"}` — düz dizge. Kurumsal uç noktaların eski yorumu
    ///     bunu vaat ediyordu ama çözücü okuyamıyordu; kullanıcı sunucunun
    ///     gerekçesi yerine "AuraVoice: HTTP 400" görüyordu.
    ///   • `{"message": "…"}` — üst düzey alan.
    static func extractMessage(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 }
        }
        if let error = object["error"] as? [String: Any],
           let message = error["message"] as? String, !message.isEmpty {
            return message
        }
        if let message = object["error"] as? String, !message.isEmpty {
            return message
        }
        return object["message"] as? String
    }

    /// Sunucu `retry-after` verdiyse ona uyar, yoksa üstel geri çekilme.
    static func backoffSeconds(attempt: Int, response: HTTPURLResponse?) -> Double {
        if let header = response?.value(forHTTPHeaderField: "retry-after"),
           let seconds = Double(header), seconds > 0 {
            return min(seconds, 30)
        }
        return min(pow(2.0, Double(attempt - 1)), 8)
    }
}
