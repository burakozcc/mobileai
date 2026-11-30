//
//  NeuralSummarizerTests.swift
//  AuraVoiceTests
//
//  Nöral özetleyicinin map-reduce iskeleti. Gerçek model olmadan, sahte
//  üreticiyle test ediliyor — bağımlılık gelmeden mantık doğrulanmış olsun.
//

import Testing
import Foundation
@testable import AuraVoice

// MARK: - Sahte üretici

private actor MockTextGenerator: TextGenerator {

    /// Bir `generate` çağrısında üreticiye gelenler.
    struct Call: Sendable {
        let prompt: String
        let grammar: String?
        let maxTokens: Int
    }

    /// Her `generate` çağrısına verilecek yanıtlar, sırayla.
    private var responses: [String]
    private var received: [Call] = []
    private let ready: Bool
    private let failure: (any Error)?
    /// Bu kadar başarılı çağrıdan SONRA `failure` fırlatılır; `nil` ise hep.
    /// Map'in bitip reduce'un patladığı durumu kurmak için.
    private let failAfter: Int?

    init(
        responses: [String] = [],
        ready: Bool = true,
        failure: (any Error)? = nil,
        failAfter: Int? = nil
    ) {
        self.responses = responses
        self.ready = ready
        self.failure = failure
        self.failAfter = failAfter
    }

    var isReady: Bool { ready }

    func generate(prompt: String, grammar: String?, maxTokens: Int) async throws -> String {
        if let failure, received.count >= (failAfter ?? 0) { throw failure }
        received.append(Call(prompt: prompt, grammar: grammar, maxTokens: maxTokens))
        guard !responses.isEmpty else { return "" }
        return responses.removeFirst()
    }

    func tokenCount(_ text: String) async -> Int {
        TranscriptChunker.estimateTokens(text)
    }

    func unload() async {}

    func calls() -> [Call] { received }
    func prompts() -> [String] { received.map(\.prompt) }
    func callCount() -> Int { received.count }
}

private func segment(_ text: String, speaker: String? = nil, start: Double = 0) -> TranscriptSegment {
    TranscriptSegment(startSeconds: start, endSeconds: start + 5, text: text, speakerLabel: speaker)
}

private func input(
    segments: [TranscriptSegment] = [],
    transcript: String = "",
    duration: Double = 600
) -> SummarizationInput {
    SummarizationInput(
        transcript: transcript,
        segments: segments,
        template: .meetingNotes,
        language: "tr",
        durationSeconds: duration
    )
}

// MARK: - Parçalama

@Suite("Deşifre parçalama")
struct TranscriptChunkerTests {

    @Test("Kısa deşifre tek parça kalıyor")
    func shortTranscriptStaysWhole() {
        let chunks = TranscriptChunker.chunks(lines: ["birinci satır", "ikinci satır"], tokenBudget: 1_000)
        #expect(chunks.count == 1)
        #expect(chunks[0].lineRange == 0..<2)
    }

    @Test("Bütçe aşılınca bölünüyor ve tüm satırlar kapsanıyor")
    func longTranscriptIsSplitAndCovered() {
        let lines = (0..<40).map { "Bu on üçüncü çeyrekte konuşulan \($0) numaralı uzunca bir cümledir." }
        let chunks = TranscriptChunker.chunks(lines: lines, tokenBudget: 120)

        #expect(chunks.count > 1)
        #expect(chunks.first?.lineRange.lowerBound == 0)
        #expect(chunks.last?.lineRange.upperBound == lines.count)

        // Boşluk kalmamalı: her parça bir öncekinin bitişinden önce başlıyor.
        for (previous, current) in zip(chunks, chunks.dropFirst()) {
            #expect(current.lineRange.lowerBound < previous.lineRange.upperBound)
        }
    }

    @Test("Komşu parçalar bindirmeli")
    func chunksOverlap() {
        let lines = (0..<30).map { "Satır \($0) — burada makul uzunlukta bir cümle var." }
        let chunks = TranscriptChunker.chunks(lines: lines, tokenBudget: 100)

        #expect(chunks.count > 1)
        for (previous, current) in zip(chunks, chunks.dropFirst()) {
            let overlap = previous.lineRange.upperBound - current.lineRange.lowerBound
            #expect(overlap >= 1)
            #expect(overlap <= TranscriptChunker.overlapLines)
        }
    }

