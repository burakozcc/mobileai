//
//  OfflineModelTests.swift
//  AuraVoiceTests
//
//  Varyant secim politikasi ve paketlenmis tokenizer'lar.
//

import Testing
import Foundation
@testable import AuraVoice

private typealias Variant = WhisperKitEngine.Variant

@Suite("Model varyant politikasi")
struct VariantSelectionTests {

    @Test("A12/A13 sinifinda small bile yok, base seciliyor")
    func lowTierPicksBase() {
        #expect(Variant.best(from: [
            "openai_whisper-tiny",
            "openai_whisper-base"
        ]) == .base)
    }

    @Test("A14 sinifinda small seciliyor")
    func midTierPicksSmall() {
        #expect(Variant.best(from: [
            "openai_whisper-tiny",
            "openai_whisper-base",
            "openai_whisper-small"
        ]) == .small)
    }

    @Test("A15 ve ustu turbo seciyor")
    func highTierPicksTurbo() {
        #expect(Variant.best(from: [
            "openai_whisper-base",
            "openai_whisper-small",
            "openai_whisper-large-v3-v20240930_626MB"
        ]) == .largeV3Turbo)
    }

    @Test("Kume bossa guvenli varsayilana dusuyor")
    func emptySetFallsBack() {
        #expect(Variant.best(from: []) == .base)
    }

    @Test("Taninmayan degerler secimi bozmuyor")
    func unknownEntriesIgnored() {
        #expect(Variant.best(from: ["gelecekteki-model", "openai_whisper-small"]) == .small)
    }

    @Test("Boyutlar Hugging Face'in bildirdigi gercek degerler")
    func sizesMatchHuggingFace() {
        // Tahmin degil: argmaxinc/whisperkit-coreml agac ucundan toplandi.
        #expect(Variant.tiny.approximateMegabytes == 77)
        #expect(Variant.base.approximateMegabytes == 147)
        #expect(Variant.small.approximateMegabytes == 487)
        #expect(Variant.largeV3Turbo.approximateMegabytes == 627)
    }

    @Test("Her varyantin tokenizer deposu tanimli")
    func everyVariantHasTokenizerRepo() {
        for variant in Variant.allCases {
            #expect(variant.tokenizerRepoID.hasPrefix("openai/whisper-"))
        }
    }

    @Test("large-v3 ailesi kendi tokenizer deposunu kullaniyor")
    func turboUsesLargeV3Tokenizer() {
        // Vocab 51866; digerleri 51865. Yanlis depo sessiz bozuk transkript verir.
        #expect(Variant.largeV3Turbo.tokenizerRepoID == "openai/whisper-large-v3")
        #expect(Variant.small.tokenizerRepoID == "openai/whisper-small")
    }

    @Test("rawValue tam klasor adi")
    func rawValuesAreFullFolderNames() {
        // WhisperKit.download "*<rawValue>/*" glob'uyla ariyor; kisaltilmis bir
        // ad birden cok klasorle eslesip indirmeyi hataya dusururdu.
        for variant in Variant.allCases {
            #expect(variant.rawValue.hasPrefix("openai_whisper-"))
        }
    }
}

@Suite("Paketlenmis tokenizer")
struct BundledTokenizerTests {

    @Test("Tokenizer klasoru uygulama paketine kopyalanmis")
    func tokenizerFolderIsBundled() throws {
        // Bu test kirmizi yaniyorsa project.yml'deki `type: folder` referansi
        // kaybolmustur ve offline mod ucak modunda calismaz.
        let root = try #require(BundledTokenizers.root)
        #expect(FileManager.default.fileExists(atPath: root.path))
    }

    @Test("Duz kokte 51865-vocab tokenizer var")
    func flatTokenizerExists() throws {
        let flat = try #require(BundledTokenizers.flatTokenizerJSON)
        let data = try Data(contentsOf: flat)
        // Byte esitligi bilerek: Git-LFS isaretcisi ya da yarim checkout
        // sessizce aga dusuyor, cunku yerel dal do/catch ile yutuluyor.
        #expect(data.count == 2_480_466)
    }

