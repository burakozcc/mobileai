//
//  CihazIciTests.swift
//  AuraVoiceTests
//
//  Cihaz içi motorun gerçek modele dokunan adaptörlerindeki SAF kararlar.
//
//  WhisperKit, SpeakerKit ve llama.cpp CI'da hiç çalışmıyor; bu yüzden her
//  adaptörün kusura yol açmış kararı modelsiz sınanabilen küçük bir
//  fonksiyona çıkarıldı ve burada sabitleniyor. Hepsi model, ağ ve mikrofon
//  OLMADAN koşuyor; dosya sistemine dokunanlar geçici kök kullanıyor.
//

import Testing
import Foundation
@testable import AuraVoice

// MARK: - llama istem dilimleri

@Suite("Cihaz içi: llama istem dilimleri")
struct CihazIciLlamaBatchTests {

    @Test("512'yi aşan istem n_batch boyunda dilimleniyor")
    func longPromptIsSliced() {
        // Tek llama_decode çağrısına n_batch'ten fazla jeton vermek llama.cpp'de
        // hata değil GGML_ASSERT: süreç ölüyor.
        let ranges = LlamaTextGenerator.batchRanges(count: 1_300, batchSize: 512)
        #expect(ranges == [0..<512, 512..<1_024, 1_024..<1_300])
    }

    @Test("Tam katta son dilim boş kalmıyor")
    func exactMultipleHasNoEmptyTail() {
        #expect(LlamaTextGenerator.batchRanges(count: 1_024, batchSize: 512) == [0..<512, 512..<1_024])
    }

    @Test("Kısa istem tek dilim")
    func shortPromptIsOneSlice() {
        #expect(LlamaTextGenerator.batchRanges(count: 40, batchSize: 512) == [0..<40])
    }

    @Test("Boş istem ya da geçersiz boy dilim üretmiyor")
    func degenerateInputs() {
        #expect(LlamaTextGenerator.batchRanges(count: 0, batchSize: 512).isEmpty)
        #expect(LlamaTextGenerator.batchRanges(count: 10, batchSize: 0).isEmpty)
    }

    @Test("Varsayılan yapılandırmada dilim n_batch'i aşmıyor")
    func defaultConfigurationRespectsBatch() {
        let batch = Int(LlamaTextGenerator.Configuration().batchTokens)
        let ranges = LlamaTextGenerator.batchRanges(count: 3_500, batchSize: batch)
        #expect(ranges.allSatisfy { $0.count <= 512 })
        // Hiçbir jeton atlanmıyor ya da iki kez verilmiyor.
        #expect(ranges.map(\.count).reduce(0, +) == 3_500)
        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == 3_500)
    }
}

// MARK: - WhisperKit iptali

@Suite("Cihaz içi: transkripsiyon iptali")
struct CihazIciTranscriptionCancellationTests {

    @Test("CancellationError sarmalanmıyor")
    func cancellationIsNotWrapped() {
        let error = WhisperKitEngine.transcriptionFailure(from: CancellationError(), taskIsCancelled: false)
        #expect(error is CancellationError)
    }

    @Test("Görev iptal edildiyse paketin kendi hatası da iptal sayılıyor")
    func cancelledTaskWinsOverPackageError() {
        let error = WhisperKitEngine.transcriptionFailure(from: URLError(.cancelled), taskIsCancelled: true)
        #expect(error is CancellationError)
    }

    @Test("Gerçek hata engineFailure olarak kalıyor")
    func realFailureIsWrapped() {
        let error = WhisperKitEngine.transcriptionFailure(from: URLError(.cannotOpenFile), taskIsCancelled: false)
        #expect(!(error is CancellationError))
        if case .engineFailure? = error as? AuraError {
            // Beklenen.
        } else {
            Issue.record("engineFailure bekleniyordu: \(error)")
        }
    }
}

// MARK: - Arka plan indirme görev kimliği

@Suite("Cihaz içi: indirme görevi sahipliği")
struct CihazIciDownloadOwnershipTests {