    @Test("Tek satır bütçeyi aşsa bile döngü ilerliyor")
    func oversizedSingleLineDoesNotStall() {
        // Aksi halde parçalayıcı sonsuza kadar aynı satırda kalırdı.
        let lines = [String(repeating: "a", count: 5_000), "kısa satır"]
        let chunks = TranscriptChunker.chunks(lines: lines, tokenBudget: 50)

        #expect(chunks.count >= 1)
        #expect(chunks.last?.lineRange.upperBound == lines.count)
    }

    @Test("Boş girdi boş sonuç veriyor")
    func emptyInput() {
        #expect(TranscriptChunker.chunks(lines: []).isEmpty)
        #expect(TranscriptChunker.chunks(lines: ["a"], tokenBudget: 0).isEmpty)
    }

    @Test("Konuşmacı etiketi satıra taşınıyor")
    func speakerLabelIsCarried() {
        let lines = TranscriptChunker.lines(
            segments: [
                segment("Lansmanı öne çekiyoruz.", speaker: "Konuşmacı 1"),
                segment("Tamam, takvimi güncellerim.", speaker: "Konuşmacı 2")
            ],
            transcript: ""
        )
        // Aksiyon sorumlusunu çıkarmak için elimizdeki tek sinyal bu.
        #expect(lines[0] == "Konuşmacı 1: Lansmanı öne çekiyoruz.")
        #expect(lines[1] == "Konuşmacı 2: Tamam, takvimi güncellerim.")
    }

    @Test("Etiketsiz segment düz metin kalıyor")
    func unlabelledSegmentStaysPlain() {
        let lines = TranscriptChunker.lines(segments: [segment("Merhaba.")], transcript: "")
        #expect(lines == ["Merhaba."])
    }

    @Test("Segment yoksa cümlelere düşülüyor")
    func fallsBackToSentences() {
        let lines = TranscriptChunker.lines(
            segments: [],
            transcript: "Birinci cümle burada duruyor. İkinci cümle de burada."
        )
        #expect(lines.count == 2)
    }

    @Test("Türkçe token tahmini kelime sayımından yüksek")
    func turkishEstimateIsConservative() {
        // Türkçe sondan eklemeli; İngilizce varsayımıyla yapılan tahmin iki kat
        // yanlış çıkar ve parça bağlama sığmaz.
        let text = "gerçekleştirebileceğimizi değerlendirdik"
        let words = text.split(separator: " ").count
        #expect(TranscriptChunker.estimateTokens(text) > words * 2)
    }
}

// MARK: - Çıktı ayrıştırma

@Suite("Model çıktısı ayrıştırma")
struct PointsParsingTests {

    @Test("K/D/A satırları ayrılıyor")
    func parsesAllThreeKinds() {
        let points = Points.parse("""
        K: Lansman iki hafta öne çekildi.
        D: Bütçe artışı onaylandı.
        A: Pazarlama takvimi güncelleyecek.
        """)

        #expect(points.keyPoints == ["Lansman iki hafta öne çekildi."])
        #expect(points.decisions == ["Bütçe artışı onaylandı."])
        #expect(points.actions == ["Pazarlama takvimi güncelleyecek."])
    }

    @Test("Biçim dışı satırlar atılıyor")
    func dropsMalformedLines() {
        // Gramer bunu engelliyor ama ayrıştırıcı yine de dayanıklı olmalı:
        // SummaryDocument her serseri satırı sessizce maddeye çeviriyor.
        let points = Points.parse("""
        İşte özet:
        K: Gerçek madde.

        - başka bir şey
        """)
        #expect(points.keyPoints == ["Gerçek madde."])
        #expect(points.decisions.isEmpty)
    }

    @Test("Küçük harfli önek de tanınıyor")
    func lowercasePrefixWorks() {
        #expect(Points.parse("k: madde").keyPoints == ["madde"])
    }

    @Test("Boş gövde madde üretmiyor")
    func emptyBodyIsSkipped() {
        #expect(Points.parse("K:   \nD:").isEmpty)
    }

    @Test("Birleştirme tekrarları eliyor")
    func mergeRemovesDuplicates() {
        // Bindirmeli parçalama sınırdaki cümleyi iki kez gösteriyor.
        var first = Points.parse("K: Lansman öne çekildi.\nD: Bütçe onaylandı.")
        first.merge(Points.parse("K: Lansman öne çekildi.\nA: Takvim güncellenecek."))

        #expect(first.keyPoints.count == 1)
        #expect(first.decisions.count == 1)
        #expect(first.actions.count == 1)
    }

