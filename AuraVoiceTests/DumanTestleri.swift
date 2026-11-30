//
//  DumanTestleri.swift
//  AuraVoiceTests
//
//  Cihaz içi motorun GERÇEK modelle duman testleri.
//
//  NEDEN VAR: llama ve WhisperKit adaptörleri (LlamaTextGenerator,
//  WhisperKitEngine) bugüne kadar CI'da yalnız derlendi, tek bir çıkarım
//  yapmadı. Boru hattı sahte üreticiyle testli ama C sınırındaki hatalar
//  (n_batch assert'i, gramer örnekleyicisi, paketli tokenizer yerleşimi)
//  sahteyle görünmez. Bu dosya o sınırı gerçek, küçük modellerle koşturuyor.
//
//  NE ZAMAN KOŞAR: yalnız `AURA_SMOKE_MODELS_DIR` ortam değişkeni varsa.
//  Normal CI işinde (ve yerelde) değişken yok, suite'ler "atlandı" görünür;
//  böylece her push'ta 180 MB model indirilmiyor ve testler ağsız kalıyor.
//  Değişkeni `.github/workflows/duman-testleri.yml` veriyor (elle tetikleme +
//  haftalık). xcodebuild, `TEST_RUNNER_` önekli ortam değişkenlerini öneki
//  atarak test sürecine geçiriyor; iş akışı bu yüzden
//  `TEST_RUNNER_AURA_SMOKE_MODELS_DIR` ayarlıyor.
//
//  KLASÖR YERLEŞİMİ (`Tools/fetch-smoke-models.py` üretiyor, iş akışı ses
//  dosyasını ekliyor):
//    <dizin>/openai_whisper-tiny/...                 WhisperKit tiny (Core ML)
//    <dizin>/SmolLM2-135M-Instruct-Q4_K_M.gguf       küçük ChatML GGUF
//    <dizin>/speech.wav                              macOS `say` ile üretilmiş
//                                                    İngilizce cümle, 16 kHz mono
//
//  Değişken VAR ama dosya YOKSA test atlanmıyor, düşüyor: iş akışı modeli
//  indirmeyi başaramadıysa "yeşil ama hiçbir şey koşmadı" sonucu en kötüsü.
//
//  SİMÜLATÖR SINIRI: Core ML ve llama simülatörde CPU'da koşuyor (ANE/Metal
//  yolu cihazdakiyle aynı değil). Burada yeşil olmak "C sınırı ve dosya
//  yerleşimi doğru" demek; cihazdaki hız, bellek ve hızlandırıcı davranışı
//  hâlâ doğrulanmadı.
//

import Testing
import Foundation
@testable import AuraVoice

/// Duman testlerinin ortak girdileri.
///
/// Dosya adları `Tools/fetch-smoke-models.py` ve iş akışıyla AYNI olmak
/// zorunda; değişirse üç yer birlikte değişmeli.
enum DumanOrtami {

    static let environmentKey = "AURA_SMOKE_MODELS_DIR"
    static let ggufFileName = "SmolLM2-135M-Instruct-Q4_K_M.gguf"
    static let speechFileName = "speech.wav"

    /// Modellerin indirildiği klasör; değişken yoksa `nil` (testler atlanır).
    static var modelsDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment[environmentKey],
              !path.isEmpty
        else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static var isConfigured: Bool { modelsDirectory != nil }
}

// MARK: - llama.cpp

@Suite(
    "Duman: llama.cpp gerçek model",
    .serialized,
    .enabled(if: DumanOrtami.isConfigured, "AURA_SMOKE_MODELS_DIR yok; yalnız duman iş akışında koşar")
)
struct DumanLlamaTests {

    /// Bir toplantı cümlesi. "ş" bilerek var: jetonlayıcıya çok baytlı UTF-8
    /// de gidiyor.
    private static let sentence =
        "The team agreed to ship the release on Friday, and Ayşe will prepare the notes before the review. "