    @Test("İzlenen görevin olayı işleniyor")
    func currentTask() {
        #expect(NeuralModelDownloader.ownership(of: 7, current: 7, cancelled: []) == .current)
    }

    @Test("İptal edilen görevin geç olayı yeni indirmeye yazılmıyor")
    func cancelledTaskIsIgnored() {
        // cancel() → start() → eski görevin "iptal edildi" hatası: yeni görev 8.
        #expect(NeuralModelDownloader.ownership(of: 7, current: 8, cancelled: [7]) == .cancelled)
    }

    @Test("Önceki süreçten kalan görev yabancı sayılıyor")
    func foreignTaskFromPreviousProcess() {
        // Uygulama öldürülüp açıldığında izlenen görev yok; sistemin
        // sürdürdüğü indirme yine kurulmalı.
        #expect(NeuralModelDownloader.ownership(of: 3, current: nil, cancelled: []) == .foreign)
    }
}

// MARK: - Bellek kapısı indirmede

@Suite("Cihaz içi: nöral model bellek kapısı")
struct CihazIciNeuralMemoryGateTests {

    private let fourGigabytes: UInt64 = 4 * 1024 * 1024 * 1024
    private let eightGigabytes: UInt64 = 8 * 1024 * 1024 * 1024

    @Test("6 GB altında cihaz desteklenmiyor sayılıyor")
    func lowMemoryIsUnsupported() {
        #expect(!NeuralModelInstaller(physicalMemoryBytes: fourGigabytes).isSupportedOnThisDevice)
        #expect(NeuralModelInstaller(physicalMemoryBytes: eightGigabytes).isSupportedOnThisDevice)
    }

    @Test("Düşük bellekte kurulum indirmeye başlamadan reddediliyor")
    func lowMemoryInstallIsRejected() async throws {
        // CI'da model yok; varsa kurulum zaten erken döner ve sınanacak bir
        // şey kalmaz.
        try #require(!OfflineModelManager.isNeuralSummarizerReady())

        let installer = NeuralModelInstaller(physicalMemoryBytes: fourGigabytes)
        await #expect(throws: AuraError.self) {
            try await installer.install()
        }
    }
}

// MARK: - Konuşmacı ayrıştırma yapılandırması

@Suite("Cihaz içi: ayrıştırma model kaynağı")
struct CihazIciDiarizationSourceTests {

    private let folder = URL(fileURLWithPath: "/tmp/aura-diarization", isDirectory: true)

    @Test("Kurulum indirmeye izin veriyor ve modeli hemen açıyor")
    func installAllowsDownload() {
        let source = AuraVoice.SpeakerKitDiarizer.modelSource(installing: true, folder: folder)
        let expected = AuraVoice.SpeakerKitDiarizer.ModelSource(
            downloadBase: folder.path,
            allowsDownload: true,
            loadsImmediately: true
        )
        #expect(source == expected)
    }

    @Test("İşleme ağa çıkmıyor")
    func processingNeverDownloads() {
        // "Ses cihazdan çıkmaz, uçakta çalışır" sözü kayıt sırasında sessiz
        // bir indirmeyle delinmemeli.
        let source = AuraVoice.SpeakerKitDiarizer.modelSource(installing: false, folder: folder)
        #expect(!source.allowsDownload)
        #expect(source.downloadBase == folder.path)
    }

    @Test("Varsayılan kök ayrıştırma klasörü")
    func defaultFolderIsDiarizationFolder() {
        let source = AuraVoice.SpeakerKitDiarizer.modelSource(installing: false)
        #expect(source.downloadBase == OfflineModelManager.diarizationFolder.path)
    }
}

// MARK: - Model sicili: göreli yol

@Suite("Cihaz içi: model sicili göreli yol", .serialized)
struct CihazIciRegistryPathTests {

    private let subpath = "models/argmaxinc/whisperkit-coreml/openai_whisper-base"

