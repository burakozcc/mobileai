//
//  ProcessingRouter.swift
//  AuraVoice
//
//  Kota kontrolü → motor seçimi → kota düşümü zinciri.
//
//  Kota İKİ HAVUZLU (`QuotaLane`): cihaz içi ve bulut dakikaları ayrı
//  sayılıyor. Zincirin iki ucu bu yüzden farklı havuza bakabiliyor —
//  kapıda İSTENEN modun havuzu, düşümde işi GERÇEKTEN yapan motorun
//  havuzu. Bulut isteği cihaz içi motora düştüğünde ikisi ayrışıyor.
//
//  Şablona göre düzeltmeler:
//   • `processingTimeSeconds` artık gerçekten ölçülüyor (şablonda
//     `CFAbsoluteTimeGetCurrent() - CFAbsoluteTimeGetCurrent()` daima 0 dönüyordu).
//   • Motorlar protokol üzerinden enjekte ediliyor → WhisperKit/ExecuTorch
//     entegrasyonu bu dosyaya dokunmadan takılabilir, testte sahte motor verilebilir.
//   • Kota yalnızca başarılı işlemede düşülüyor; hata durumunda kullanıcı
//     dakikasını kaybetmiyor.
//   • Aynı kayıt (aynı ses dosyası) en fazla BİR KEZ faturalanıyor
//     (`billingKey`, `QuotaManager.deductUsageOnce`): sonuç üretilip not
//     kalıcılaşmadan ölen uygulamada yeniden işleme ikinci kez ödetmiyor.
//

import Foundation

public final class ProcessingRouter: Sendable {

    /// Kota dolduğunda kaydı BİZ kapatıyoruz, ama ses o ana kadar yazılmaya
    /// devam ediyor: durdurmayı tetikleyen örneklenmiş süre ile dosyaya yazılan
    /// gerçek süre arasında birkaç yüz milisaniye fark oluşuyor. Bu fark, tam
    /// olarak kotayı doldurduğu için durdurulmuş 45 dakikalık bir toplantıyı
    /// "yetersiz kota" diye çöpe atıyordu. Tolerans o yüzden var; faturalanan
    /// süre yine de bakiyeye kırpılıyor, yani kullanıcı sahip olmadığı dakikayı
    /// hiçbir koşulda harcamıyor.
    ///
    /// 2 saniye bilinçli olarak dar: gerçek aşım ses tamponu boyutu (16 kHz'de
    /// birkaç yüz ms) artı durdurma gecikmesi kadar. Daha geniş bir tolerans,
    /// "bakiyesi yetmeyen kayıt reddedilir" kuralını anlamsızlaştırırdı.
    public static let overrunToleranceSeconds: Double = 2

    /// Faturalandırma artışı: 6 saniye (0,1 dakika).
    ///
    /// Saniye saniye faturalamak kullanıcıya anlamsız kesirler gösteriyor
    /// ("12,37 dakika kullandın"); dakikaya yuvarlamak ise 61 saniyelik bir
    /// kayıt için iki dakika almak demek. 6 saniye ikisinin ortası ve
    /// telekomda yerleşik bir birim: 55 saniyelik kayıt tam 1 dakika düşüyor.
    public static let billingIncrementSeconds: Double = 6

    /// Faturalanacak süre: yukarı yuvarlanmış, bakiyeye kırpılmış.
    static func billableSeconds(for duration: Double, available: Double) -> Double {
        guard duration > 0 else { return 0 }
        let increments = (duration / billingIncrementSeconds).rounded(.up)
        return min(increments * billingIncrementSeconds, max(0, available))
    }

    private let offlineEngine: any ProcessingEngineProtocol
    private let onlineEngine: any ProcessingEngineProtocol
    private let quotaManager: QuotaManager
    /// Cihaz içi motorun gerçekten çalışabileceği (ASR modeli kurulu) mu.
    private let isOfflineUsable: @Sendable () -> Bool
    /// Ağın kesinlikle olmadığı durum. `NWPathMonitor` bir garanti değil ipucu.
    private let isNetworkOffline: @Sendable () -> Bool

    public init(
        offlineEngine: any ProcessingEngineProtocol = OfflineProcessingEngine(),
        onlineEngine: any ProcessingEngineProtocol = OnlineProcessingEngine.makeDefault(),
        quotaManager: QuotaManager = .shared,
        isOfflineUsable: @escaping @Sendable () -> Bool = { OfflineModelManager.activeVariant() != nil },
        isNetworkOffline: @escaping @Sendable () -> Bool = { NetworkMonitor.shared.isDefinitelyOffline }
    ) {
        self.offlineEngine = offlineEngine
        self.onlineEngine = onlineEngine
        self.quotaManager = quotaManager
        self.isOfflineUsable = isOfflineUsable
        self.isNetworkOffline = isNetworkOffline
    }

