//
//  KayitSesDosyasiTests.swift
//  AuraVoiceTests
//
//  Kaydın dosya tarafı: `RecordingSink`in kapanışta kuyruğu boşaltması ve
//  bildirdiği sürenin dosyayla eşleşmesi, yarım kalmış WAV başlığının
//  onarımı ve kayıt sırasında ölen oturumun dosyasının bulunması.
//
//  Mikrofon YOK: tamponlar elle üretiliyor. Giriş formatı bilerek hedefle
//  aynı örnekleme hızında (16 kHz) — örnekleme hızı dönüştürücüsünün kendi
//  gecikmesi sayımı bulandırmasın.
//

import Foundation
import AVFoundation
import Testing
@testable import AuraVoice

// MARK: - Yardımcılar

private enum KayitWAV {

    /// 16 kHz · mono · 16 bit yalın (44 baytlık) WAV başlığı. Boyut alanları
    /// verilen değerlerle yazılır — yarım kapanmış dosyayı taklit etmek için
    /// sıfır verilebilir.
    static func header(riffSize: UInt32, dataSize: UInt32, fillerBytes: Int = 0) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes += Array("RIFF".utf8) + le32(riffSize) + Array("WAVE".utf8)
        bytes += Array("fmt ".utf8) + le32(16)
        bytes += le16(1)            // PCM
        bytes += le16(1)            // mono
        bytes += le32(16_000)       // örnekleme hızı
        bytes += le32(32_000)       // bayt hızı
        bytes += le16(2)            // blok
        bytes += le16(16)           // bit
        if fillerBytes > 0 {
            // Core Audio'nun başlığı hizalamak için koyduğu dolgu yığını.
            bytes += Array("FLLR".utf8) + le32(UInt32(fillerBytes))
            bytes += Array(repeating: 0, count: fillerBytes)
        }
        bytes += Array("data".utf8) + le32(dataSize)
        return bytes
    }

    static func le32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
    }

    static func le16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
    }

    static func read32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kayit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// 16 kHz Float32 mono bir tampon (orta genlikli sinüs).
private func kayitTamponu(frames: AVAudioFrameCount) -> (AVAudioFormat, AVAudioPCMBuffer)? {
    guard let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    ),
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
    let channel = buffer.floatChannelData?[0]
    else { return nil }

    buffer.frameLength = frames
    for index in 0..<Int(frames) {
        channel[index] = 0.3 * sinf(Float(index) * 0.05)
    }
    return (format, buffer)
}

// MARK: - RecordingSink

@Suite("Kayıt dosyası yazımı")
struct KayitSinkTests {

    @Test("Kapanış kuyruktaki tamponları yazıyor; bildirilen süre dosyayla eşleşiyor")
    func closeDrainsQueueAndCountMatchesFile() throws {
        // Eskiden kuyruğa girmiş her yazma bloğu "kapandı mı" bayrağına
        // bakıp çıkıyordu ve `close()` bayrağı beklemeden ÖNCE kaldırıyordu:
        // durdurma anında kuyruktaki ses düşüyor, sayaç ise onu zaten
        // saymış oluyordu (kota yazılmamış ses için düşülüyordu).
        let directory = try KayitWAV.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("rec.wav")

        let made = try #require(kayitTamponu(frames: 1_600))
        let sink = try RecordingSink(url: url, inputFormat: made.0)

        // 10 × 0,1 sn; kapanış hemen ardından, yazmaları beklemeden.
        for _ in 0..<10 { sink.consume(made.1) }
        sink.close()

        let file = try AVAudioFile(forReading: url)
        #expect(sink.recordedFrames == file.length)
        // Aynı hızda yalnızca örnek biçimi dönüşüyor; sesin neredeyse tamamı
        // diske inmeli.
        #expect(sink.recordedFrames >= 15_000)
        #expect(sink.recordedSeconds >= 0.9)
        #expect(sink.writeFailure == nil)
    }

    @Test("Kapanıştan ve duraklatmadan sonra gelen tampon sayılmıyor")
    func buffersAfterCloseOrPauseAreIgnored() throws {
        let directory = try KayitWAV.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("rec.wav")

        let made = try #require(kayitTamponu(frames: 1_600))
        let sink = try RecordingSink(url: url, inputFormat: made.0)

        sink.setPaused(true)
        sink.consume(made.1)
        sink.setPaused(false)
        sink.consume(made.1)
        sink.close()
        let afterClose = sink.recordedFrames

        sink.consume(made.1)
        sink.close()

        #expect(afterClose > 0)
        #expect(afterClose <= 1_600)
        #expect(sink.recordedFrames == afterClose)
        let fileLength = try AVAudioFile(forReading: url).length
        #expect(fileLength == afterClose)
    }
}

