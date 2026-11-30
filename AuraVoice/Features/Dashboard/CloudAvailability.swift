//
//  CloudAvailability.swift
//  AuraVoice
//
//  "Bulut işleme bu kurulumda GERÇEKTEN yapılabilir mi?" sorusunun tek cevabı.
//
//  NEDEN AYRI BİR TİP: Bu soru iki yerde soruluyordu ve ikisi ayrışmıştı.
//  Ayarlar rotaya ve anahtarlara bakıp "KAPALI" yazıyordu; Dashboard ise yalnız
//  ağa bakıp aynı anda "Hazır" diyor ve kayda izin veriyordu. Kullanıcı 45
//  dakika kaydediyor, işleme `cloudCredentialsMissing` ile düşüyordu — o hata
//  yedeğe de düşmüyor, yani kurtarma yolu yoktu.
//
//  Kural motorunkiyle AYNI yerden okunuyor (`CloudRequestBuilder.hasCredentials`):
//  burada ayrı bir kopyası tutulsaydı, rota mantığı değiştiğinde kapı ile motor
//  yine farklı şey söylerdi.
//

import Foundation

public enum CloudAvailability {

    /// Bulut boru hattının iki ayağı da (deşifre + özetleme) kimlik bilgisine
    /// sahip mi.
    ///
    /// İkisi birden isteniyor: yalnız biri varken başlayan kayıt, öteki adımda
    /// yine kimlik hatasıyla düşerdi.
    ///
    /// Bugünkü derlemede sonuç `false`: proxy adresi tanımlı değil, rota
    /// `.userProvidedKey`e düşüyor ve bireysel kullanıcıda anahtar girilecek
    /// bir yüzey bilinçli olarak yok.
    public static func isConfigured(
        route: CloudRoute = .makeDefault(),
        store: any CloudCredentialStore = KeychainCredentialStore()
    ) -> Bool {
        let builder = CloudRequestBuilder(route: route, store: store)
        return builder.hasCredentials(for: .groq)
            && builder.hasCredentials(for: .anthropic)
    }
}