    @Test("Tekrar eleme Türkçe büyük-küçük harfe takılmıyor")
    func mergeIsTurkishAware() {
        var points = Points.parse("K: İstanbul ofisi taşınıyor.")
        points.merge(Points.parse("K: istanbul ofisi taşınıyor."))
        #expect(points.keyPoints.count == 1)
    }

    @Test("Farklı maddeler korunuyor ve sırası bozulmuyor")
    func mergeKeepsDistinctInOrder() {
        var points = Points.parse("K: Birinci.")
        points.merge(Points.parse("K: İkinci.\nK: Üçüncü."))
        #expect(points.keyPoints == ["Birinci.", "İkinci.", "Üçüncü."])
    }

    @Test("Satır biçimine geri dönüşüm kayıpsız")
    func roundTripThroughLines() {
        let original = Points.parse("K: bir\nD: iki\nA: üç")
        #expect(Points.parse(original.asLines()) == original)
    }

    @Test("Sınırda kesilen son satır madde sayılmıyor")
    func unterminatedLastLineIsDropped() {
        // maxTokens sınırında kesilen üretim yarım cümleyle biter; o satır
        // işaretlenebilir görev olarak nota yazılmamalı.
        let points = Points.parse(
            "K: Lansman öne çekildi.\nA: Ahmet cuma gününe kadar rap",
            droppingUnterminatedLine: true
        )
        #expect(points.keyPoints == ["Lansman öne çekildi."])
        #expect(points.actions.isEmpty)
    }

    @Test("Satır sonuyla biten çıktıda hiçbir satır atılmıyor")
    func terminatedOutputKeepsEveryLine() {
        let points = Points.parse(
            "K: Lansman öne çekildi.\nA: Ahmet cuma günü raporu gönderecek.\n",
            droppingUnterminatedLine: true
        )
        #expect(points.keyPoints == ["Lansman öne çekildi."])
        #expect(points.actions == ["Ahmet cuma günü raporu gönderecek."])
    }

    @Test("Hiç satır sonu yoksa tek satır da yarım sayılıyor")
    func singleUnterminatedLineIsDropped() {
        #expect(Points.parse("K: Yarım kalan madde", droppingUnterminatedLine: true).isEmpty)
        // Varsayılan davranış değişmedi: elle yazılmış metinde son satır geçerli.
        #expect(Points.parse("K: Yarım kalan madde").keyPoints == ["Yarım kalan madde"])
    }

    @Test("CRLF ile biten çıktı da tamamlanmış sayılıyor")
    func crlfCountsAsLineBreak() {
        // Swift'te "\r\n" tek karakter; hasSuffix("\n") onu kaçırırdı.
        #expect(Points.endsWithLineBreak("K: madde\r\n"))
        #expect(!Points.endsWithLineBreak("K: madde"))
        #expect(Points.parse("K: madde\r\n", droppingUnterminatedLine: true).keyPoints == ["madde"])
    }
}

// MARK: - Reduce gruplama

@Suite("Reduce gruplama")
struct ReduceGroupingTests {

    @Test("Gruplar bütçeyi aşmıyor, sıra ve maddeler korunuyor")
    func groupsRespectBudgetAndOrder() {
        let lines = ["a", "b", "c", "d", "e"]
        let groups = NeuralSummarizer.reduceGroups(lines: lines, costs: [4, 4, 4, 4, 4], budget: 10)
        #expect(groups == [["a", "b"], ["c", "d"], ["e"]])
    }

    @Test("Bütçeyi tek başına aşan satır kendi grubunu oluşturuyor")
    func oversizedLineGetsOwnGroup() {
        // Atlanırsa madde kaybolur; döngüye sokulursa hiç ilerlenmezdi.
        let groups = NeuralSummarizer.reduceGroups(lines: ["kısa", "dev", "kısa2"], costs: [2, 50, 2], budget: 10)
        #expect(groups == [["kısa"], ["dev"], ["kısa2"]])
    }

    @Test("Hepsi sığıyorsa tek grup")
    func everythingFitsInOneGroup() {
        let groups = NeuralSummarizer.reduceGroups(lines: ["a", "b", "c"], costs: [1, 1, 1], budget: 10)
        #expect(groups == [["a", "b", "c"]])
    }

