//
//  AudioUploadPlanner.swift
//  AuraVoice
//
//  Uzun kayıtların bulut yüklemesi için parçalama planı ve parça
//  transkriptlerinin zaman ekseninde birleştirilmesi.
//
//  Buradaki her şey SAF: dosya sistemi ve AVFoundation'a dokunmaz. Böylece
//  sınır davranışı (kelime kesilmesi, bindirme temizliği, zaman kaydırma)
//  gerçek ses dosyası olmadan test edilebiliyor. Asıl kodlama ve kesme işini
//  `AudioUploadPreparer` yapıyor.
//

import Foundation

public struct AudioUploadChunk: Sendable, Equatable {

    public let index: Int
    /// Parçanın orijinal kayıttaki başlangıcı.
    public let startSeconds: Double
    /// Bindirme kuyruğu dahil parça uzunluğu.
    public let durationSeconds: Double

    public init(index: Int, startSeconds: Double, durationSeconds: Double) {
        self.index = index
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
    }

    public var endSeconds: Double { startSeconds + durationSeconds }
}

public struct TranscribedChunk: Sendable {

    public let chunk: AudioUploadChunk
    public let output: TranscriptionOutput

    public init(chunk: AudioUploadChunk, output: TranscriptionOutput) {
        self.chunk = chunk
        self.output = output
    }
}

public enum AudioUploadPlanner {

    /// Komşu parçalar bu kadar saniye üst üste biner ki kesme noktasına denk
    /// gelen kelime iki parçadan en az birinde tam duyulsun. Birleştirmede
    /// fazlalık atılıyor.
    ///
    /// Bu sayı sunucuyu da bağlıyor: parçalı bir işin ölçülen süresinden
    /// bindirme düşülüyor (PROXY-SOZLESMESI.md §5.2). Değiştiren sözleşmeyi
    /// de değiştirmeli.
    public static let overlapSeconds: Double = 1.5

    /// Sınırın tamamını doldurmuyoruz: AAC bit hızı anlık olarak hedefin
    /// üstüne çıkabiliyor, kenardan dönen 413 tüm işi çöpe atardı.
    public static let safetyFactor: Double = 0.85

    /// Bundan kısa parçalar üretmenin anlamı yok; sınır bu kadar dar geliyorsa
    /// sorun boyut değil, girdi bozukluğudur.
    public static let minimumChunkSeconds: Double = 30

    /// Bindirme tekrarı aranırken bakılan en uzun sözcük dizisi. 1,5 saniyelik
    /// bindirmeye sığan konuşma birkaç sözcük; bunun ötesindeki eşleşme
    /// tekrar değil, gerçekten iki kez söylenmiş bir cümledir.
    static let maxRepeatWords = 12

    // MARK: Planlama

    /// Kaydı sınırın altında kalan parçalara böler.
    ///
    /// - Parameters:
    ///   - totalSeconds: Kaydın toplam süresi.
    ///   - bytesPerSecond: Yüklenecek (sıkıştırılmış) biçimin saniyedeki boyutu.
    ///   - limitBytes: Sağlayıcının yükleme sınırı.
    /// - Returns: En az bir parça. Bölmeye gerek yoksa tüm kaydı kapsayan tek parça.
    public static func plan(
        totalSeconds: Double,
        bytesPerSecond: Double,
        limitBytes: Int
    ) -> [AudioUploadChunk] {

        let whole = [AudioUploadChunk(index: 0, startSeconds: 0, durationSeconds: max(0, totalSeconds))]

        guard totalSeconds > 0, bytesPerSecond > 0, limitBytes > 0 else { return whole }

        let budget = Double(limitBytes) * safetyFactor
        var maxChunkSeconds = budget / bytesPerSecond

        // Tek parçaya sığıyorsa hiç bölme.
        if maxChunkSeconds >= totalSeconds { return whole }

        maxChunkSeconds = max(maxChunkSeconds, minimumChunkSeconds)
        let step = maxChunkSeconds - overlapSeconds
        guard step > 0 else { return whole }

        var chunks: [AudioUploadChunk] = []
        var start: Double = 0
        var index = 0

        while start < totalSeconds - 0.001 {
            let duration = min(maxChunkSeconds, totalSeconds - start)
            chunks.append(AudioUploadChunk(index: index, startSeconds: start, durationSeconds: duration))

            // Bu parça kaydın sonuna vardıysa dur.
            if start + duration >= totalSeconds - 0.001 { break }

            start += step
            index += 1
        }

        return chunks.isEmpty ? whole : chunks
    }

