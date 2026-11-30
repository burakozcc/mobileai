//
//  CloudASRClient.swift
//  AuraVoice
//
//  Bulut transkripsiyon — Groq (OpenAI uyumlu `audio/transcriptions` uç noktası).
//  Whisper-large-v3, cihaz içi çıkarımdan belirgin şekilde hızlı.
//
//  BOYUT SINIRI: Uç nokta yüklemeyi 25 MB ile sınırlıyor, kaydımız ise
//  sıkıştırılmamış PCM WAV (16 kHz mono ≈ 32 KB/sn) — yani ham haliyle ancak
//  ~13 dakika sığar. `AudioUploadPreparer` sınırı aşan kayıtları AAC'ye
//  kodluyor, o da yetmezse bindirmeli parçalara bölüyor; parça transkriptleri
//  `AudioUploadPlanner.merge` ile tek zaman eksenine geri dikiliyor.
//

import Foundation

public struct CloudASRClient: Sendable {

    public enum Model: String, Sendable {
        case whisperLargeV3 = "whisper-large-v3"
        case whisperLargeV3Turbo = "whisper-large-v3-turbo"
    }

    /// Sağlayıcı yükleme sınırı.
    public static let maxUploadBytes = 25 * 1024 * 1024

    private let builder: CloudRequestBuilder
    private let session: URLSession
    private let model: Model
    private let preparer: any AudioUploadPreparing
    /// Yeniden denemeler arasındaki bekleme; testler anında dönen bir
    /// kapanış veriyor.
    private let retrySleep: CloudHTTP.Sleeper

    public init(
        builder: CloudRequestBuilder,
        model: Model = .whisperLargeV3,
        session: URLSession = .shared,
        preparer: any AudioUploadPreparing = AudioUploadPreparer(),
        retrySleep: @escaping CloudHTTP.Sleeper = CloudHTTP.defaultSleep
    ) {
        self.builder = builder
        self.model = model
        self.session = session
        self.preparer = preparer
        self.retrySleep = retrySleep
    }

    public var isConfigured: Bool {
        builder.hasCredentials(for: .groq)
    }

    // MARK: Transkripsiyon

    /// - Parameters:
    ///   - jobID: Kaydın bulut işi kimliği; proxy rotasında her parçayla
    ///     birlikte gider (sözleşme §2.2). `nil` ise başlık eklenmez.
    ///   - progress: Yüklemenin 0...1 ilerlemesi (tamamlanan parça / toplam).
    public func transcribe(
        audioURL: URL,
        languageHint: String?,
        jobID: String? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> TranscriptionOutput {

        // Kimlik denetimi HAZIRLIKTAN ÖNCE. Eskiden `makeRequest` ilk parça
        // yüklenirken fırlatıyordu; o ana kadar uzun bir kayıt baştan sona
        // AAC'ye kodlanmış oluyordu — sonucu baştan belli bir iş için
        // dakikalarca işlemci ve pil.
        guard builder.hasCredentials(for: .groq) else {
            throw AuraError.cloudCredentialsMissing(provider: CloudProvider.groq.rawValue)
        }

        progress?(0)

        let upload = try await preparer.prepare(audioURL: audioURL, limitBytes: Self.maxUploadBytes)
        defer { upload.discardTemporaryFiles() }

        guard !upload.parts.isEmpty else {
            throw AuraError.engineFailure(String(localized: "Yüklenecek ses parçası üretilemedi."))
        }

        // Parçalar sırayla gidiyor: eşzamanlı yükleme hız sınırına takılıp
        // tüm işi baştan yaptırma riskini getiriyor, kazancı ise mütevazı.
        let partCount = upload.parts.count
        var pieces: [TranscribedChunk] = []
        for (position, part) in upload.parts.enumerated() {
            // "VAZGEÇ" sonrası sıradaki parçayı yüklemeye başlama.
            try Task.checkCancellation()

            // Tek parça varsa sessizlik gerçek bir hata: kullanıcı boş not
            // görmemeli. Çok parçalıysa aradaki sessiz bir bölüm tüm
            // toplantıyı çöpe atmamalı.
            let output = try await uploadPart(
                part,
                languageHint: languageHint,
                allowEmpty: partCount > 1,
                job: jobID.map { CloudJobTag.audioPart(jobID: $0, index: position, count: partCount) }
            )
            pieces.append(TranscribedChunk(chunk: part.chunk, output: output))
            progress?(Double(position + 1) / Double(partCount))
        }

        let merged = AudioUploadPlanner.merge(pieces)
        guard !merged.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AuraError.engineFailure(String(localized: "Transkript boş döndü — kayıtta konuşma algılanmadı."))
        }
        return merged
    }