// MARK: - WAV başlığı onarımı

@Suite("Yarım kalan WAV başlığı onarımı")
struct KayitWAVOnarimTests {

    @Test("Yalın başlıkta data yığını 44. baytta bulunuyor")
    func layoutOfPlainHeader() throws {
        let layout = try #require(WAVHeaderRepair.layout(ofHeader: KayitWAV.header(riffSize: 0, dataSize: 0)))
        #expect(layout.dataSizeOffset == 40)
        #expect(layout.dataStart == 44)
        #expect(layout.byteRate == 32_000)
        #expect(layout.blockAlign == 2)
    }

    @Test("Dolgu yığını atlanıyor; sabit 44 bayt varsayılmıyor")
    func layoutSkipsFillerChunk() throws {
        let bytes = KayitWAV.header(riffSize: 0, dataSize: 0, fillerBytes: 12)
        let layout = try #require(WAVHeaderRepair.layout(ofHeader: bytes))
        // 44 + FLLR başlığı (8) + gövdesi (12)
        #expect(layout.dataStart == 64)
        #expect(layout.dataSizeOffset == 60)
    }

    @Test("WAV olmayan bayt dizisi reddediliyor")
    func layoutRejectsNonWAV() {
        #expect(WAVHeaderRepair.layout(ofHeader: Array("merhaba dünya, bu bir WAV değil".utf8)) == nil)
        #expect(WAVHeaderRepair.layout(ofHeader: []) == nil)
    }

    @Test("Boyutlar dosya uzunluğundan hesaplanıyor, yarım çerçeve atılıyor")
    func sizesDropTrailingHalfFrame() throws {
        let layout = try #require(WAVHeaderRepair.layout(ofHeader: KayitWAV.header(riffSize: 0, dataSize: 0)))
        // 1 sn ses (32 000 bayt) + süreç örneğin ortasında ölmüş: 1 artık bayt.
        let sizes = try #require(WAVHeaderRepair.sizes(fileLength: 44 + 32_001, layout: layout))
        #expect(sizes.data == 32_000)
        #expect(sizes.riff == 32_036)
        #expect(sizes.durationSeconds == 1.0)
    }

    @Test("Sıfır boyutlu başlık yerinde onarılıyor; doğru başlığa dokunulmuyor")
    func repairRewritesZeroedHeaderOnce() throws {
        let directory = try KayitWAV.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("yarim.wav")

        // 2 sn ses, başlık "0 bayt" diyor (kapanmadan ölen süreç).
        let audio = [UInt8](repeating: 7, count: 64_000)
        try Data(KayitWAV.header(riffSize: 0, dataSize: 0) + audio).write(to: url)

        let seconds = WAVHeaderRepair.repair(fileAt: url)
        #expect(seconds == 2.0)

        let repairedData = try Data(contentsOf: url)
        let repaired = [UInt8](repairedData)
        #expect(repaired.count == 44 + 64_000)
        #expect(KayitWAV.read32(repaired, at: 4) == 36 + 64_000)
        #expect(KayitWAV.read32(repaired, at: 40) == 64_000)
        // Örneklere dokunulmadı.
        #expect(Array(repaired[44...]) == audio)

        // İkinci onarım hiçbir şey değiştirmemeli.
        #expect(WAVHeaderRepair.repair(fileAt: url) == 2.0)
        let secondPass = try Data(contentsOf: url)
        #expect([UInt8](secondPass) == repaired)
    }
}

// MARK: - Yarım kalan kayıt

@Suite("Kayıt sırasında ölen oturumun dosyası")
struct KayitKurtarmaTests {

    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = "aura.kayit.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    @Test("Yeni kayıt, önceki oturumun adını ezmeden kenara alıyor")
    func newRecordingStashesPreviousName() {
        // Eskiden yeni kaydın işareti eskinin üzerine yazılıyor ve önceki
        // oturumun dosyası bir sonraki temizlikte yetim diye siliniyordu.
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("eski.wav", forKey: AuraSharedContract.activeRecordingKey)
        AudioRecorderService.stashInterruptedRecording(replacingWith: "yeni.wav", defaults: defaults)
        defaults.set("yeni.wav", forKey: AuraSharedContract.activeRecordingKey)

        let names = AudioRecorderService.interruptedRecordingFileNames(defaults: defaults)
        #expect(names.contains("eski.wav"))
        #expect(names.contains("yeni.wav"))

        // Aynı adla ikinci başlatma listeyi büyütmemeli.
        AudioRecorderService.stashInterruptedRecording(replacingWith: "yeni.wav", defaults: defaults)
        #expect(AudioRecorderService.interruptedRecordingFileNames(defaults: defaults).count == 2)
    }

