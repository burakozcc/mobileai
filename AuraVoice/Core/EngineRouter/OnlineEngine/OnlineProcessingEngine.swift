//
//  OnlineProcessingEngine.swift
//  AuraVoice
//
//  Bulut boru hattı: ses → Groq Whisper → Anthropic özetleme.
//
//  Offline motorla aynı `ProcessingEngineProtocol` yüzeyini uygular, böylece
//  ProcessingRouter ikisini ayırt etmek zorunda kalmaz.
//

import Foundation

public struct OnlineProcessingEngine: ProcessingEngineProtocol {

    private let asr: CloudASRClient
    private let llm: CloudLLMClient
    /// Bulut özetleme başarısız olursa cihaz içi çıkarımsal özetleyiciye düş.
    private let fallbackSummarizer: (any LocalSummarizer)?
    /// Ayrıştırma online modda da CİHAZDA yapılır — ses zaten burada.
    private let speakerLabeler: SpeakerLabeler

    public init(
        asr: CloudASRClient,
        llm: CloudLLMClient,
        fallbackSummarizer: (any LocalSummarizer)? = ExtractiveSummarizer(),
        speakerLabeler: SpeakerLabeler = .makeDefault()
    ) {
        self.asr = asr
        self.llm = llm
        self.fallbackSummarizer = fallbackSummarizer
        self.speakerLabeler = speakerLabeler
    }

    /// Varsayılan kurulum: proxy rotası + Keychain deposu.
    public init(route: CloudRoute, store: any CloudCredentialStore = KeychainCredentialStore()) {
        let builder = CloudRequestBuilder(route: route, store: store)
        self.init(
            asr: CloudASRClient(builder: builder),
            llm: CloudLLMClient(builder: builder)
        )
    }

    /// İki ayağın da (deşifre + özetleme) kimliği var mı.
    ///
    /// Kaydın BAŞINDA sorulması gereken soru bu; aynı cevabı motor kurmadan
    /// almak için `CloudRequestBuilder.makeDefault().isCloudReady` var.
    public var isConfigured: Bool {
        asr.isConfigured && llm.isConfigured
    }

    /// Uygulamanın varsayılan kurulumu.
    ///
    /// Info.plist içinde `AuraCloudProxyBaseURL` tanımlıysa proxy rotası
    /// kullanılır (üretim: anahtarlar sunucuda, kota sunucuda doğrulanır).
    /// Tanımlı değilse rota `.userProvidedKey`e düşer. O rota yalnız
    /// geliştirme için: anahtarı girecek arayüz yok, dolayısıyla depo boş ve
    /// motor `isConfigured == false` — yani bulut modu kullanılamıyor.
    public static func makeDefault(
        store: any CloudCredentialStore = KeychainCredentialStore(),
        bundle: Bundle = .main
    ) -> OnlineProcessingEngine {
        OnlineProcessingEngine(route: .makeDefault(bundle: bundle), store: store)
    }

    public func process(request: ProcessingRequest) async throws -> ProcessingResult {
        try await process(request: request, progress: nil)
    }

    /// İlerlemeli varyant.
    ///
    /// Eskiden yalnızca ilerlemesiz metot uygulanıyordu ve protokolün
    /// varsayılan uzantısı `progress`i atıyordu. Ekran bu yüzden bulut işleme
    /// boyunca varsayılan aşamada kalıyor, ses sağlayıcıya yüklenirken
    /// "Cihaz içi transkripsiyon %0" yazıyordu — hem yanlış hem donuk.
    public func process(
        request: ProcessingRequest,
        progress: ProcessingProgress?
    ) async throws -> ProcessingResult {

        // Kaydın tüm bulut istekleri için TEK kimlik: sunucu parçaları ve
        // özet isteğini aynı işe bağlayıp bir kez ölçebilsin (sözleşme §2.2,
        // §5.2). Her `process` çağrısı yeni bir iş — "Tekrar dene" yeni
        // kimlikle gider.
        let jobID = UUID().uuidString

        progress?(.uploading, 0)
        let transcription = try await asr.transcribe(
            audioURL: request.audioFileURL,
            languageHint: nil,
            jobID: jobID,
            progress: { value in progress?(.uploading, value) }
        )
        try Task.checkCancellation()

        // Boş dil "tespit edilemedi" demek ve boru hattının geri kalanıyla
        // (cihaz içi motor, `SummaryLanguage`) aynı kuralla Türkçe sayılıyor.
        // `normalizeLanguage` artık uydurma kod üretmediği için buraya düşen
        // tek durum, sağlayıcının dil alanını hiç doldurmaması.
        let language = transcription.language.isEmpty ? "tr" : transcription.language

        progress?(.diarizing, 0)
        let segments = await speakerLabeler.label(
            transcription.segments,
            audioURL: request.audioFileURL,
            language: language
        )
        progress?(.diarizing, 1)
        try Task.checkCancellation()

        progress?(.summarizing, 0)
        let summary: String
        do {
            summary = try await llm.summarize(
                transcript: transcription.text,
                template: request.summaryTemplate,
                language: language,
                durationSeconds: request.durationSeconds,
                jobID: jobID
            )
        } catch is CancellationError {
            // "VAZGEÇ" bir özetleme hatası DEĞİL. Eskiden aşağıdaki genel
            // `catch` bunu da yakalıyordu: cihaz içi özetleyici özet üretiyor,
            // not tamamlanıyor ve router bulut dakikasını düşüyordu —
            // vazgeçen kullanıcı için.
            throw CancellationError()
        } catch {
            // İptal her katmandan `CancellationError` olarak çıkmıyor; görev
            // iptal edilmişse hatanın türü ne olursa olsun yedeğe düşme.
            if Task.isCancelled { throw CancellationError() }

            // Transkript elde edildiyse özetleme hatası yüzünden kullanıcının
            // dakikasını ve kaydını kaybetmesi kabul edilemez: cihaz içi
            // özetleyiciye düşüp notu kurtarıyoruz.
            //
            // Bu kural `cloudQuotaExhausted` (402) için de geçerli: deşifre
            // alınmış, pahalı iş yapılmış; özet aşamasında gelen bir kota
            // reddi notu çöpe atmamalı. Sebep aşağıdaki görünür notta yazıyor.
            guard let fallbackSummarizer else { throw error }

            let fallback = try await fallbackSummarizer.summarize(
                SummarizationInput(
                    transcript: transcription.text,
                    segments: segments,
                    template: request.summaryTemplate,
                    language: language,
                    durationSeconds: request.durationSeconds
                )
            )
            // Çıkarımsal özetleyicinin içinde iptal denetimi yok; o çalışırken
            // gelen "VAZGEÇ" burada yakalanıyor.
            try Task.checkCancellation()

            let reason = (error as? AuraError)?.errorDescription ?? error.localizedDescription
            let note = String(localized: "Bulut özetleme başarısız oldu, cihaz içi özet kullanıldı: \(reason)")
            // Gerçek bir "Not" bölümü. Eskiden `_( … )_` meta satırıydı ve
            // hiçbir görünüm onu çizmiyordu: cihaz içi çıkarımsal yedek özet
            // ekranda bulut özeti gibi sunuluyordu.
            summary = SummaryEngineNote.appending(note, to: fallback)
        }
        progress?(.summarizing, 1)

        return ProcessingResult(
            rawTranscript: transcription.text,
            summaryMarkdown: summary,
            detectedLanguage: language,
            usedMinutes: request.durationSeconds / 60.0,
            processingTimeSeconds: 0, // ProcessingRouter gerçek süreyi ölçüp yazar
            segments: segments
        )
    }
}
