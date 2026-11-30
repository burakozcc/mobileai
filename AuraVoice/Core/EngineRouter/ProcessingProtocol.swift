//
//  ProcessingProtocol.swift
//  AuraVoice
//
//  Online / Offline motorların ortak sözleşmesi ve veri modelleri.
//

import Foundation

public enum ProcessingMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case offlineZeroCloud = "OFFLINE_ZERO_CLOUD"
    case onlineCloudFast = "ONLINE_CLOUD_FAST"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .offlineZeroCloud: return String(localized: "Offline")
        case .onlineCloudFast:  return String(localized: "Online")
        }
    }

    public var subtitle: String {
        switch self {
        case .offlineZeroCloud: return String(localized: "Cihaz içi · Zero-Cloud")
        case .onlineCloudFast:  return String(localized: "Bulut · Yüksek hız")
        }
    }

    public var systemImage: String {
        switch self {
        case .offlineZeroCloud: return "lock.shield.fill"
        case .onlineCloudFast:  return "bolt.horizontal.fill"
        }
    }

    /// Kullanıcıya gizlilik vaadini net anlatan tek satır.
    public var privacyStatement: String {
        switch self {
        case .offlineZeroCloud:
            return String(localized: "Ses ve metin cihazdan hiç çıkmaz. Uçuş modunda dahi çalışır.")
        case .onlineCloudFast:
            return String(localized: "Ses şifreli olarak işlenmek üzere buluta gönderilir.")
        }
    }
}

public enum SummaryTemplate: String, Codable, CaseIterable, Sendable, Identifiable {
    case meetingNotes = "Toplantı Özeti & Aksiyonlar"
    case phoneCallSummary = "Telefon Görüşmesi Özeti"
    case quickNotes = "Hızlı Not & Fikirler"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .meetingNotes:     return "person.2.fill"
        case .phoneCallSummary: return "phone.fill"
        case .quickNotes:       return "lightbulb.fill"
        }
    }

    /// Kısa etiket (segment kontrolü için).
    public var shortTitle: String {
        switch self {
        case .meetingNotes:     return String(localized: "Toplantı")
        case .phoneCallSummary: return String(localized: "Görüşme")
        case .quickNotes:       return String(localized: "Hızlı Not")
        }
    }
}

public struct ProcessingRequest: Sendable {
    public let audioFileURL: URL
    public let durationSeconds: Double
    public let mode: ProcessingMode
    public let summaryTemplate: SummaryTemplate

    public init(
        audioFileURL: URL,
        durationSeconds: Double,
        mode: ProcessingMode,
        summaryTemplate: SummaryTemplate
    ) {
        self.audioFileURL = audioFileURL
        self.durationSeconds = durationSeconds
        self.mode = mode
        self.summaryTemplate = summaryTemplate
    }
}

public struct ProcessingResult: Sendable {
    public let rawTranscript: String
    public let summaryMarkdown: String
    public let detectedLanguage: String
    public let usedMinutes: Double
    public let processingTimeSeconds: Double
    /// Zaman damgalı transkript parçaları. Motor segment üretmiyorsa boştur.
    public let segments: [TranscriptSegment]

    public init(
        rawTranscript: String,
        summaryMarkdown: String,
        detectedLanguage: String,
        usedMinutes: Double,
        processingTimeSeconds: Double,
        segments: [TranscriptSegment] = []
    ) {
        self.rawTranscript = rawTranscript
        self.summaryMarkdown = summaryMarkdown
        self.detectedLanguage = detectedLanguage
        self.usedMinutes = usedMinutes
        self.processingTimeSeconds = processingTimeSeconds
        self.segments = segments
    }
}

/// İşleme boru hattının kullanıcıya gösterilebilir aşamaları.
///
/// Eskiden ekran tüm süre boyunca "Özet çıkarılıyor…" yazıyordu — oysa 45
/// dakikalık bir kayıtta zamanın neredeyse tamamı transkripsiyonda geçiyor.
/// Kullanıcı yanlış aşamayı dakikalarca donuk görünce takıldığını sanıp
/// uygulamayı öldürüyordu.
public enum ProcessingStage: String, Sendable, CaseIterable {