    @Test("Tokenizer yapilandirmasi WhisperTokenizer bildiriyor")
    func tokenizerConfigDeclaresClass() throws {
        let root = try #require(BundledTokenizers.root)
        let data = try Data(contentsOf: root.appendingPathComponent("tokenizer_config.json"))
        #expect(data.count == 282_683)

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(json?["tokenizer_class"] as? String == "WhisperTokenizer")
    }

    @Test("large-v3 tokenizer'i ayri klasorde")
    func largeV3TokenizerIsSeparate() throws {
        let folder = try #require(BundledTokenizers.folder(forRepoID: "openai/whisper-large-v3"))
        let tokenizer = try Data(contentsOf: folder.appendingPathComponent("tokenizer.json"))
        let config = try Data(contentsOf: folder.appendingPathComponent("tokenizer_config.json"))

        // 51866 vocab: duz koktekinden farkli olmali.
        #expect(tokenizer.count == 2_480_617)
        #expect(config.count == 282_843)
    }

    @Test("Her varyant icin tokenizer cozulebiliyor")
    func everyVariantResolves() {
        for variant in Variant.allCases {
            #expect(BundledTokenizers.hasTokenizer(forRepoID: variant.tokenizerRepoID))
        }
    }
}

@Suite("Noral model deposu")
struct NeuralModelStoreTests {

    @Test("Indirme adresi model deposuyla tutarli")
    func downloadURLMatchesRepository() throws {
        let url = try #require(OfflineModelManager.NeuralModel.downloadURL)
        #expect(url.absoluteString.contains(OfflineModelManager.NeuralModel.repositoryID))
        #expect(url.absoluteString.hasSuffix(OfflineModelManager.NeuralModel.fileName))
        #expect(url.scheme == "https")
    }

    // Beklenen boyutun HF degeriyle esitligi NeuralSummarizerTests'te
    // ("Model boyutu Hugging Face'in bildirdigi deger") sabitleniyor; ayni
    // sabiti burada ikinci kez denetlemek bir sey sinamiyordu.

    @Test("Yalnizca TAM boyuttaki dosya kurulu sayiliyor")
    func onlyFullSizeFileIsReady() throws {
        // Eskiden bu test yalnizca "CI'da model yok" durumuna bakiyordu.
        // Yol ve boyut verilebildigi icin kural artik 1,28 GB olmadan sinaniyor.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aura-llm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("model.gguf")

        // Dosya yok.
        #expect(!OfflineModelManager.isNeuralSummarizerReady(at: file, expectedBytes: 1_000))

        // Yarim kalmis indirme: dosya var ama kisa.
        try Data(repeating: 0x41, count: 600).write(to: file)
        #expect(!OfflineModelManager.isNeuralSummarizerReady(at: file, expectedBytes: 1_000))

        // Tam boyut.
        try Data(repeating: 0x41, count: 1_000).write(to: file)
        #expect(OfflineModelManager.isNeuralSummarizerReady(at: file, expectedBytes: 1_000))
    }

    @Test("Model klasoru ASR modelleriyle ayni koke bagli")
    func modelFolderLivesUnderModelsDirectory() {
        #expect(OfflineModelManager.neuralModelFolder.path
            .hasPrefix(OfflineModelManager.modelsDirectory.path))
    }

    @Test("Noral model offline hazirligin sarti DEGIL")
    func neuralModelIsNotRequiredForOffline() throws {
        // Taze kurulumda offline modun calismasi garantisi cikarimsal
        // ozetleyicinin bagimliliksiz olmasina dayaniyor. Eski test fabrikayi
        // cagirip sonucuna hic bakmiyordu. Simdi: yalnizca ASR modeli kurulu,
        // LLM klasoru yok bir kokte offline mod HAZIR sayilmali.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aura-offline-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        let folder = OfflineModelManager.speechRepositoryRoot(in: root)
            .appendingPathComponent(Variant.base.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try OfflineModelManager.writeRegistry([
            OfflineModelManager.Installation(
                variant: Variant.base.rawValue,
                folderPath: "models/argmaxinc/whisperkit-coreml/openai_whisper-base",
                installedAt: Date(timeIntervalSince1970: 1_700_000_000),
                sizeBytes: 1
            )
        ], in: root)

        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("LLM").path))
        #expect(OfflineModelManager.isOfflineReady(in: root))
        #expect(OfflineModelManager.activeVariant(in: root) == .base)
    }

    @Test("Arka plan oturumu kimligi sabit")
    func sessionIdentifierIsStable() {
        // Degisirse sistemin devrettigi yarim indirmeler sahipsiz kalir.
        #expect(NeuralModelDownloader.sessionIdentifier == "com.auravoice.neural-model-download")
    }
}