    // MARK: Birleştirme

    /// Parça transkriptlerini tek bir transkripte dönüştürür.
    ///
    /// Segment zamanları parçanın kayıttaki başlangıcıyla kaydırılır ve
    /// bindirme bölgesinde ikinci kez duyulan konuşma ayıklanır.
    public static func merge(_ pieces: [TranscribedChunk]) -> TranscriptionOutput {

        let ordered = pieces.sorted { $0.chunk.index < $1.chunk.index }
        guard let first = ordered.first else {
            return TranscriptionOutput(text: "", segments: [], language: "")
        }
        guard ordered.count > 1 else {
            return shifted(first, previous: nil)
        }

        var segments: [TranscriptSegment] = []
        var texts: [String] = []
        var language = ""
        // Yalnız HEMEN önceki parçanın (mutlak zamana taşınmış) segmentleri:
        // bindirme komşu iki parça arasında. İlk parçada `nil`.
        var previous: [TranscriptSegment]?

        for piece in ordered {
            let merged = shifted(piece, previous: previous)
            segments.append(contentsOf: merged.segments)

            let text = merged.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { texts.append(text) }
            if language.isEmpty { language = merged.language }

            previous = merged.segments
        }

        return TranscriptionOutput(
            text: texts.joined(separator: " "),
            segments: segments.sorted { $0.startSeconds < $1.startSeconds },
            language: language
        )
    }

    /// Tek parçayı mutlak zamana taşır ve bindirme artığını temizler.
    ///
    /// ESKİ KURAL ve neden değişti: sonraki parçada orta noktası bindirme
    /// sınırından önce kalan segment TÜMÜYLE atılıyordu. Whisper segmentleri
    /// tipik olarak 2-10 saniye, bindirme ise 1,5 saniye; yani her parça
    /// sınırında, bindirmede başlayıp sınırın ötesine uzanan bir segment
    /// vardı. Örneğin [0,0 – 2,9] segmenti (orta 1,45) atılınca 1,5-2,9 sn
    /// arasındaki konuşma HİÇBİR parçada kalmıyordu — önceki parçanın sesi
    /// zaten 1,5'te bitiyor. 100 dakikayı aşan her bulut kaydında, her parça
    /// sınırında cümle düşebiliyordu.
    ///
    /// YENİ KURAL — şüphede KORU (çift yazım veri kaybından iyidir):
    ///   1. Bindirme bölgesinde başlamayan segmente hiç dokunulmuyor.
    ///   2. Tümüyle bindirme bölgesinde kalan segment, yalnızca önceki
    ///      parçanın deşifresi segmentin SONUNA kadar uzanıyorsa atılıyor
    ///      (aynı sesi önceki parça baştan sona duydu). Önceki deşifre daha
    ///      erken bitiyorsa kural 3'e düşüyor: önceki parça o konuşmayı
    ///      yazmamış olabilir.
    ///   3. Bindirmede başlayan diğer her segment korunuyor; yalnızca
    ///      başındaki, önceki parçanın sonunu sözcüğü sözcüğüne yineleyen
    ///      kısım kırpılıyor. Kırpınca boş kalan segment (tam tekrar) atılıyor.
    ///
    /// - Parameter previous: Hemen önceki parçanın mutlak zamanlı segmentleri;
    ///   ilk parça için `nil`.
    private static func shifted(
        _ piece: TranscribedChunk,
        previous: [TranscriptSegment]?
    ) -> TranscriptionOutput {

        let base = piece.chunk.startSeconds
        let cutoff = base + overlapSeconds

        // Önceki parçanın deşifresinin ulaştığı son an. `nil` iki durumda:
        // ilk parça (bindirme yok) ya da önceki parça sessiz/segmentsiz —
        // ikisinde de ayıklanacak bir tekrar olamaz.
        let previousEnd: Double? = previous?.map(\.endSeconds).max()
        let tail: [String] = previous.map { tailWords(of: $0) } ?? []

        var kept: [TranscriptSegment] = []
        for segment in piece.output.segments {
            let start = base + segment.startSeconds
            let end = base + max(segment.startSeconds, segment.endSeconds)
            var text = segment.text

            if let previousEnd, start < cutoff, previousEnd >= start {
                if end <= cutoff, previousEnd >= end {
                    // Kural 2: tümüyle bindirmede ve önceki parça burayı kapsıyor.
                    continue
                }
                // Kural 3: koru, yalnız yinelenen başı kırp.
                text = removingLeadingRepeat(of: tail, from: text)
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
            }

            kept.append(
                TranscriptSegment(
                    id: segment.id,
                    startSeconds: start,
                    endSeconds: end,
                    text: text,
                    speakerLabel: segment.speakerLabel
                )
            )
        }

        // Segment varsa metni onlardan kuruyoruz — yoksa bindirmede tekrarlanan
        // cümleler düz metne iki kez girerdi.
        if !piece.output.segments.isEmpty {
            let text = kept
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            return TranscriptionOutput(text: text, segments: kept, language: piece.output.language)
        }

        return TranscriptionOutput(
            text: piece.output.text,
            segments: kept,
            language: piece.output.language
        )
    }

