//
//  KayitDalgaFormuTests.swift
//  AuraVoiceTests
//
//  Not kartındaki dalga formu önizlemesinin kaydın TAMAMINI temsil etmesi.
//  Eskiden önizleme canlı pencereden (56 örnek × 40 ms ≈ 2 sn) üretiliyordu:
//  40 dakikalık toplantının kartı son iki saniyenin şeklini taşıyordu.
//

import Testing
@testable import AuraVoice

@Suite("Kaydın tamamının dalga formu özeti")
struct KayitDalgaFormuTests {

    @Test("Baştaki tepe uzun kayıttan sonra da önizlemede duruyor")
    func earlyPeakSurvivesLongRecording() {
        var overview = WaveformOverview(capacity: 8)
        overview.append(0.9)
        for _ in 0..<999 { overview.append(0.1) }

        let preview = overview.preview(count: 4)

        #expect(preview.count == 4)
        #expect(preview.first == 0.9)
        #expect(preview.last == 0.1)
    }

    @Test("Bellek sabit: saatlerce süren kayıtta kova sayısı kapasiteyi aşmıyor")
    func bucketCountStaysBounded() {
        var overview = WaveformOverview(capacity: 16)
        // 40 ms'de bir örnek: ~2 saat.
        for index in 0..<180_000 {
            overview.append(index % 2 == 0 ? 0.2 : 0.6)
        }
        #expect(overview.buckets.count < 16)
        #expect(overview.buckets.allSatisfy { $0 == 0.6 })
    }

    @Test("Kapasite dolunca komşu kovalar tepe korunarak birleşiyor")
    func halvingKeepsPeaks() {
        var overview = WaveformOverview(capacity: 4)
        overview.append(0.1)
        overview.append(0.9)
        overview.append(0.2)
        overview.append(0.3)

        #expect(overview.buckets == [0.9, 0.3])
        #expect(overview.samplesPerBucket == 2)
    }

    @Test("Yarım kalan son kova önizlemeye katılıyor")
    func pendingTailIsIncluded() {
        var overview = WaveformOverview(capacity: 4)
        for _ in 0..<4 { overview.append(0.1) }
        // Kova artık iki örnek topluyor; tek örnek açıkta kalıyor.
        overview.append(0.8)

        #expect(overview.preview(count: 3) == [0.1, 0.1, 0.8])
    }

    @Test("Kapasite çift sayıya ve en az ikiye yuvarlanıyor")
    func capacityIsEvenAndAtLeastTwo() {
        #expect(WaveformOverview(capacity: 5).capacity == 4)
        #expect(WaveformOverview(capacity: 1).capacity == 2)
        #expect(WaveformOverview(capacity: 0).capacity == 2)
    }

    @Test("Boş özet boş önizleme veriyor; değerler 0...1 aralığına kırpılıyor")
    func emptyAndClamped() {
        var overview = WaveformOverview()
        #expect(overview.isEmpty)
        #expect(overview.preview(count: 24).isEmpty)

        overview.append(2.0)
        #expect(!overview.isEmpty)
        #expect(overview.preview(count: 24) == [1.0])
    }

    @Test("Sessiz kayıt bile taban seviyenin altına inmiyor")
    func previewRespectsSilenceFloor() {
        var overview = WaveformOverview()
        for _ in 0..<10 { overview.append(0) }
        let preview = overview.preview(count: 5)
        #expect(preview.count == 5)
        #expect(preview.allSatisfy { $0 == AudioWaveformProcessor.silenceFloor })
    }
}