    private func modelURL() throws -> URL {
        let directory = try #require(DumanOrtami.modelsDirectory)
        let url = directory.appendingPathComponent(DumanOrtami.ggufFileName)
        try #require(
            FileManager.default.fileExists(atPath: url.path),
            "GGUF indirilmemiş: \(url.path)"
        )
        return url
    }

    /// Asıl kusurun (512 jetonu aşan istemde llama.cpp'nin GGML_ASSERT ile
    /// süreci düşürmesi) gerçek modelde kapandığını gösteren test. Düzeltme
    /// geri alınırsa bu test "başarısız" olmaz, test SÜRECİ ölür — xcodebuild
    /// bunu çökme olarak raporlar.
    ///
    /// Aynı çağrı üretim gramerini (`SummaryPrompt.grammar`) gerçek
    /// örnekleyiciye veriyor: çıktı mutlaka "K: ", "D: " ya da "A: " ile
    /// başlamalı. Gramer ayrıştırılamasaydı `generate` hata atardı.
    @Test("512 jetonu aşan istem dilimlenerek işleniyor ve gramer biçimi dayatıyor")
    func longPromptWithGrammar() async throws {
        let url = try modelURL()
        let generator = LlamaTextGenerator(modelURL: url)

        let prompt = SummaryPrompt.map(
            chunk: String(repeating: Self.sentence, count: 40),
            language: "en"
        )

        // Sayım GERÇEK sözlükle yapılıyor (model yüklenemezse tahmine
        // düşerdi; o durumda aşağıdaki `generate` zaten hata atar).
        let promptTokens = await generator.tokenCount(prompt)
        #expect(promptTokens > 512)

        let output = try await generator.generate(
            prompt: prompt,
            grammar: SummaryPrompt.grammar,
            maxTokens: 48
        )
        await generator.unload()

        #expect(["K: ", "D: ", "A: "].contains(String(output.prefix(3))))
    }

    /// Bağlama sığmayan istem kırpılmıyor, açık hata veriyor ve üretici
    /// sonraki çağrıda kullanılabilir kalıyor (bağlam bozulmuyor).
    @Test("Bağlama sığmayan istem hata veriyor, üretici kullanılabilir kalıyor")
    func oversizedPromptFailsCleanly() async throws {
        let url = try modelURL()
        let generator = LlamaTextGenerator(modelURL: url)

        // Önce modelin gerçekten yüklendiğini görelim: aşağıdaki hata
        // "model yüklenemedi" hatası olmasın.
        _ = try await generator.generate(prompt: "Say hello.", grammar: nil, maxTokens: 4)

        // ~300 × 20 jeton ≈ 6.000 > 4.096 bağlam.
        let oversized = String(repeating: Self.sentence, count: 300)
        await #expect(throws: AuraError.self) {
            _ = try await generator.generate(prompt: oversized, grammar: nil, maxTokens: 16)
        }

        // Hata sonrası aynı örnek yeniden üretebiliyor.
        _ = try await generator.generate(prompt: "Say hello.", grammar: nil, maxTokens: 4)
        await generator.unload()
    }
}

// MARK: - WhisperKit

@Suite(
    "Duman: WhisperKit gerçek model",
    .serialized,
    .enabled(if: DumanOrtami.isConfigured, "AURA_SMOKE_MODELS_DIR yok; yalnız duman iş akışında koşar")
)
struct DumanWhisperTests {

    /// Uygulamanın kendi yükleme yolu: kurulum sicili → `installedFolder` →
    /// `WhisperKitConfig(modelFolder:, tokenizerFolder: paketli, download: false)`.
    /// Paketli tokenizer'ın WhisperKit'in aradığı yerde durduğunu (uçak
    /// modunda çalışma vaadinin dayanağı) gerçekten görmenin tek yolu bu.
    ///
    /// Ses dosyası iş akışında macOS `say` ile şu cümleden üretiliyor:
    /// "Hello, this is a short test of the meeting recorder."
    @Test("Paketli tokenizer ve tiny modelle İngilizce konuşma deşifre ediliyor")
    func transcribesSpeech() async throws {
        let source = try #require(DumanOrtami.modelsDirectory)
        let variant = WhisperKitEngine.Variant.tiny
        let downloaded = source.appendingPathComponent(variant.rawValue, isDirectory: true)
        let audio = source.appendingPathComponent(DumanOrtami.speechFileName)
        try #require(
            FileManager.default.fileExists(atPath: downloaded.path),
            "Whisper tiny indirilmemiş: \(downloaded.path)"
        )
        try #require(
            FileManager.default.fileExists(atPath: audio.path),
            "Ses dosyası yok: \(audio.path)"
        )

        // Model, testin KENDİ geçici kökündeki "Models" klasörüne kopyalanıyor
        // ve sicile GÖRELİ yolla yazılıyor — uygulamanın kurulumdan sonra
        // diskte bıraktığı hâlin aynısı. İndirme klasörüne sicil yazmıyoruz:
        // host yolu iş akışının, test oraya dokunmasın.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aura-duman-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        try FileManager.default.copyItem(
            at: downloaded,
            to: root.appendingPathComponent(variant.rawValue, isDirectory: true)
        )
        try OfflineModelManager.writeRegistry(
            [
                OfflineModelManager.Installation(
                    variant: variant.rawValue,
                    folderPath: variant.rawValue,
                    installedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    sizeBytes: 1
                )
            ],
            in: root
        )
        #expect(OfflineModelManager.activeVariant(in: root) == .tiny)

        let engine = WhisperKitEngine(variant: variant, modelsDirectory: root)
        let output = try await engine.transcribe(audioURL: audio, languageHint: "en", progress: nil)
        await engine.unload()

        #expect(output.language == "en")
        #expect(output.text.lowercased().contains("test"))
    }
}