    public func execute(request: ProcessingRequest) async throws -> ProcessingResult {
        try await execute(request: request, progress: nil)
    }

    public func execute(
        request: ProcessingRequest,
        progress: ProcessingProgress?
    ) async throws -> ProcessingResult {

        // Bu kayıt daha önce BAŞARIYLA faturalandıysa (sonuç üretildi ama not
        // kalıcılaşmadan uygulama öldü, kullanıcı şimdi yeniden işliyor) kota
        // kapıları uygulanmıyor: dakikası zaten ödenmiş bir kaydı "dakikan
        // yetmiyor" diye reddetmek, kullanıcıyı parasını verdiği sonuçtan
        // mahrum bırakırdı. Bu okuma yalnızca kapı için; asıl karar aşağıda
        // `deductUsageOnce` içinde kilit altında yeniden veriliyor.
        let billingKey = Self.billingKey(for: request)
        let alreadyBilled = billingKey.map { quotaManager.hasBilled($0) } ?? false

        // Kota kapısı mod dalından ÖNCE: iki mod da ölçülüyor. Ölçülen havuz
        // ise moda göre değişiyor — cihaz içi işleme bulut dakikasını, bulut
        // işleme cihaz içi dakikasını yakmıyor.
        let requestedLane = QuotaLane(mode: request.mode)
        guard hasRoom(for: request.durationSeconds, lane: requestedLane, alreadyBilled: alreadyBilled) else {
            throw AuraError.insufficientQuota(
                requiredSeconds: request.durationSeconds,
                availableSeconds: quotaManager.getRemainingSeconds(requestedLane),
                lane: requestedLane
            )
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let (raw, billedLane) = try await run(request: request, progress: progress, alreadyBilled: alreadyBilled)
        let elapsed = CFAbsoluteTimeGetCurrent() - startTime

        // Faturalanan havuz, işi GERÇEKTEN yapan motorunki. Bulut isteği cihaz
        // içi motora düştüğünde `billedLane` `.offline` dönüyor: sağlayıcıya
        // tek kuruş ödemediğimiz bir iş için kullanıcının bulut dakikasını
        // almak, ayrımı anlamsız kılardı.
        //
        // Bakiye burada yeniden okunuyor: yedeğe düşüldüyse baştaki okuma
        // başka bir havuza aitti ve kırpma yanlış tavana göre yapılırdı.
        let billableSeconds = Self.billableSeconds(
            for: request.durationSeconds,
            available: quotaManager.getRemainingSeconds(billedLane)
        )

        // Dakika yalnızca sonuç üretildikten sonra düşülür — ve aynı kayıt
        // için EN FAZLA BİR KEZ. Kayıt daha önce başarıyla faturalandıysa
        // (iki ekranın yarışı, çift dokunuş, not yazılmadan ölen uygulama)
        // ikinci düşüm yapılmıyor. Başarısız denemeler hiç faturalanmadığı
        // için deftere girmiyor: onlardan sonraki ilk başarılı tekrar
        // faturalanıyor. Havuz da fark etmiyor: önce cihaz içinde ödenmiş bir
        // kayıt sonradan bulutta işlenirse yine ikinci kez ödenmiyor.
        let chargedSeconds: Double
        if let billingKey {
            let charged = try quotaManager.deductUsageOnce(
                durationSeconds: billableSeconds,
                lane: billedLane,
                billingKey: billingKey
            )
            chargedSeconds = charged ? billableSeconds : 0
        } else {
            try quotaManager.deductUsage(durationSeconds: billableSeconds, lane: billedLane)
            chargedSeconds = billableSeconds
        }

        return ProcessingResult(
            rawTranscript: raw.rawTranscript,
            summaryMarkdown: raw.summaryMarkdown,
            detectedLanguage: raw.detectedLanguage,
            // Gerçekten DÜŞÜLEN dakika: ikinci kez işlenen kayıtta sıfır.
            usedMinutes: chargedSeconds / 60.0,
            processingTimeSeconds: elapsed,
            segments: raw.segments
        )
    }

    /// Bir havuzda bu kaydı çalıştıracak yer var mı.
    ///
    /// Tolerans hem baştaki kapıda hem yedeğe düşme kapısında aynı olsun diye
    /// tek yerde: ikisi ayrışsaydı, baştan geçen bir kayıt yedekte kıl payı
    /// reddedilebilirdi.
    ///
    /// Daha önce faturalanmış kayıt her zaman sığar: ondan bir daha dakika
    /// düşülmeyecek (`deductUsageOnce`).
    private func hasRoom(for duration: Double, lane: QuotaLane, alreadyBilled: Bool) -> Bool {
        if alreadyBilled { return true }
        return quotaManager.getRemainingSeconds(lane) + Self.overrunToleranceSeconds >= duration
    }

    /// Aynı kaydın iki kez faturalanmasını engelleyen anahtar.
    ///
    /// `ProcessingRequest` not kimliği taşımıyor; ama her notun TEK ve
    /// değişmeyen bir ses dosyası var (`rec_<UUID>.wav`) ve hem kayıt ekranı
    /// hem not detayındaki yeniden işleme aynı dosyayı gönderiyor. Dosya adı
    /// bu yüzden notun kimliği kadar kararlı. Klasör yolu BİLEREK dışarıda:
    /// uygulama kapsayıcısının yolu güncellemeyle değişebiliyor, ad değişmiyor.
    ///
    /// İleride isteğe not kimliği eklenirse anahtar YİNE dosya adı kalmalı:
    /// anahtarın biçimi değişirse eski biçimle faturalanmış notlar defterde
    /// bulunamaz ve bir kez daha faturalanır.
    ///
    /// `nil` → anahtar çıkarılamadı; tekilleştirme yapılmaz, düz faturalanır.
    static func billingKey(for request: ProcessingRequest) -> String? {
        let name = request.audioFileURL.lastPathComponent
        guard !name.isEmpty, name != "/" else { return nil }
        return "audio:" + name
    }

    // MARK: Motor seçimi

    /// Bulut yolu çalışmazsa cihaz içi motora düşer.
    ///
    /// Neden burada: kayıt zaten alınmış ve kullanıcı sonucu bekliyor. Bulut
    /// erişilemiyorken diskte çalışır bir model dururken kaydı hataya
    /// göndermek, ürünün asıl vaadini boşa çıkarmak olurdu.
    ///
    /// Dönen havuz, sonucu ÜRETEN motorun havuzu — faturalandırma onu kullanıyor.
    ///
    /// `alreadyBilled`: kayıt daha önce faturalandı; yedeğe düşme kapısı
    /// cihaz içi bakiyeye bakmıyor, çünkü yedekten de dakika düşülmeyecek.
    private func run(
        request: ProcessingRequest,
        progress: ProcessingProgress?,
        alreadyBilled: Bool
    ) async throws -> (ProcessingResult, QuotaLane) {

        guard request.mode == .onlineCloudFast else {
            let result = try await offlineEngine.process(request: request, progress: progress)
            return (result, .offline)
        }

        // Ağ kesinlikle yoksa buluta hiç uğramıyoruz: zaman aşımlarını
        // beklemenin tek sonucu kullanıcıyı yarım dakika oyalamak olurdu.
        // Bu kural KOŞULSUZ — cihaz içi model de yoksa buluta gitmek yine
        // boşuna, kullanıcının görmesi gereken şey gerçek sebep.
        if isNetworkOffline() {
            // Cihaz içi havuzun boş olması burada `networkUnavailable` olarak
            // bildiriliyor, `insufficientQuota` olarak değil: kullanıcının
            // İSTEDİĞİ modu (bulut) engelleyen şey ağ, ve bulut dakikası
            // duruyor. Ağ geldiğinde istek olduğu gibi çalışacak.
            guard isOfflineUsable(),
                  hasRoom(for: request.durationSeconds, lane: .offline, alreadyBilled: alreadyBilled)
            else {
                throw AuraError.networkUnavailable
            }
            let result = try await offlineEngine.process(request: request, progress: progress)
            return (result.appendingEngineNote(Self.offlineFallbackNote), .offline)
        }

        do {
            let result = try await onlineEngine.process(request: request, progress: progress)
            return (result, .online)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Kullanıcı "VAZGEÇ" dediyse yedeğe DÜŞME: iptal bazı katmanlardan
            // `CancellationError` olarak değil taşıma hatası (URLError
            // `.cancelled`) olarak çıkabiliyor ve o hata "yedeklenebilir"
            // sayılıyor. Denetlenmezse vazgeçen kullanıcı için cihaz içi
            // motor baştan çalışır, not tamamlanır ve dakika düşerdi.
            if Task.isCancelled || Self.isTransportCancellation(error) {
                throw CancellationError()
            }

            // Kota ve kimlik hataları yedeklenmiyor: ikisi de cihaz içi
            // motorun çözemeyeceği, kullanıcının görmesi gereken durumlar.
            //
            // Cihaz içi havuz boşsa da yedeklenmiyor ve BULUT hatası olduğu
            // gibi yükseliyor: kullanıcının gördüğü sebep, isteğini gerçekten
            // başarısız kılan sebep olmalı.
            guard Self.isRecoverableCloudFailure(error),
                  isOfflineUsable(),
                  hasRoom(for: request.durationSeconds, lane: .offline, alreadyBilled: alreadyBilled)
            else { throw error }

            let result = try await offlineEngine.process(request: request, progress: progress)
            // Ağ-yok dalındaki notla AYNI DEĞİL: buraya bulut DENENDİKTEN
            // sonra geliniyor, gizlilik cümlesi burada doğru olmazdı.
            return (result.appendingEngineNote(Self.cloudFailureFallbackNote), .offline)
        }
    }

    /// Ağ kesinlikle yokken, buluta HİÇ GİDİLMEDEN cihaz içine düşüldüğünde
    /// yazılan not. "Ses ve metin cihazdan çıkmadı" cümlesi yalnızca bu dalda
    /// doğru: tek bir istek bile gönderilmedi.
    ///
    /// Hesaplanan özellik: `static let` olsaydı dizge ilk erişimde bir kez
    /// üretilip donardı ve sonraki dil değişikliği yansımazdı.
    ///
    /// Bu metin özetin GÖVDESİNE yazılıyor ve SwiftData'da kalıcı saklanıyor;
    /// çevrilmezse yedi dilde yarı Türkçe bir bölüm kalırdı.
    static var offlineFallbackNote: String {
        String(localized: "Buluta ulaşılamadı, bu özet cihaz içinde üretildi. Ses ve metin cihazdan çıkmadı.")
    }

    /// Bulut motoru DENENDİKTEN sonra cihaz içine düşüldüğünde yazılan not.
    ///
    /// Eskiden bu dal da yukarıdaki metni yazıyordu. Oysa buraya düşüren
    /// hataların çoğu ses yüklendikten SONRA oluşuyor: 429, 5xx, zaman aşımı,
    /// boş ya da çözümlenemeyen deşifre, çok parçalı yüklemede ikinci parçanın
    /// hatası. Ses sağlayıcıya ulaşmışken özete kalıcı olarak "ses cihazdan
    /// çıkmadı" yazmak, ürünün tek vaadi hakkında yanlış beyandı. "Buluta
    /// ulaşılamadı" da yanlıştı: 429 veren sunucuya ulaşılmıştır.
    ///
    /// Hangi hatanın yüklemeden önce, hangisinin sonra oluştuğunu buradan
    /// güvenle ayıramıyoruz (bağlantı kopması da yüklemenin ortasında
    /// olabilir); bu yüzden tek ve temkinli bir cümle var.
    static var cloudFailureFallbackNote: String {
        String(localized: "Bulut işleme tamamlanamadı, bu özet cihaz içinde üretildi. Ses buluta gönderilmiş olabilir.")
    }

    /// URLSession'ın iptal edilen istek için fırlattığı taşıma hatası mı.
    static func isTransportCancellation(_ error: any Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return urlError.code == .cancelled
    }

    /// Cihaz içi motora düşmenin anlamlı olduğu hatalar.
    static func isRecoverableCloudFailure(_ error: any Error) -> Bool {
        if let aura = error as? AuraError {
            // `default` BİLEREK yok: yeni bir hata türü eklendiğinde bu
            // switch derleme hatası versin. Eskiden `default: return true`
            // vardı ve sayılmayan altı case'in hepsi sessizce "yedeklenebilir"
            // sayılıyordu — en kötüsü `.offlineModelMissing`, çünkü bulut yolu
            // onu bildirdiğinde router "modelim yok" diyen motoru çağırıyordu.
            switch aura {
            case .networkUnavailable, .cloudRateLimited, .audioTooLargeForCloud, .engineFailure:
                return true
            case .cloudQuotaExhausted:
                // Sunucu "bulut dakikan bitti" dedi (HTTP 402). Yedeklenirse
                // kayıt sessizce cihaz içi havuzdan faturalanır ve kullanıcı
                // bulut dakikasının bittiğini hiç öğrenmez — yerel kapıdaki
                // `insufficientQuota` ile aynı gerekçe.
                return false
            case .cloudCredentialsMissing, .cloudAuthenticationFailed, .cloudRefused,
                 .insufficientQuota, .quotaStorageUnavailable, .offlineModelMissing,
                 .diarizationModelMissing, .microphonePermissionDenied,
                 .calendarPermissionDenied, .notificationPermissionDenied,
                 .audioEngineFailure:
                // Bunlar cihaz içi motorun çözebileceği şeyler değil; yedeğe
                // düşmek kullanıcıdan gerçek sebebi saklardı.
                return false
            }
        }
        // İptal bir taşıma arızası değil, kullanıcının kararı.
        if isTransportCancellation(error) { return false }
        // URLError ve benzeri taşıma hataları.
        return error is URLError
    }
}

// Her iki motor da artık gerçek: OfflineProcessingEngine (WhisperKit + cihaz
// içi özetleme) ve OnlineProcessingEngine (Groq + Anthropic).