    /// Buluta yükleme.
    case uploading
    /// Cihaz içi transkripsiyon.
    case transcribing
    case diarizing
    case summarizing

    /// Etiket MODDAN BAĞIMSIZ.
    ///
    /// Eskiden seçilen moda bakılıyordu ve bulut erişilemediğinde cihaz içine
    /// düşen bir kayıt boyunca ekranda "Buluta yükleniyor" yazıyordu —
    /// özetin sonuna eklenen "ses cihazdan çıkmadı" notunun tam tersi.
    /// Aşamayı gerçekte çalışan motor bildiriyor.
    public var label: String {
        switch self {
        case .uploading:    return String(localized: "Buluta yükleniyor")
        case .transcribing: return String(localized: "Cihaz içi transkripsiyon")
        case .diarizing:    return String(localized: "Konuşmacılar ayrıştırılıyor")
        case .summarizing:  return String(localized: "Özet çıkarılıyor")
        }
    }
}

/// Aşama ve o aşamanın 0...1 ilerlemesi.
public typealias ProcessingProgress = @Sendable (ProcessingStage, Double) -> Void

/// Özet markdown'ının sonuna görünür "Not" bölümü ekleyen ortak yardımcı.
///
/// NEDEN AYRI BİR TİP: aynı bölümü üç yer yazıyor — router (cihaz içine
/// düşüldü), bulut motoru (bulut özetleme başarısız, cihaz içi özet kullanıldı)
/// ve bulut özetleyici (özet jeton sınırında kesildi). Son ikisi eskiden
/// `_( … )_` biçiminde bir meta satırı ekliyordu; `SummaryDocument` o satırı
/// `meta` alanına atıyor ve hiçbir görünüm `meta`yı çizmiyor. Sonuç: kesilmiş
/// bulut özeti tam gibi, cihaz içi yedek özet de bulut özeti gibi sunuluyordu.
/// Üçü de artık buradan geçiyor ve gerçek bir bölüm olarak görünüyor.
public enum SummaryEngineNote {

    /// Bölüm başlığı. Hesaplanan özellik: `static let` olsaydı dizge ilk
    /// erişimde donar, sonraki dil değişikliği yansımazdı.
    ///
    /// Yalnızca başlık sözcüğü çevriliyor; kalın işaretleri KODDA kalıyor —
    /// çevirmen bozarsa `SummaryDocument` bölümü tanımazdı.
    static var heading: String {
        "**" + String(localized: "Not") + "**"
    }

    /// `markdown`ın sonuna `text`i tek maddelik (ya da var olan Not bölümüne
    /// eklenen) bir not olarak yazar.
    public static func appending(_ text: String, to markdown: String) -> String {
        // Not TEK madde: araya giren satır sonu maddeyi bölüp devamını
        // bölümsüz, başıboş bir paragrafa çevirirdi.
        let line = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return trimmed }

        let bullet = "- " + line
        guard !trimmed.isEmpty else { return heading + "\n" + bullet }

        // Özet zaten bir Not bölümüyle bitiyorsa ikinci bir başlık açmıyoruz:
        // arka arkaya iki "Not" kartı aynı şeyin iki kez söylendiği izlenimini
        // verirdi.
        if endsWithNoteSection(trimmed) {
            return trimmed + "\n" + bullet
        }
        return trimmed + "\n\n" + heading + "\n" + bullet
    }

    /// Son bölüm Not bölümü mü (başlıktan sonra yalnızca maddeler geliyor mu).
    private static func endsWithNoteSection(_ markdown: String) -> Bool {
        let lines = markdown
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard let index = lines.lastIndex(of: heading) else { return false }
        let tail = lines[lines.index(after: index)...]
        return !tail.isEmpty && tail.allSatisfy { $0.hasPrefix("- ") }
    }
}

public extension ProcessingResult {