    /// Tek parçayı yükler ve çözümler.
    private func uploadPart(
        _ part: PreparedUpload.Part,
        languageHint: String?,
        allowEmpty: Bool,
        job: CloudJobTag?
    ) async throws -> TranscriptionOutput {

        let audioData = try Data(contentsOf: part.fileURL, options: .mappedIfSafe)
        guard audioData.count <= Self.maxUploadBytes else {
            throw AudioUploadPreparer.tooLarge(bytes: audioData.count, limitBytes: Self.maxUploadBytes)
        }

        var fields: [String: String] = [
            "model": model.rawValue,
            // Segment ve zaman damgası almak için düz metin yerine verbose_json.
            "response_format": "verbose_json"
        ]
        if let languageHint, !languageHint.isEmpty {
            fields["language"] = languageHint
        }

        let boundary = "AuraVoice-\(UUID().uuidString)"
        let body = Self.multipartBody(
            boundary: boundary,
            fields: fields,
            fileField: "file",
            fileName: part.fileURL.lastPathComponent,
            mimeType: part.mimeType,
            fileData: audioData
        )

        let request = try builder.makeRequest(
            provider: .groq,
            path: "v1/audio/transcriptions",
            body: body,
            extraHeaders: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
            job: job
        )

        let data = try await CloudHTTP.perform(
            request,
            session: session,
            provider: "Groq",
            sleep: retrySleep
        )
        return try Self.parse(data, allowEmpty: allowEmpty)
    }

    // MARK: Yanıt çözümleme

    private struct VerboseTranscription: Decodable {
        struct Segment: Decodable {
            let start: Double?
            let end: Double?
            let text: String?
        }
        let text: String?
        let language: String?
        let segments: [Segment]?
    }