    @Test("Boş liste grup üretmiyor")
    func emptyInputHasNoGroups() {
        #expect(NeuralSummarizer.reduceGroups(lines: [], costs: [], budget: 10).isEmpty)
    }
}

// MARK: - Uçtan uca

@Suite("Nöral özetleme akışı", .serialized)
struct NeuralSummarizerFlowTests {

    /// Sondaki boş satır bilinçli: gramer her satırı "\n" ile kapatıyor ve
    /// kapanmamış son satır artık "sınırda kesildi" sayılıp atılıyor.
    private let chunkResponse = """
    K: Lansman iki hafta öne çekildi.
    D: Bütçe artışı onaylandı.
    A: Pazarlama takvimi güncelleyecek.

    """

    /// Her biri tam 25 karakter = tahminciyle 10 jeton. 40 jetonluk bütçede
    /// parçalayıcı 0..<4 ve 2..<6 satırlarını alıyor: elle sayılmış 2 parça.
    private let sixLines: [TranscriptSegment] = (1...6).map { index in
        segment("Toplantı cümlesi numara \(index)")
    }

    /// "K: " ile birlikte 25 karakter = 10 jeton; reduce'ta satır sonuyla 11.
    private func mapResponse(_ numbers: ClosedRange<Int>) -> String {
        numbers.map { number in
            let padded = number < 10 ? "0\(number)" : "\(number)"
            return "K: Madde numarası \(padded) var.\n"
        }.joined()
    }

    @Test("Tek parçada reduce çağrılmıyor")
    func singleChunkSkipsReduce() async throws {
        let generator = MockTextGenerator(responses: [chunkResponse])
        let summarizer = NeuralSummarizer(generator: generator)

        let markdown = try await summarizer.summarize(input(
            segments: [segment("Lansmanı öne çekiyoruz.", speaker: "Konuşmacı 1")]
        ))

        #expect(await generator.callCount() == 1)
        #expect(markdown.contains("Lansman iki hafta öne çekildi."))
    }

    @Test("Üretilen markdown SummaryDocument sözleşmesine uyuyor")
    func outputMatchesMarkdownContract() async throws {
        let generator = MockTextGenerator(responses: [chunkResponse])
        let summarizer = NeuralSummarizer(generator: generator)

        let markdown = try await summarizer.summarize(input(segments: [segment("bir şeyler")]))
        let document = SummaryDocument.parse(markdown)

        // Model markdown YAZMIYOR; render tek yerden yapılıyor ki toggleTask ve
        // taskProgress sözleşmesi modelin keyfine kalmasın.
        #expect(document.title?.isEmpty == false)
        #expect(document.sections.contains { $0.containsTasks })
        #expect(SummaryDocument.taskProgress(in: markdown).total == 1)
    }

    @Test("Her parça için bir çağrı yapılıyor")
    func callsGeneratorPerChunk() async throws {
        let generator = MockTextGenerator(responses: Array(repeating: chunkResponse, count: 5))
        let summarizer = NeuralSummarizer(generator: generator, tokenBudget: 40)

        _ = try await summarizer.summarize(input(segments: sixLines))

        // İki parça, iki map çağrısı. Aynı üç madde tekrar edildiği için
        // birleşik liste 3 maddede kalıyor ve reduce hiç çağrılmıyor.
        #expect(await generator.callCount() == 2)
    }

    @Test("Uzun madde listesi gruplara bölünerek kısaltılıyor")
    func reduceIsGroupedByTokenBudget() async throws {
        // Map 10 ayrı madde üretiyor (her biri 11 jeton). 40 jetonluk bütçede
        // gruplar 3+3+3+1: üç reduce çağrısı, tek maddelik grup modele gitmiyor.
        // Eskiden 10 maddenin hepsi TEK isteme konuyordu.
        let generator = MockTextGenerator(responses: [
            mapResponse(1...5),
            mapResponse(6...10),
            "K: Özet bir.\n",
            "K: Özet iki.\n",
            "K: Özet üç.\n"
        ])
        let summarizer = NeuralSummarizer(generator: generator, tokenBudget: 40)

        let markdown = try await summarizer.summarize(input(segments: sixLines, duration: 3_600))

        let prompts = await generator.prompts()
        #expect(prompts.count == 5)
        for prompt in prompts.dropFirst(2) {
            let items = prompt.components(separatedBy: "Madde numarası").count - 1
            #expect(items == 3)
        }
        #expect(markdown.contains("Özet bir"))
        #expect(markdown.contains("Özet üç"))
        // Tek maddelik son grup olduğu gibi korunuyor.
        #expect(markdown.contains("numarası 10"))
    }