    /// Özetin sonuna görünür bir "Not" bölümü ekler.
    ///
    /// Motorun beklenenden farklı olduğu durumlar (bağlantı yokken cihaz içine
    /// düşmek gibi) kullanıcıdan gizlenmemeli. Meta satırı (`_..._`) kullanmıyoruz
    /// çünkü hiçbir görünüm onu render etmiyor; bu bölüm gerçek bir bölüm olarak
    /// görünüyor ve `SummaryDocument` sözleşmesini bozmuyor.
    func appendingEngineNote(_ text: String) -> ProcessingResult {
        ProcessingResult(
            rawTranscript: rawTranscript,
            summaryMarkdown: SummaryEngineNote.appending(text, to: summaryMarkdown),
            detectedLanguage: detectedLanguage,
            usedMinutes: usedMinutes,
            processingTimeSeconds: processingTimeSeconds,
            segments: segments
        )
    }
}

public protocol ProcessingEngineProtocol: Sendable {
    func process(request: ProcessingRequest) async throws -> ProcessingResult
    func process(request: ProcessingRequest, progress: ProcessingProgress?) async throws -> ProcessingResult
}

public extension ProcessingEngineProtocol {

    /// İlerleme bildirmeyen motorlar için varsayılan — mevcut sahte motorlar
    /// ve testler tek metodu uygulamaya devam edebiliyor.
    func process(request: ProcessingRequest, progress: ProcessingProgress?) async throws -> ProcessingResult {
        try await process(request: request)
    }
}

// MARK: - Hata Tipleri

public enum AuraError: LocalizedError, Sendable, Equatable {
    /// `lane` olmadan bu hata kullanıcıya yanlış şey söylüyordu: iki havuz
    /// ayrıldıktan sonra "dakikan bitti" cümlesi, hangi dakikanın bittiğini
    /// söylemediği sürece eyleme dönük değil — bulut dakikası bitmişken
    /// kullanıcının cihaz içi modda kaydı sürdürebileceğini gizliyordu.
    case insufficientQuota(requiredSeconds: Double, availableSeconds: Double, lane: QuotaLane)
    case quotaStorageUnavailable
    case microphonePermissionDenied
    case calendarPermissionDenied
    case notificationPermissionDenied
    case audioEngineFailure(String)
    case offlineModelMissing
    case diarizationModelMissing
    case networkUnavailable
    case engineFailure(String)
    case cloudCredentialsMissing(provider: String)
    case cloudAuthenticationFailed(provider: String)
    case cloudRateLimited(provider: String)
    /// Sağlayıcının güvenlik sınıflandırıcısı isteği reddetti (HTTP 200 + refusal).
    case cloudRefused(category: String)
    case audioTooLargeForCloud(megabytes: Double, limitMegabytes: Double)
    /// Sunucu "bulut dakikan bitti" dedi (HTTP 402, PROXY-SOZLESMESI.md §7.1).
    ///
    /// `insufficientQuota`dan AYRI: o, cihazdaki bakiyeye bakan yerel kapının
    /// hatası ve sayı taşıyor. Bu ise sunucunun hükmü — cihazdaki bakiye hâlâ
    /// dakika gösterirken de gelebilir (başka cihazda harcanmış, senkron
    /// gecikmiş). Elimizde güvenilir bir sayı olmadığı için sayı da taşımıyor.
    ///
    /// Ayrı bir case olmasının asıl nedeni yedeklenebilirlik: genel
    /// `engineFailure`a düşseydi router kaydı sessizce cihaz içi motorda
    /// işleyip cihaz içi havuzdan faturalar, kullanıcı bulut dakikasının
    /// bittiğini hiç öğrenmezdi.
    case cloudQuotaExhausted