    @Test("Yarım dosya onarılıp süresiyle bulunuyor; işaret ancak unutulunca kalkıyor")
    func recoversInterruptedFile() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = try KayitWAV.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let name = "rec_yarim.wav"
        let audio = [UInt8](repeating: 1, count: 3 * 32_000)
        try Data(KayitWAV.header(riffSize: 0, dataSize: 0) + audio)
            .write(to: directory.appendingPathComponent(name))
        defaults.set(name, forKey: AuraSharedContract.activeRecordingKey)

        let found = AudioRecorderService.recoverInterruptedRecordings(defaults: defaults, directory: directory)
        #expect(found == [InterruptedRecording(fileName: name, durationSeconds: 3.0)])

        // Not yazılmadan işaret kalkmamalı: arada süreç ölürse bir sonraki
        // açılış aynı dosyayı yine bulmalı.
        #expect(AudioRecorderService.recoverInterruptedRecordings(defaults: defaults, directory: directory).count == 1)

        AudioRecorderService.forgetInterruptedRecording(named: name, defaults: defaults)
        #expect(AudioRecorderService.interruptedRecordingFileNames(defaults: defaults).isEmpty)
        #expect(defaults.string(forKey: AuraSharedContract.activeRecordingKey) == nil)
        // Dosyanın kendisine dokunulmadı.
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path))
    }

    @Test("Dosyası olmayan işaret ve sessiz kalıntı temizleniyor")
    func staleMarksAreCleared() throws {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = try KayitWAV.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Kayıt başlar başlamaz ölen oturum: yarım saniyelik ses.
        let tiny = "rec_kisa.wav"
        try Data(KayitWAV.header(riffSize: 0, dataSize: 0) + [UInt8](repeating: 0, count: 16_000))
            .write(to: directory.appendingPathComponent(tiny))

        defaults.set([tiny, "rec_yok.wav"], forKey: AudioRecorderService.interruptedRecordingsKey)

        let found = AudioRecorderService.recoverInterruptedRecordings(defaults: defaults, directory: directory)

        #expect(found.isEmpty)
        #expect(AudioRecorderService.interruptedRecordingFileNames(defaults: defaults).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(tiny).path))
    }

    // MARK: Notu yazılamamış kayıt

    @Test("Notu yazılamayan kayıt modu ve şablonuyla işaretleniyor, korunuyor ve bulunuyor")
    func unsavedRecordingCarriesModeAndTemplate() throws {
        // Eskiden bu dosya "aktif kayıt" diye yeniden işaretleniyor ve açılış
        // onu çökmüş kayıt sanıp zorla cihaz içi moda çeviriyordu; bulut
        // modundaki bir kayıt Zero-Cloud rozetiyle görünüyordu.
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = try KayitWAV.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Düzgün kapanmış dosya: başlık alanları doğru, 2 saniye ses.
        let name = "rec_yazilamadi.wav"
        let audio = [UInt8](repeating: 2, count: 2 * 32_000)
        try Data(KayitWAV.header(riffSize: 36 + 64_000, dataSize: 64_000) + audio)
            .write(to: directory.appendingPathComponent(name))

        let createdAt = Date(timeIntervalSince1970: 1_800_000_000)
        let note = NoteSummary(
            title: "Müşteri görüşmesi",
            createdAt: createdAt,
            durationSeconds: 2,
            mode: .onlineCloudFast,
            template: .meetingNotes,
            summaryMarkdown: "",
            rawTranscript: "",
            audioFileName: name,
            sourceTrigger: .calendar,
            processingState: .processing
        )
        let info = try #require(UnsavedRecordingNote(note: note))
        AudioRecorderService.markUnsavedRecording(info, defaults: defaults)

        // Kayıt mod/şablon/başlığı olduğu gibi taşıyor.
        let stored = AudioRecorderService.unsavedRecordingNote(named: name, defaults: defaults)
        #expect(stored == UnsavedRecordingNote(
            fileName: "rec_yazilamadi.wav",
            title: "Müşteri görüşmesi",
            createdAt: createdAt,
            mode: .onlineCloudFast,
            template: .meetingNotes,
            sourceTrigger: .calendar
        ))

        // Aktif kayıt işaretine DOKUNULMADI (eski yol onu eziyordu).
        #expect(defaults.string(forKey: AuraSharedContract.activeRecordingKey) == nil)
        // Yetim temizliğinin okuduğu liste dosyayı içeriyor...
        #expect(AudioRecorderService.interruptedRecordingFileNames(defaults: defaults) == [name])
        // ...ve açılış kurtarması onu süresiyle buluyor.
        let found = AudioRecorderService.recoverInterruptedRecordings(defaults: defaults, directory: directory)
        #expect(found == [InterruptedRecording(fileName: name, durationSeconds: 2.0)])

        // Not yazılınca açılışın çağırdığı unutma, kaydı da kaldırıyor.
        AudioRecorderService.forgetInterruptedRecording(named: name, defaults: defaults)
        #expect(AudioRecorderService.unsavedRecordingNote(named: name, defaults: defaults) == nil)
        #expect(AudioRecorderService.interruptedRecordingFileNames(defaults: defaults).isEmpty)
        #expect(defaults.object(forKey: AudioRecorderService.unsavedNotesKey) == nil)
    }

    @Test("Sesi olmayan not için işaret kurulmuyor")
    func unsavedRecordingNeedsAudio() {
        let note = NoteSummary(
            title: "Sessiz",
            durationSeconds: 5,
            mode: .offlineZeroCloud,
            template: .quickNotes,
            summaryMarkdown: "",
            rawTranscript: ""
        )
        #expect(UnsavedRecordingNote(note: note) == nil)
    }

    @Test("Çözülemeyen kayıt dosyayı korumasız bırakmıyor")
    func undecodableUnsavedRecordingStillProtectsFile() {
        // Bir kaydın mod bilgisi okunamasa bile dosya adı korunan listede
        // kalmalı; yoksa 24 saat sonra yetim diye silinirdi.
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let good = UnsavedRecordingNote(
            fileName: "rec_iyi.wav",
            title: "İyi",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            mode: .offlineZeroCloud,
            template: .quickNotes,
            sourceTrigger: .manual
        )
        AudioRecorderService.markUnsavedRecording(good, defaults: defaults)
        var stored = defaults.dictionary(forKey: AudioRecorderService.unsavedNotesKey) as? [String: Data] ?? [:]
        stored["rec_bozuk.wav"] = Data("{\"mode\":\"gelecekMod\"}".utf8)
        defaults.set(stored, forKey: AudioRecorderService.unsavedNotesKey)

        #expect(AudioRecorderService.unsavedRecordingNote(named: "rec_bozuk.wav", defaults: defaults) == nil)
        #expect(AudioRecorderService.unsavedRecordingNote(named: "rec_iyi.wav", defaults: defaults) == good)
        #expect(Set(AudioRecorderService.interruptedRecordingFileNames(defaults: defaults))
                == ["rec_iyi.wav", "rec_bozuk.wav"])
    }

    @Test("Aynı dosya için ikinci işaret öncekinin yerine geçiyor; liste sınırlı")
    func unsavedRecordingsAreReplacedAndBounded() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        func info(_ index: Int, mode: ProcessingMode = .offlineZeroCloud) -> UnsavedRecordingNote {
            UnsavedRecordingNote(
                fileName: "rec_\(index).wav",
                title: "Kayıt \(index)",
                createdAt: base.addingTimeInterval(Double(index)),
                mode: mode,
                template: .quickNotes,
                sourceTrigger: .manual
            )
        }

        AudioRecorderService.markUnsavedRecording(info(0), defaults: defaults)
        AudioRecorderService.markUnsavedRecording(info(0, mode: .onlineCloudFast), defaults: defaults)
        #expect(AudioRecorderService.unsavedRecordingNote(named: "rec_0.wav", defaults: defaults)?.mode == .onlineCloudFast)
        #expect(AudioRecorderService.interruptedRecordingFileNames(defaults: defaults) == ["rec_0.wav"])

        // Sınır 16: 17. işaret EN ESKİ kaydı (rec_0) düşürüyor.
        for index in 1...16 {
            AudioRecorderService.markUnsavedRecording(info(index), defaults: defaults)
        }
        let names = AudioRecorderService.interruptedRecordingFileNames(defaults: defaults)
        #expect(names.count == 16)
        #expect(!names.contains("rec_0.wav"))
        #expect(names.contains("rec_16.wav"))
    }
}