    // MARK: Bindirme tekrarı

    /// Karşılaştırma biçimi: küçük harf, kenarındaki noktalama atılmış.
    /// Whisper aynı sözcüğü bir parçada "tamam," öbüründe "Tamam" yazabiliyor.
    private static func comparisonKey(_ token: Substring) -> String {
        String(token)
            .lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
    }

    /// Önceki parçanın sonundaki sözcükler (karşılaştırma biçiminde).
    private static func tailWords(of segments: [TranscriptSegment]) -> [String] {
        // Son iki segment yeter: bindirme 1,5 saniye, ama son segment tek
        // sözcüklük bir kuyruk olabilir.
        let text = segments.suffix(2).map(\.text).joined(separator: " ")
        var words: [String] = []
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            let key = comparisonKey(token)
            if !key.isEmpty { words.append(key) }
        }
        return Array(words.suffix(maxRepeatWords))
    }

    /// `text`in başında, `tailWords`ün SONUNU sözcüğü sözcüğüne yineleyen
    /// kısmı atar. Eşleşme yoksa metni olduğu gibi döner.
    ///
    /// Tek sözcüklük eşleşme tesadüf olabilir ("evet … evet"); yalnızca
    /// segmentin TAMAMI o sözcükse tekrar sayılıyor. Aksi halde en az iki
    /// sözcük gerekiyor — yanlış kırpma konuşma düşürür, bu yüzden eşik
    /// kırpmamaktan yana.
    static func removingLeadingRepeat(of tailWords: [String], from text: String) -> String {
        guard !tailWords.isEmpty else { return text }

        let tokens = text.split(whereSeparator: { $0.isWhitespace })

        // Yalnız noktalamadan oluşan belirteçler ("—") eşleşmeye katılmıyor;
        // kırpma noktası için özgün dizinleri ayrıca tutuyoruz.
        var wordKeys: [String] = []
        var wordTokenIndices: [Int] = []
        for (index, token) in tokens.enumerated() {
            let key = comparisonKey(token)
            if !key.isEmpty {
                wordKeys.append(key)
                wordTokenIndices.append(index)
            }
        }
        guard !wordKeys.isEmpty else { return text }

        // En uzun eşleşmeden başlayıp kısalt.
        var matched = 0
        var length = min(maxRepeatWords, tailWords.count, wordKeys.count)
        while length >= 1 {
            if Array(tailWords.suffix(length)) == Array(wordKeys.prefix(length)) {
                matched = length
                break
            }
            length -= 1
        }

        guard matched >= 2 || (matched == 1 && wordKeys.count == 1) else { return text }

        let firstKeptToken = wordTokenIndices[matched - 1] + 1
        return tokens[firstKeptToken...].joined(separator: " ")
    }
}
