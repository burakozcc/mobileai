//
//  AudioWaveformProcessor.swift
//  AuraVoice
//
//  Dalga formu verisi üzerindeki saf (yan etkisiz) dönüşümler. Görünümlerin
//  içinden çıkarıldı ki birim testlerle doğrulanabilsin — simülatör ya da
//  mikrofon gerektirmez.
//

import Foundation

public enum AudioWaveformProcessor {

    /// Sessizlikte bile çubukların görünmesini sağlayan taban değer.
    public static let silenceFloor: Float = 0.04

    /// RMS değerini (0...1 lineer genlik) algısal 0...1 çubuk yüksekliğine çevirir.
    /// -50 dBFS…0 dBFS bandı konuşmanın yaşadığı aralıktır.
    public static func normalize(rms: Float, floorDB: Float = -50) -> Float {
        guard rms > 0 else { return 0 }
        let db = 20 * log10(max(rms, 1e-7))
        let normalized = max(0, min(1, (db - floorDB) / -floorDB))
        return powf(normalized, 0.72)
    }

    /// Hızlı atak / yavaş bırakma zarfı — çubuklar titremek yerine akar.
    public static func smooth(previous: Float, target: Float, attack: Float = 0.65, release: Float = 0.28) -> Float {
        let factor = target > previous ? attack : release
        return min(1, max(0, previous + (target - previous) * factor))
    }

    /// Kayan pencereye yeni bir seviye ekler, pencere boyunu korur.
    public static func advance(window: [Float], with level: Float) -> [Float] {
        guard !window.isEmpty else { return [max(silenceFloor, level)] }
        var next = window
        next.removeFirst()
        next.append(min(1, max(silenceFloor, level)))
        return next
    }

    /// Uzun seviye dizisini kart önizlemesi için sabit sayıda örneğe indirger.
    /// Aralıktaki en yüksek değeri alır — ortalama alsaydık konuşma tepeleri
    /// silinir ve tüm kayıtlar birbirine benzerdi.
    public static func downsample(_ values: [Float], to count: Int) -> [Float] {
        guard count > 0 else { return [] }
        guard values.count > count else { return values }

        let bucketSize = Double(values.count) / Double(count)
        return (0..<count).map { index in
            let start = Int(Double(index) * bucketSize)
            let end = min(values.count, max(start + 1, Int(Double(index + 1) * bucketSize)))
            return values[start..<end].max() ?? silenceFloor
        }
    }

    /// Boş pencere üretir.
    public static func emptyWindow(resolution: Int) -> [Float] {
        Array(repeating: silenceFloor, count: max(1, resolution))
    }
}

// MARK: - Kaydın tamamının özeti

/// Kayıt boyunca biriken, sabit bellekli dalga formu özeti.
///
/// Not kartındaki önizleme eskiden canlı pencereden (56 örnek × 40 ms ≈ 2 sn)
/// üretiliyordu: 40 dakikalık toplantının kartı son iki saniyenin şeklini
/// taşıyor, duraklatılmışken bitirilen kayıt dümdüz çıkıyor ve bütün kartlar
/// birbirine benziyordu. Önizlemenin var olma sebebi kayıtları şeklinden
/// ayırt etmek; bunun için kaydın TAMAMI gerekiyor.
///
/// Bellek sabit: kova sayısı `capacity`ye ulaşınca komşu kovalar tepe değeri
/// korunarak ikişer ikişer birleştiriliyor ve bundan sonra her kova iki kat
/// örnek topluyor. Saatlerce süren kayıtta da dizi `capacity`yi aşmıyor.
public struct WaveformOverview: Sendable, Equatable {

    /// Dizinin ulaşabileceği en büyük kova sayısı (her zaman çift, en az 2).
    public let capacity: Int
    /// Kapanmış kovalar; her biri `samplesPerBucket` örneğin tepe değeri.
    public private(set) var buckets: [Float] = []
    /// Bir kovanın kaç örnek topladığı. Her birleştirmede ikiye katlanır.
    public private(set) var samplesPerBucket = 1

    private var pendingPeak: Float = 0
    private var pendingCount = 0

    public init(capacity: Int = 192) {
        // Tek sayıda kova ikişerli birleştirmede sonuncuyu açıkta bırakırdı.
        let even = capacity - (capacity % 2)
        self.capacity = max(2, even)
    }

    /// Henüz hiç örnek almadı mı.
    public var isEmpty: Bool { buckets.isEmpty && pendingCount == 0 }

    /// Yeni bir seviye (0...1) ekler.
    public mutating func append(_ level: Float) {
        let clamped = min(1, max(0, level))
        pendingPeak = max(pendingPeak, clamped)
        pendingCount += 1
        guard pendingCount >= samplesPerBucket else { return }

        buckets.append(pendingPeak)
        pendingPeak = 0
        pendingCount = 0

        if buckets.count >= capacity { halve() }
    }

    /// Kaydın tamamını `count` çubuğa indirger (soldan sağa: baş → son).
    ///
    /// Yarım kalan son kova da katılıyor: aksi halde kaydın son saniyeleri
    /// birleştirme büyüdükçe önizlemeden düşerdi.
    public func preview(count: Int) -> [Float] {
        var values = buckets
        if pendingCount > 0 { values.append(pendingPeak) }
        return AudioWaveformProcessor.downsample(values, to: count)
            .map { max(AudioWaveformProcessor.silenceFloor, $0) }
    }

    /// Komşu kovaları tepe değerini koruyarak birleştirir.
    ///
    /// Ortalama DEĞİL en yüksek değer: `downsample` ile aynı gerekçe —
    /// ortalama konuşma tepelerini siler.
    private mutating func halve() {
        var merged: [Float] = []
        merged.reserveCapacity(buckets.count / 2 + 1)
        var index = 0
        while index + 1 < buckets.count {
            merged.append(max(buckets[index], buckets[index + 1]))
            index += 2
        }
        if index < buckets.count { merged.append(buckets[index]) }
        buckets = merged
        samplesPerBucket *= 2
    }
}
