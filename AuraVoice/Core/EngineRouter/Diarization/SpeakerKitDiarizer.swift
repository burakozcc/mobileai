//
//  SpeakerKitDiarizer.swift
//  AuraVoice
//
//  Cihaz içi konuşmacı ayrıştırma — SpeakerKit (Pyannote v4, Core ML / ANE).
//
//  SpeakerKit zaten bağımlı olduğumuz `argmax-oss-swift` paketinin bir ürünü,
//  yani yeni bir bağımlılık eklemiyoruz.
//
//  Bu dosya SpeakerKit'e dokunan TEK yerdir. Birleştirme mantığı
//  `SpeakerAssignment` içinde ve paketten bağımsız; paket API'si değişirse
//  düzeltme yüzeyi buradan ibaret kalır.
//
//  Ses okuma da kasıtlı olarak kendi kodumuz: kaydımız zaten 16 kHz mono
//  (Pyannote'un beklediği format), dolayısıyla paketin yükleyicisine bağımlı
//  olmaya gerek yok.
//

import Foundation
import AVFoundation
// Bkz. WhisperKitEngine.swift — paket strict concurrency benimsemedi.
@preconcurrency import SpeakerKit

public actor SpeakerKitDiarizer: SpeakerDiarizer {

    private var engine: SpeakerKit?
    private let expectedSpeakerCount: Int?

    /// - Parameter expectedSpeakerCount: Biliniyorsa konuşmacı sayısı
    ///   (örneğin telefon görüşmesi = 2). `nil` ise model kendi belirler.
    public init(expectedSpeakerCount: Int? = nil) {
        self.expectedSpeakerCount = expectedSpeakerCount
    }

    public var isAvailable: Bool {
        get async { OfflineModelManager.isDiarizationInstalled() }
    }

    public func diarize(
        audioURL: URL,
        progress: DiarizationProgress?
    ) async throws -> DiarizationOutput {

        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw AuraError.engineFailure(String(localized: "Ses dosyası bulunamadı: \(audioURL.lastPathComponent)"))
        }
        guard OfflineModelManager.isDiarizationInstalled() else {
            throw AuraError.diarizationModelMissing
        }

        let samples = try Self.loadMonoSamples(from: audioURL)
        guard samples.count > 16_000 else {
            // 1 saniyeden kısa ses için ayrıştırma anlamsız.
            return .empty
        }
        progress?(0.1)

        let engine = try await loadedEngine()

        let options = PyannoteDiarizationOptions(
            numberOfSpeakers: expectedSpeakerCount,
            clusterDistanceThreshold: 0.6,
            useExclusiveReconciliation: false
        )

        let result: DiarizationResult
        do {
            result = try await engine.diarize(audioArray: samples, options: options)
        } catch {
            throw AuraError.engineFailure(String(localized: "Konuşmacı ayrıştırma başarısız: \(error.localizedDescription)"))
        }

        progress?(1.0)

        // `SpeakerInfo` bir enum: .speakerId(Int) / .multiple([Int]) / .noMatch.
        // `.multiple` üst üste binen konuşma demek — tek kişiye atfetmek yerine
        // atlıyoruz, `.noMatch` zaten kimliksiz.
        let turns = result.segments.compactMap { segment -> SpeakerTurn? in
            guard let speakerID = segment.speaker.speakerId else { return nil }
            return SpeakerTurn(
                startSeconds: Double(segment.startTime),
                endSeconds: Double(segment.endTime),
                rawSpeakerID: "S\(speakerID)"
            )
        }
        .filter { $0.duration > 0 }
        .sorted { $0.startSeconds < $1.startSeconds }

        return DiarizationOutput(turns: turns, speakerCount: result.speakerCount)
    }

    // MARK: - Model

    /// SpeakerKit'e verilecek model konumu ve ağ izni.
    ///
    /// Paket tipinden (`PyannoteConfig`) ayrı bir değer çünkü kurulum ile
    /// işleme arasındaki TEK fark burada ve o fark iki yönde de hata
    /// üretmişti; değer olarak durunca paket içe aktarılmadan sınanabiliyor.
    struct ModelSource: Sendable, Equatable {
        /// Hugging Face anlık görüntüsünün ineceği kök. Paket depoyu bunun
        /// altına kendi şemasıyla (`models/<depo>`) yerleştiriyor ve aynı
        /// kökten geri buluyor; yani hiçbir mutlak yol saklamıyoruz ve
        /// kapsayıcı yolu değişse de model bulunuyor.
        let downloadBase: String
        /// Diskte yoksa ağdan indirilsin mi.
        let allowsDownload: Bool
        /// Kurucu dönmeden model belleğe alınsın mı.
        let loadsImmediately: Bool
    }

    /// - Parameter installing: `true` kurulum, `false` kayıt işleme.
    ///
    /// KURULUMDA indirme açık ve model hemen yükleniyor: kurucu başarıyla
    /// dönüyorsa ağırlıklar hem inmiş hem açılabiliyor demektir.
    /// İŞLEMEDE indirme KAPALI: paket diskte bulamazsa hata veriyor, ağa
    /// çıkmıyor — "ses cihazdan çıkmaz, uçakta çalışır" sözü kayıt sırasında
    /// sessiz bir indirmeyle delinmemeli.
    static func modelSource(
        installing: Bool,
        folder: URL = OfflineModelManager.diarizationFolder
    ) -> ModelSource {
        ModelSource(
            downloadBase: folder.path,
            allowsDownload: installing,
            loadsImmediately: installing
        )
    }

    /// `modelFolder` BİLEREK verilmiyor. O parametre verildiğinde paket
    /// "modeller zaten orada" kabul edip indirmeyi tümüyle atlıyor
    /// (argmax-oss-swift v0.18.0, PyannoteModelManager.swift `resolveModels`).
    /// Eski kurulum tam bunu yapıyordu: boş klasörü gösteriyor, hiçbir şey
    /// inmiyor ve her deneme "ağırlıklar eksik indi" ile bitiyordu.
    private static func makeConfig(_ source: ModelSource) -> PyannoteConfig {
        PyannoteConfig(
            downloadBase: source.downloadBase,
            download: source.allowsDownload,
            load: source.loadsImmediately
        )
    }

    private func loadedEngine() async throws -> SpeakerKit {
        if let engine { return engine }
        do {
            let config = Self.makeConfig(Self.modelSource(installing: false))
            let engine = try await SpeakerKit(config)
            self.engine = engine
            return engine
        } catch {
            throw AuraError.engineFailure(String(localized: "Ayrıştırma modeli yüklenemedi: \(error.localizedDescription)"))
        }
    }

    /// Bellek baskısı altında modeli boşaltır.
    public func unload() {
        engine = nil
    }

    /// Ayrıştırma modelini indirir ve kurulumu kaydeder.
    ///
    /// SpeakerKit'in ayrı bir indirme API'si yok; `download: true` ile
    /// kurulan motor modeli `downloadBase` altına kendisi indiriyor. Bu
    /// yüzden kurulum = motoru bir kez, indirme izniyle ayağa kaldırmak.
    ///
    /// DOĞRULANMADI: paket kaynağı (v0.18.0) okunarak yazıldı; gerçek bir
    /// indirme ne simülatörde ne cihazda koşturuldu.
    public func install(progress: DiarizationProgress? = nil) async throws {
        progress?(0.05)
        let wasInstalled = OfflineModelManager.isDiarizationInstalled()
        do {
            try FileManager.default.createDirectory(
                at: OfflineModelManager.diarizationFolder,
                withIntermediateDirectories: true
            )
            // Motor SAKLANMIYOR: bu örnek indirme izniyle kuruldu. İşleme
            // için kullanılırsa eksik bir dosyayı kayıt sırasında ağdan
            // çekmeye kalkardı; `loadedEngine` kendi izinsiz örneğini kuruyor.
            _ = try await SpeakerKit(Self.makeConfig(Self.modelSource(installing: true)))
        } catch {
            // Yarım kalan dosyalar BURADA siliniyor. Paket "klasör boş değil"i
            // "model indirilmiş" sayıyor; yarım bir klasör kalırsa sonraki
            // deneme hiç indirmeden yüklemeye geçer ve sonsuza kadar patlardı.
            // Çalışan bir kuruluma dokunmuyoruz: oradaki hata geçici olabilir.
            if !wasInstalled {
                try? await OfflineModelManager.shared.removeDiarization()
            }
            // İptal kullanıcının kararı; sarmalanırsa satırda kalıcı bir hata kalıyor.
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw AuraError.engineFailure(String(localized: "Ayrıştırma modeli indirilemedi: \(error.localizedDescription)"))
        }
        guard await OfflineModelManager.shared.markDiarizationInstalled() else {
            // İşaret yazılmadıysa ağırlıklar eksik inmiş demektir. Sessiz
            // dönmek, satırın "KURULU" yazıp hemen "İndir"e geri dönmesine ve
            // kullanıcının her denemede ~92 MB'ı yeniden indirmesine yol
            // açıyordu.
            throw AuraError.engineFailure(String(localized: "Ayrıştırma ağırlıkları eksik indi, tekrar deneyin."))
        }
        progress?(1.0)
    }

    // MARK: - Ses okuma

    /// WAV dosyasını tek kanal Float dizisine okur.
    ///
    /// Kaydımız zaten 16 kHz mono; farklı bir format gelirse dönüştürülür.
    static func loadMonoSamples(from url: URL) throws -> [Float] {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw AuraError.engineFailure(String(localized: "Ses dosyası açılamadı: \(error.localizedDescription)"))
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            throw AuraError.engineFailure(String(localized: "Hedef ses formatı oluşturulamadı."))
        }

        let sourceFormat = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0 else { return [] }

        guard let sourceBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else {
            throw AuraError.engineFailure(String(localized: "Ses arabelleği ayrılamadı."))
        }
        try file.read(into: sourceBuffer)

        // Zaten hedef formattaysa dönüştürmeye gerek yok.
        if sourceFormat.sampleRate == targetFormat.sampleRate,
           sourceFormat.channelCount == 1,
           sourceFormat.commonFormat == .pcmFormatFloat32,
           let channel = sourceBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: channel, count: Int(sourceBuffer.frameLength)))
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw AuraError.engineFailure(String(localized: "Ses dönüştürücü oluşturulamadı."))
        }
        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(sourceBuffer.frameLength) * ratio).rounded(.up)) + 1024

        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            throw AuraError.engineFailure(String(localized: "Çıkış arabelleği ayrılamadı."))
        }

        var consumed = false
        var conversionError: NSError?
        converter.convert(to: outputBuffer, error: &conversionError) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return sourceBuffer
        }
        if let conversionError {
            throw AuraError.engineFailure(String(localized: "Ses dönüştürülemedi: \(conversionError.localizedDescription)"))
        }
        guard let channel = outputBuffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(outputBuffer.frameLength)))
    }
}