@Suite("Yarım kalan indirme temizliği", .serialized)
struct IncompleteDownloadCleanupTests {

    /// Gerçek model dizinine dokunmamak için izole bir kök.
    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aura-models-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeArtifacts(for variant: Variant, in root: URL, bytes: Int = 2_048) throws {
        for folder in OfflineModelManager.speechArtifacts(for: variant, in: root) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 0x41, count: bytes)
                .write(to: folder.appendingPathComponent("parca.bin"))
        }
    }

    @Test("Yerleşim swift-transformers'ın kullandığı yol")
    func layoutMatchesHubApi() throws {
        // HubApi.localRepoLocation = downloadBase/<repo.type>/<repo.id>
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let repoRoot = OfflineModelManager.speechRepositoryRoot(in: root)
        #expect(repoRoot.path.hasSuffix("models/argmaxinc/whisperkit-coreml"))

        let artifacts = OfflineModelManager.speechArtifacts(for: .base, in: root)
        #expect(artifacts.count == 2)
        #expect(artifacts[0].lastPathComponent == Variant.base.rawValue)
        // Yarım dosyalar ve metadata aynı göreli yolu izliyor.
        #expect(artifacts[1].path.contains(".cache/huggingface/download"))
        #expect(artifacts[1].lastPathComponent == Variant.base.rawValue)
    }

    @Test("Yarım kalan indirme siliniyor")
    func removesIncompleteDownload() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        try writeArtifacts(for: .base, in: root)
        let freed = OfflineModelManager.discardIncompleteSpeechDownload(variant: .base, in: root)

        #expect(freed >= 4_096)
        for folder in OfflineModelManager.speechArtifacts(for: .base, in: root) {
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
    }

    @Test("Temizlik komşu varyantı bozmuyor")
    func doesNotTouchOtherVariants() throws {
        // Kör bir `.cache` silme bunu bozardı; temizlik varyantla sınırlı.
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        try writeArtifacts(for: .base, in: root)
        try writeArtifacts(for: .small, in: root)

        OfflineModelManager.discardIncompleteSpeechDownload(variant: .base, in: root)

        for folder in OfflineModelManager.speechArtifacts(for: .small, in: root) {
            #expect(FileManager.default.fileExists(atPath: folder.path))
        }
    }

    @Test("Silinecek bir şey yoksa iş yapılmıyor")
    func noOpWhenNothingOnDisk() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(OfflineModelManager.discardIncompleteSpeechDownload(variant: .tiny, in: root) == 0)
    }
}

// MARK: - Varyant başına tek indirme

/// Testin açana kadar işi bekleten kapı. İptale BİLEREK tepki vermiyor:
/// "bir bekleyicinin iptali işi durdurmuyor" testinde işin iptal edilip
/// edilmediği kapı açıldıktan sonra `Task.isCancelled` ile okunuyor.
private actor UcusKapisi {
    private var isOpen = false
    private var pending: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { pending.append($0) }
    }

    func open() {
        isOpen = true
        for continuation in pending { continuation.resume() }
        pending.removeAll()
    }
}

private actor UcusSayaci {
    private(set) var runs = 0
    private(set) var sawCancellation = false
    func increment() { runs += 1 }
    func markCancelled() { sawCancellation = true }
}