    public var errorDescription: String? {
        switch self {
        case let .insufficientQuota(required, available, lane):
            // İki ayrı dizge, tek şablona havuz adı yerleştirmek yerine: "Bulut"
            // ve "Cihaz içi" cümle içinde farklı ekler alıyor ve çevirmenin
            // yerleştirilen sözcüğü göremediği bir şablon Türkçe'de de,
            // Arapça'da da bozuk cümle üretirdi.
            switch lane {
            case .online:
                return String(localized: "Bulut dakikan yetmiyor. Gerekli: \(AuraFormatSeconds.minutes(required)), kalan: \(AuraFormatSeconds.minutes(available)). Cihaz içi modda kaydı sürdürebilirsin.")
            case .offline:
                return String(localized: "Cihaz içi dakikan yetmiyor. Gerekli: \(AuraFormatSeconds.minutes(required)), kalan: \(AuraFormatSeconds.minutes(available)).")
            }
        case .quotaStorageUnavailable:
            return String(localized: "Dakika bakiyen güvenli depoya yazılamadı. Cihazı yeniden başlatıp tekrar dene.")
        case .microphonePermissionDenied:
            return String(localized: "Mikrofon izni verilmedi. Ayarlar › AuraVoice üzerinden açabilirsin.")
        case .calendarPermissionDenied:
            return String(localized: "Takvim izni verilmedi. Toplantı algılama devre dışı.")
        case .notificationPermissionDenied:
            return String(localized: "Bildirim izni verilmedi. Toplantı hatırlatmaları gönderilemez.")
        case let .audioEngineFailure(detail):
            return String(localized: "Ses motoru başlatılamadı: \(detail)")
        case .offlineModelMissing:
            return String(localized: "Cihaz içi model indirilmemiş. Offline mod için modeli indir.")
        case .diarizationModelMissing:
            return String(localized: "Konuşmacı ayrıştırma modeli indirilmemiş. Ayarlar'dan indirebilirsin.")
        case .networkUnavailable:
            return String(localized: "İnternet bağlantısı yok. Offline moda geçebilirsin.")
        case let .engineFailure(detail):
            return String(localized: "İşleme hatası: \(detail)")
        case let .cloudCredentialsMissing(provider):
            // Eskiden "Ayarlar'dan oturum aç" diyordu; Ayarlar'da oturum açma
            // yüzeyi yok ve oturum jetonu akışı iki tarafta da yazılmadı
            // (PROXY-SOZLESMESI.md §8.1). Kullanıcıyı var olmayan bir düğmeye
            // göndermektense yapabileceği tek şeyi söylüyoruz.
            return String(localized: "\(provider) erişimi yapılandırılmamış. Bulut işleme şu an kullanılamıyor; Offline modu kullanabilirsin.")
        case let .cloudAuthenticationFailed(provider):
            return String(localized: "\(provider) kimlik doğrulaması reddetti. Oturumun düşmüş olabilir.")
        case let .cloudRateLimited(provider):
            return String(localized: "\(provider) hız sınırına takıldı. Birazdan tekrar dene ya da offline modu kullan.")
        case let .cloudRefused(category):
            return String(localized: "Sağlayıcı bu içeriği işlemeyi reddetti (\(category)). Offline mod bu kısıtlamaya tabi değil.")
        case let .audioTooLargeForCloud(megabytes, limit):
            // Biçim belirteçleri korunuyor, çevrilen şey şablonun kendisi.
            return String(
                format: String(localized: "Kayıt bulut için çok büyük (%.0f MB / %.0f MB sınırı). Offline mod bu kaydı işleyebilir."),
                megabytes, limit
            )
        case .cloudQuotaExhausted:
            // Satın alma ya da "dakika ekle" yönergesi YOK: o akış henüz
            // bağlı değil (RevenueCat bekliyor) ve olmayan bir çıkışı vaat
            // etmek, hatanın kendisinden daha kötü.
            return String(localized: "Bulut dakikan bitti. Offline mod bu kotadan bağımsız çalışır.")
        }
    }
}

/// `AuraError` içinde kullanılan hafif biçimlendirici (UIComponents'a bağımlılık yaratmamak için).
enum AuraFormatSeconds {
    static func minutes(_ seconds: Double) -> String {
        String(format: String(localized: "%.1f dk"), max(0, seconds) / 60.0)
    }
}