    @Test("Reduce hatasında map sonucu korunuyor")
    func reduceFailureKeepsMapResult() async throws {
        // İki map çağrısı başarılı, ilk reduce çağrısı patlıyor. Dakikalarca
        // süren map emeği atılıp çıkarımsala düşülmemeli.
        let generator = MockTextGenerator(
            responses: [mapResponse(1...5), mapResponse(6...10)],
            failure: AuraError.engineFailure("istem sığmıyor"),
            failAfter: 2
        )
        let summarizer = NeuralSummarizer(generator: generator, tokenBudget: 40)

        let markdown = try await summarizer.summarize(input(segments: sixLines, duration: 3_600))

        #expect(markdown.contains("numarası 01"))
        #expect(markdown.contains("numarası 10"))
        // Çıkarımsal yedek deşifre cümlelerinden madde yapardı.
        #expect(!markdown.contains("cümlesi numara"))
    }

    @Test("Sınırda kesilen reduce çıktısı o grubu düşürmüyor")
    func truncatedReduceOutputKeepsGroup() async throws {
        // İkinci grubun reduce'u satır sonuyla bitmiyor: liste eksik. O grubun
        // üç maddesi olduğu gibi kalmalı, yarım "Özet iki" ise hiç görünmemeli.
        let generator = MockTextGenerator(responses: [
            mapResponse(1...5),
            mapResponse(6...10),
            "K: Özet bir.\n",
            "K: Özet iki yarım kal",
            "K: Özet üç.\n"
        ])
        let summarizer = NeuralSummarizer(generator: generator, tokenBudget: 40)

        let markdown = try await summarizer.summarize(input(segments: sixLines, duration: 3_600))

        #expect(!markdown.contains("Özet iki"))
        #expect(markdown.contains("numarası 04"))
        #expect(markdown.contains("numarası 05"))
        #expect(markdown.contains("numarası 06"))
    }

    @Test("Map çıktısında kesilen son satır nota girmiyor")
    func truncatedMapLineIsDropped() async throws {
        let generator = MockTextGenerator(responses: [
            "K: Lansman iki hafta öne çekildi.\nA: Ahmet cuma gününe kadar rap"
        ])
        let summarizer = NeuralSummarizer(generator: generator)

        let markdown = try await summarizer.summarize(input(segments: [segment("Lansmanı öne çekiyoruz.")]))

        #expect(markdown.contains("Lansman iki hafta öne çekildi."))
        #expect(!markdown.contains("cuma gününe kadar rap"))
        #expect(SummaryDocument.taskProgress(in: markdown).total == 0)
    }

    @Test("Model hazır değilse çıkarımsala düşülüyor")
    func fallsBackWhenNotReady() async throws {
        let generator = MockTextGenerator(ready: false)
        let summarizer = NeuralSummarizer(generator: generator)

        let markdown = try await summarizer.summarize(input(
            transcript: "Lansman tarihini konuştuk ve öne çekmeye karar verdik. Pazarlama takvimi güncelleyecek."
        ))

        // Kullanıcı hiçbir koşulda özetsiz kalmamalı.
        #expect(!markdown.isEmpty)
        #expect(markdown.hasPrefix("###"))
        #expect(await generator.callCount() == 0)
    }

    @Test("Üretim hatası özet üretmeyi engellemiyor")
    func generationFailureFallsBack() async throws {
        let generator = MockTextGenerator(failure: AuraError.engineFailure("model çöktü"))
        let summarizer = NeuralSummarizer(generator: generator)

        let markdown = try await summarizer.summarize(input(
            transcript: "Bütçe artışı onaylandı. Ekip cuma günü yayına alacak."
        ))
        #expect(markdown.hasPrefix("###"))
    }

    @Test("Boş model çıktısı yedeğe düşürüyor")
    func emptyModelOutputFallsBack() async throws {
        let generator = MockTextGenerator(responses: ["", "", ""])
        let summarizer = NeuralSummarizer(generator: generator)

        let markdown = try await summarizer.summarize(input(
            transcript: "Karar verildi: lansman öne alınıyor."
        ))
        #expect(markdown.hasPrefix("###"))
    }