/// Koşul tutana kadar kısa aralıklarla bekler; en fazla ~2 sn. Sabit bir
/// uyku yerine koşul beklemek, yavaş CI'da yanlış kırmızıyı önlüyor.
private func bekle(_ condition: () async -> Bool) async {
    for _ in 0..<400 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

@Suite("Varyant başına tek indirme")
struct SingleFlightTests {

    @Test("Aynı anahtar için ikinci çağrı yeni iş başlatmıyor, süreni bekliyor")
    func secondCallJoinsRunningFlight() async throws {
        // Eskiden aynı varyant iki kez indirilebiliyordu; biri bitince
        // yaptığı temizlik ötekinin dosyalarını siliyordu.
        let flights = SingleFlight<Int>()
        let gate = UcusKapisi()
        let counter = UcusSayaci()
        let operation: @Sendable () async throws -> Int = {
            await counter.increment()
            await gate.wait()
            return 42
        }

        let first = Task { try await flights.run(key: "base", operation: operation) }
        await bekle { await flights.waiterCount(for: "base") == 1 }
        let second = Task { try await flights.run(key: "base", operation: operation) }
        await bekle { await flights.waiterCount(for: "base") == 2 }
        #expect(await flights.waiterCount(for: "base") == 2)

        await gate.open()

        #expect(try await first.value == 42)
        #expect(try await second.value == 42)
        #expect(await counter.runs == 1)
        #expect(await flights.activeCount == 0)
    }

    @Test("Farklı anahtarlar birbirini beklemiyor")
    func differentKeysRunSeparately() async throws {
        let flights = SingleFlight<Int>()
        let counter = UcusSayaci()

        let a = try await flights.run(key: "tiny") { await counter.increment(); return 1 }
        let b = try await flights.run(key: "small") { await counter.increment(); return 2 }

        #expect(a == 1)
        #expect(b == 2)
        #expect(await counter.runs == 2)
    }

    @Test("Biten işten sonra aynı anahtar yeni iş başlatıyor")
    func finishedFlightIsNotReused() async throws {
        // Kayıt silinmeseydi başarısız bir indirmenin hatası sonsuza dek
        // yeniden döndürülürdü.
        let flights = SingleFlight<Int>()
        let counter = UcusSayaci()

        _ = try await flights.run(key: "base") { await counter.increment(); return 1 }
        _ = try await flights.run(key: "base") { await counter.increment(); return 2 }

        #expect(await counter.runs == 2)
        #expect(await flights.activeCount == 0)
    }

    @Test("Bir bekleyicinin iptali, öteki beklerken işi durdurmuyor")
    func cancellingOneWaiterKeepsFlightAlive() async throws {
        // Kapanan bir görünüm modelinin `deinit`'i ötekinin indirmesini
        // öldürmemeli.
        let flights = SingleFlight<Int>()
        let gate = UcusKapisi()
        let operation: @Sendable () async throws -> Int = {
            await gate.wait()
            return Task.isCancelled ? -1 : 7
        }

        let first = Task { try await flights.run(key: "base", operation: operation) }
        await bekle { await flights.waiterCount(for: "base") == 1 }
        let second = Task { try await flights.run(key: "base", operation: operation) }
        await bekle { await flights.waiterCount(for: "base") == 2 }

        first.cancel()
        await bekle { await flights.waiterCount(for: "base") == 1 }
        #expect(await flights.waiterCount(for: "base") == 1)

        await gate.open()

        // İptal edilen çağıran sonuç ne olursa olsun iptal görüyor.
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(try await second.value == 7)
    }

    @Test("Bekleyen herkes iptal edince iş de iptal ediliyor")
    func cancellingLastWaiterCancelsFlight() async throws {
        let flights = SingleFlight<Int>()
        let counter = UcusSayaci()
        let operation: @Sendable () async throws -> Int = {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                await counter.markCancelled()
                throw error
            }
            return 1
        }

        let only = Task { try await flights.run(key: "base", operation: operation) }
        await bekle { await flights.waiterCount(for: "base") == 1 }
        only.cancel()

        await #expect(throws: CancellationError.self) { try await only.value }
        // `run` iş bitmeden dönmüyor; bu yüzden bayrak burada kesin.
        #expect(await counter.sawCancellation)
        #expect(await flights.activeCount == 0)
    }
}