    static func parse(_ data: Data, allowEmpty: Bool = false) throws -> TranscriptionOutput {
        let decoded: VerboseTranscription
        do {
            decoded = try JSONDecoder().decode(VerboseTranscription.self, from: data)
        } catch {
            throw AuraError.engineFailure(String(localized: "Groq yanıtı çözümlenemedi: \(error.localizedDescription)"))
        }

        let segments: [TranscriptSegment] = (decoded.segments ?? []).compactMap { segment in
            let text = (segment.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return TranscriptSegment(
                startSeconds: segment.start ?? 0,
                endSeconds: segment.end ?? (segment.start ?? 0),
                text: text
            )
        }
        .sorted { $0.startSeconds < $1.startSeconds }

        let language = Self.normalizeLanguage(decoded.language)
        let text = (decoded.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        guard !text.isEmpty else {
            guard !segments.isEmpty else {
                if allowEmpty {
                    return TranscriptionOutput(text: "", segments: [], language: language)
                }
                throw AuraError.engineFailure(String(localized: "Transkript boş döndü — kayıtta konuşma algılanmadı."))
            }
            return .joining(segments: segments, language: language)
        }
        return TranscriptionOutput(text: text, segments: segments, language: language)
    }

    /// Whisper `verbose_json` dili tam adıyla döndürür ("turkish"); ISO 639-1'e
    /// indirger. Tanınmayan adda BOŞ döner.
    ///
    /// Eskiden tablo 10 dille sınırlıydı ve bilinmeyen adın İLK İKİ HARFİ kod
    /// diye dönüyordu: "chinese" → "ch" (Chamorro), "bengali" → "be"
    /// (Belarusça), "swedish" → "sw" (Svahili), "greek" → "gr", "czech" → "cz".
    /// Uygulamanın yerelleştirildiği sekiz dilden ikisi (Çince, Bengalce) bulut
    /// modunda yanlış koda düşüyor, o diller için hazırlanmış başlık ve ipucu
    /// tabloları hiç devreye girmiyor, sistem istemi de modele yanlış dilde
    /// yazmasını söylüyordu. Uydurulmuş bir kod, boş koddan kötü: boş kod
    /// boru hattının bilinen "dil tespit edilemedi" yoluna giriyor.
    static func normalizeLanguage(_ raw: String?) -> String {
        guard let raw else { return "" }
        let lowered = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lowered.isEmpty else { return "" }

        // Önce ad tablosu: "lao" gibi üç harfli ADLAR kod sanılmasın.
        if let code = whisperLanguageCodes[lowered] { return code }

        // Kod olarak geldiyse ("tr", "zh-CN", "pt_BR") yalnız dil alt etiketi.
        let base = lowered
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map(String.init) ?? lowered
        // Whisper Cavacayı "jw" diye kodluyor; ISO 639-1 karşılığı "jv".
        if base == "jw" { return "jv" }

        let looksLikeCode = (base.count == 2 || base.count == 3)
            && base.allSatisfy { $0.isASCII && $0.isLetter }
        return looksLikeCode ? base : ""
    }

    /// Whisper'ın dil adı → kod tablosu (openai/whisper `tokenizer.py`
    /// içindeki `LANGUAGES` ve `TO_LANGUAGE_CODE` takma adları).
    ///
    /// Kodların çoğu ISO 639-1; iki harfli karşılığı olmayan iki dil
    /// (Havai dili "haw", Kantonca "yue") üç harfli kalıyor.
    static let whisperLanguageCodes: [String: String] = [
        "english": "en", "chinese": "zh", "german": "de", "spanish": "es",
        "russian": "ru", "korean": "ko", "french": "fr", "japanese": "ja",
        "portuguese": "pt", "turkish": "tr", "polish": "pl", "catalan": "ca",
        "dutch": "nl", "arabic": "ar", "swedish": "sv", "italian": "it",
        "indonesian": "id", "hindi": "hi", "finnish": "fi", "vietnamese": "vi",
        "hebrew": "he", "ukrainian": "uk", "greek": "el", "malay": "ms",
        "czech": "cs", "romanian": "ro", "danish": "da", "hungarian": "hu",
        "tamil": "ta", "norwegian": "no", "thai": "th", "urdu": "ur",
        "croatian": "hr", "bulgarian": "bg", "lithuanian": "lt", "latin": "la",
        "maori": "mi", "malayalam": "ml", "welsh": "cy", "slovak": "sk",
        "telugu": "te", "persian": "fa", "latvian": "lv", "bengali": "bn",
        "serbian": "sr", "azerbaijani": "az", "slovenian": "sl", "kannada": "kn",
        "estonian": "et", "macedonian": "mk", "breton": "br", "basque": "eu",
        "icelandic": "is", "armenian": "hy", "nepali": "ne", "mongolian": "mn",
        "bosnian": "bs", "kazakh": "kk", "albanian": "sq", "swahili": "sw",
        "galician": "gl", "marathi": "mr", "punjabi": "pa", "sinhala": "si",
        "khmer": "km", "shona": "sn", "yoruba": "yo", "somali": "so",
        "afrikaans": "af", "occitan": "oc", "georgian": "ka", "belarusian": "be",
        "tajik": "tg", "sindhi": "sd", "gujarati": "gu", "amharic": "am",
        "yiddish": "yi", "lao": "lo", "uzbek": "uz", "faroese": "fo",
        "haitian creole": "ht", "pashto": "ps", "turkmen": "tk", "nynorsk": "nn",
        "maltese": "mt", "sanskrit": "sa", "luxembourgish": "lb", "myanmar": "my",
        "tibetan": "bo", "tagalog": "tl", "malagasy": "mg", "assamese": "as",
        "tatar": "tt", "hawaiian": "haw", "lingala": "ln", "hausa": "ha",
        "bashkir": "ba", "javanese": "jv", "sundanese": "su", "cantonese": "yue",
        // Takma adlar.
        "burmese": "my", "valencian": "ca", "flemish": "nl", "haitian": "ht",
        "letzeburgesch": "lb", "pushto": "ps", "panjabi": "pa", "moldavian": "ro",
        "moldovan": "ro", "sinhalese": "si", "castilian": "es", "mandarin": "zh"
    ]

    // MARK: Multipart

    static func multipartBody(
        boundary: String,
        fields: [String: String],
        fileField: String,
        fileName: String,
        mimeType: String,
        fileData: Data
    ) -> Data {
        var body = Data()
        let newline = "\r\n"

        // Alan sırası deterministik olsun (test edilebilirlik).
        for key in fields.keys.sorted() {
            guard let value = fields[key] else { continue }
            body.append("--\(boundary)\(newline)")
            body.append("Content-Disposition: form-data; name=\"\(key)\"\(newline)\(newline)")
            body.append("\(value)\(newline)")
        }

        body.append("--\(boundary)\(newline)")
        body.append("Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(fileName)\"\(newline)")
        body.append("Content-Type: \(mimeType)\(newline)\(newline)")
        body.append(fileData)
        body.append(newline)
        body.append("--\(boundary)--\(newline)")

        return body
    }
}

private extension Data {
    mutating func append(_ string: String) {
        if let data = string.data(using: .utf8) { append(data) }
    }
}