    /// Gerçek model dizinine dokunmamak için izole kök. Adı "Models": eski
    /// mutlak kayıtların göçü bu adı işaret olarak kullanıyor.
    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aura-registry-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func record(folderPath: String) -> OfflineModelManager.Installation {
        OfflineModelManager.Installation(
            variant: WhisperKitEngine.Variant.base.rawValue,
            folderPath: folderPath,
            installedAt: Date(timeIntervalSince1970: 1_700_000_000),
            sizeBytes: 1
        )
    }

    @Test("Kök altındaki mutlak yol göreliye çevriliyor")
    func absoluteUnderRootBecomesRelative() {
        let root = URL(fileURLWithPath: "/a/b/Models", isDirectory: true)
        #expect(OfflineModelManager.relativeFolderPath("/a/b/Models/\(subpath)", in: root) == subpath)
    }

    @Test("Göreli yol olduğu gibi kalıyor")
    func relativeStaysRelative() {
        let root = URL(fileURLWithPath: "/a/b/Models", isDirectory: true)
        #expect(OfflineModelManager.relativeFolderPath(subpath, in: root) == subpath)
    }

    @Test("Eski kapsayıcının mutlak yolu yeni köke taşınıyor")
    func legacyContainerPathIsMigrated() {
        // Uygulama güncellemesinde kapsayıcı UUID'si değişti; kuyruk aynı.
        let root = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/YENI/Library/Application Support/Models", isDirectory: true)
        let legacy = "/var/mobile/Containers/Data/Application/ESKI/Library/Application Support/Models/\(subpath)"
        #expect(OfflineModelManager.relativeFolderPath(legacy, in: root) == subpath)
    }

    @Test("Kapsayıcı yolu değişse de kurulu model bulunuyor")
    func installationSurvivesContainerMove() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        let folder = root.appendingPathComponent(subpath, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // Sicilde ESKİ kapsayıcının mutlak yolu duruyor.
        let legacy = "/var/mobile/Containers/Data/Application/ESKI/Library/Application Support/Models/\(subpath)"
        try OfflineModelManager.writeRegistry([record(folderPath: legacy)], in: root)

        let installations = OfflineModelManager.installations(in: root)
        #expect(installations.count == 1)
        #expect(installations.first?.folderPath == subpath)
        #expect(OfflineModelManager.installedFolder(variant: .base, in: root)?.path == folder.path)
        #expect(OfflineModelManager.isOfflineReady(in: root))
        #expect(OfflineModelManager.activeVariant(in: root) == .base)
    }

    @Test("Klasörü silinmiş kayıt kurulu sayılmıyor")
    func missingFolderIsNotInstalled() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        try OfflineModelManager.writeRegistry([record(folderPath: subpath)], in: root)

        #expect(OfflineModelManager.installations(in: root).isEmpty)
        #expect(!OfflineModelManager.isOfflineReady(in: root))
        #expect(OfflineModelManager.activeVariant(in: root) == nil)
    }
}

// MARK: - Disk kullanımı

@Suite("Cihaz içi: disk kullanımı", .serialized)
struct CihazIciDiskUsageTests {

    @Test("Yarım indirmeler (.cache) toplamda görünüyor")
    func incompleteDownloadsAreCounted() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aura-disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let artifacts = OfflineModelManager.speechArtifacts(for: .base, in: root)
        let installed = artifacts[0]
        let incomplete = artifacts[1]
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 1_000).write(to: installed.appendingPathComponent("model.bin"))
        try Data(repeating: 0x41, count: 4_096).write(to: incomplete.appendingPathComponent("parca.incomplete"))

        let total = OfflineModelManager.speechDiskUsageBytes(in: root)
        let visibleOnly = OfflineModelManager.directorySize(at: OfflineModelManager.speechRepositoryRoot(in: root))

        // Eskiden gezinti gizli dosyaları atlıyordu: `.cache` altındaki
        // 4.096 bayt Ayarlar'daki toplama hiç girmiyordu.
        #expect(total >= 5_096)
        #expect(total - visibleOnly >= 4_096)
        // Kurulu ağırlık sorusu (ayrıştırma eşiği vb.) yarım dosyaları saymıyor.
        #expect(visibleOnly >= 1_000)
        #expect(visibleOnly < 4_096)
    }
}