    @Test("İptal yedek üretmeden yukarı taşınıyor")
    func cancellationPropagates() async {
        let generator = MockTextGenerator(failure: CancellationError())
        let summarizer = NeuralSummarizer(generator: generator)

        await #expect(throws: CancellationError.self) {
            _ = try await summarizer.summarize(input(segments: [segment("bir şey")]))
        }
    }

    @Test("Gramer ve jeton sınırı üreticiye iletiliyor")
    func grammarIsPassedThrough() async throws {
        // Gramer olmadan model biçim dışına çıkıyor ve SummaryDocument o
        // satırları sessizce maddeye çeviriyor. Eski test yalnızca sabitin
        // içeriğine bakıyordu; gramer hiç iletilmese de geçerdi.
        let generator = MockTextGenerator(responses: [
            mapResponse(1...5),
            mapResponse(6...10),
            "K: Özet bir.\n",
            "K: Özet iki.\n",
            "K: Özet üç.\n"
        ])
        let summarizer = NeuralSummarizer(generator: generator, tokenBudget: 40)

        _ = try await summarizer.summarize(input(segments: sixLines, duration: 3_600))

        let calls = await generator.calls()
        #expect(calls.count == 5)
        for call in calls {
            #expect(call.grammar == SummaryPrompt.grammar)
        }
        #expect(calls.prefix(2).map(\.maxTokens) == [220, 220])
        #expect(calls.dropFirst(2).map(\.maxTokens) == [512, 512, 512])
        #expect(SummaryPrompt.grammar.contains("\"K: \""))
    }

    @Test("Türkçe ve İngilizce istemler ayrışıyor")
    func promptsAreLocalised() {
        #expect(SummaryPrompt.system(language: "tr").contains("Türkçe"))
        #expect(SummaryPrompt.system(language: "en").contains("meeting"))
        // Dil boşsa Türkçe varsayılıyor: hedef kitle Türkçe.
        #expect(SummaryPrompt.system(language: "").contains("Türkçe"))
    }

    @Test("Üretici yoksa fabrika çıkarımsal veriyor")
    func factoryDefaultsToExtractive() async throws {
        let summarizer = LocalSummarizerFactory.makeDefault()
        let markdown = try await summarizer.summarize(input(transcript: "Kısa bir toplantı metni burada."))
        #expect(markdown.hasPrefix("###"))
    }
}

@Suite("Bellek kapısı")
struct NeuralMemoryGateTests {

    @Test("Düşük bellekli cihazda nöral yol açılmıyor")
    func lowMemoryDeviceStaysExtractive() {
        // 4 GB'lık bir cihazda 1,28 GB ağırlık + KV önbelleği, ASR'nin
        // yanında jetsam demek: uygulama ölür ve kullanıcı toplantısını
        // kaybeder.
        #expect(!LocalSummarizerFactory.hasMemoryHeadroom(physicalBytes: 4 * 1024 * 1024 * 1024))
        #expect(!LocalSummarizerFactory.hasMemoryHeadroom(physicalBytes: 3 * 1024 * 1024 * 1024))
    }

    @Test("Yeterli bellekte kapı açık")
    func highMemoryDevicePasses() {
        #expect(LocalSummarizerFactory.hasMemoryHeadroom(physicalBytes: 6 * 1024 * 1024 * 1024))
        #expect(LocalSummarizerFactory.hasMemoryHeadroom(physicalBytes: 8 * 1024 * 1024 * 1024))
    }

    @Test("Model boyutu Hugging Face'in bildirdiği değer")
    func modelSizeMatchesHuggingFace() {
        // Tahmin değil: unsloth/Qwen3.5-2B-GGUF ağaç ucundan alındı.
        #expect(OfflineModelManager.NeuralModel.expectedBytes == 1_280_835_840)
        #expect(OfflineModelManager.NeuralModel.fileName == "Qwen3.5-2B-Q4_K_M.gguf")
    }

    @Test("Büyük model MB yerine GB olarak gösteriliyor")
    func largeModelShowsGigabytes() {
        let label = ModelDownloadViewModel.Row.sizeLabel(
            megabytes: OfflineModelManager.NeuralModel.approximateMegabytes
        )
        #expect(label.contains("GB"))
        #expect(ModelDownloadViewModel.Row.sizeLabel(megabytes: 627) == "~627 MB")
    }
}
