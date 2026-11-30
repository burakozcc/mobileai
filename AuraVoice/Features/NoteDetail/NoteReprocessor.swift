//
//  NoteReprocessor.swift
//  AuraVoice
//
//  İşlenememiş bir notu, kayıt ekranı kapandıktan SONRA yeniden işler.
//
//  NEDEN VAR: uygulama dört ayrı yerde "ses duruyor, tekrar deneyebilirsin"
//  diyordu ama yeniden işleme yalnızca kayıt ekranının hata panelinde vardı ve
//  o ekran yalnızca yeni bir kayıtla açılıyor. Çökme sonrası kurtarılan ya da
//  "notu sakla ve kapat" ile bırakılan her `.failed` not kalıcı bir çıkmazdı:
//  sesi diskte duruyor, ona ulaşan hiçbir yol kalmıyordu.
//
//  Dakika kapısı, motor seçimi ve faturalama burada YENİDEN yazılmıyor; iş
//  `ProcessingRouter`a veriliyor. İkinci bir giriş yolu ikinci bir kural
//  kopyası demek olurdu.
//

import Foundation
import Observation

public struct NoteReprocessor: Sendable {

    public enum Outcome: Sendable, Equatable {
        /// Not `.ready` olarak yazıldı.
        case completed(NoteSummary)
        /// İşleme başarısız; not yeni sebebiyle `.failed` olarak yazıldı.
        case failed(NoteSummary)
        /// Notun ses dosyası yok — yeniden işlenecek bir şey kalmamış.
        case audioMissing
        /// Not bu arada silinmiş. Hiçbir şey yazılmadı (silinen not dirilmez).
        case noteMissing
        /// Not şu anda başka bir yerde (kayıt ekranında) işleniyor. Hiçbir
        /// şey yapılmadı: ikinci işleme aynı kaydı iki kez faturalardı.
        case busy
        /// Motor sonucu üretti ama veritabanına yazılamadı.
        case persistenceFailed(String)
    }

    /// İşlemeyi yapan kapanış. Üretimde `ProcessingRouter.execute`; testte
    /// model, ağ ve mikrofon olmadan sahte bir sonuç.
    public typealias Execute = @Sendable (ProcessingRequest, ProcessingProgress?) async throws -> ProcessingResult

    private let repository: any NoteRepository
    private let audioURL: @Sendable (String) -> URL
    private let execute: Execute

    public init(
        repository: any NoteRepository = DatabaseManager.shared,
        audioURL: @escaping @Sendable (String) -> URL = { DatabaseManager.audioURL(for: $0) },
        execute: @escaping Execute
    ) {
        self.repository = repository
        self.audioURL = audioURL
        self.execute = execute
    }

    /// Gerçek yönlendiriciye bağlı işleyici.
    ///
    /// Yönlendirici (ve onunla birlikte motorlar) yalnızca kullanıcı gerçekten
    /// "yeniden işle" dediğinde kurulsun diye bu bir fabrika; çağıran onu not
    /// detayı her açıldığında değil, düğmeye basıldığında çağırıyor.
    public static func makeDefault(
        repository: any NoteRepository = DatabaseManager.shared
    ) -> NoteReprocessor {
        let router = ProcessingRouter()
        return NoteReprocessor(
            repository: repository,
            execute: { request, progress in
                try await router.execute(request: request, progress: progress)
            }
        )
    }

    /// Notun sesi diskte duruyor mu.
    public func hasAudio(for note: NoteSummary) -> Bool {
        guard let fileName = note.audioFileName else { return false }
        return FileManager.default.fileExists(atPath: audioURL(fileName).path)
    }

    /// Notu yeniden işler ve sonucu depoya yazar.
    ///
    /// - Parameters:
    ///   - stale: Çağıranın elindeki kopya. Yalnızca kimliği için kullanılır;
    ///     işlenen ve üzerine yazılan şey deponun GÜNCEL notudur.
    ///   - mode: İstenen mod; verilmezse notun kendi modu. Notun `mode` alanı
    ///     DEĞİŞTİRİLMEZ: bulut modunda alınmış bir kayıt sonradan cihazda
    ///     işlense bile daha önceki denemede sesin buluta gidip gitmediğini
    ///     bilmiyoruz ve "Zero-Cloud" rozeti kanıtlayamayacağımız bir söz olurdu.
    public func reprocess(
        _ stale: NoteSummary,
        mode: ProcessingMode? = nil,
        progress: ProcessingProgress? = nil
    ) async -> Outcome {

        let current: NoteSummary
        do {
            guard let fresh = try await repository.note(id: stale.id) else { return .noteMissing }
            current = fresh
        } catch {
            return .persistenceFailed(error.localizedDescription)
        }

        // Yalnızca BAŞARISIZ not yeniden işlenir. Hazır notu bir daha işlemek
        // (bayat bir ekrandan gelen ikinci dokunuş) aynı kaydı iki kez
        // faturalardı. `.processing` not ise bu oturumda bir yerde işleniyor
        // demek: açılıştaki kurtarma önceki oturumdan kalanları zaten
        // `.failed` yapıyor.
        switch current.processingState {
        case .ready:
            return .completed(current)
        case .processing:
            return .busy
        case .failed:
            break
        }

        guard let fileName = current.audioFileName else { return .audioMissing }
        let fileURL = audioURL(fileName)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .audioMissing }

        // Listede "İşleniyor" görünsün. Uygulama bu sırada ölürse açılıştaki
        // kurtarma (`recoverInterruptedProcessing`) notu yine `.failed` yapar;
        // yani bu ara durum kalıcı bir çıkmaz üretemez.
        var pending = current
        pending.processingState = .processing
        pending.failureReason = nil
        _ = try? await repository.insert(pending)

        let output: ProcessingResult
        do {
            output = try await execute(
                ProcessingRequest(
                    audioFileURL: fileURL,
                    durationSeconds: current.durationSeconds,
                    mode: mode ?? current.mode,
                    summaryTemplate: current.template
                ),
                progress
            )
        } catch {
            return await recordFailure(error, noteID: current.id, fallback: current)
        }

        // Motor hatası ile yazma hatası AYRI ele alınıyor: bu noktada dakika
        // düşülmüş durumda. Yazma hatasını "işleme başarısız" diye gösterseydik
        // kullanıcı aynı kayıt için bir kez daha dakika harcardı.
        do {
            // İşleme dakikalar sürebilir; not bu arada silinmiş olabilir.
            guard var updated = try await repository.note(id: current.id) else { return .noteMissing }
            updated.summaryMarkdown = output.summaryMarkdown
            updated.rawTranscript = output.rawTranscript
            updated.detectedLanguage = output.detectedLanguage
            updated.processingState = .ready
            updated.failureReason = nil
            try await repository.insert(updated)
            if !output.segments.isEmpty {
                try await repository.replaceSegments(output.segments, forNote: updated.id)
            }
            return .completed(updated)
        } catch {
            return .persistenceFailed(error.localizedDescription)
        }
    }

    private func recordFailure(
        _ error: any Error,
        noteID: UUID,
        fallback: NoteSummary
    ) async -> Outcome {
        // İptal kullanıcının kendi kararı; hata gibi sunulmamalı. Motorların
        // bir kısmı iptali kendi hata tipine sardığı için görevin iptal
        // bayrağına da bakılıyor.
        let wasCancelled = error is CancellationError || Task.isCancelled
        let reason = wasCancelled
            ? String(localized: "Yeniden işleme durduruldu. Ses duruyor; istediğin zaman tekrar deneyebilirsin.")
            : error.localizedDescription

        let latest: NoteSummary?
        do {
            latest = try await repository.note(id: noteID)
        } catch {
            latest = fallback
        }
        guard var failed = latest else { return .noteMissing }

        failed.processingState = .failed
        failed.failureReason = reason
        _ = try? await repository.insert(failed)
        return .failed(failed)
    }
}

// MARK: - Süren işlemeler

/// Süren yeniden işlemelerin tek sahibi.
///
/// İşleme dakikalar sürebiliyor ve kullanıcı o sırada not detayından çıkıp
/// geri gelebiliyor. İşi ekranın görünüm modeli tutsaydı iki şey bozulurdu:
/// geri dönen ekran işlemenin sürdüğünü bilemez ve aynı notu İKİNCİ kez
/// başlatabilirdi — yani aynı kayıt için iki kez dakika düşülürdü.
@MainActor
@Observable
public final class NoteReprocessingCenter {

    public static let shared = NoteReprocessingCenter()

    public struct Activity: Equatable, Sendable {
        public var stage: ProcessingStage
        public var fraction: Double

        public init(stage: ProcessingStage, fraction: Double) {
            self.stage = stage
            self.fraction = fraction
        }
    }

    /// Not kimliği → o notun süren işlemesi.
    public private(set) var activities: [UUID: Activity] = [:]

    @ObservationIgnored private var tasks: [UUID: Task<NoteReprocessor.Outcome, Never>] = [:]

    public init() {}

    public func isActive(_ noteID: UUID) -> Bool {
        tasks[noteID] != nil
    }

    /// Notu yeniden işler; aynı not için süren bir iş varsa YENİSİNİ AÇMAZ,
    /// onun sonucunu bekler.
    public func run(
        _ note: NoteSummary,
        mode: ProcessingMode? = nil,
        using reprocessor: NoteReprocessor
    ) async -> NoteReprocessor.Outcome {
        let noteID = note.id
        if let running = tasks[noteID] {
            return await running.value
        }

        activities[noteID] = Activity(stage: .transcribing, fraction: 0)

        // `await`ten ÖNCE kaydediliyor: aradaki tek askı noktası aşağıdaki
        // `task.value`, dolayısıyla ikinci bir çağrı her zaman süren işi görür.
        let center = self
        let progress: ProcessingProgress = { stage, fraction in
            center.report(stage, fraction, for: noteID)
        }
        let task: Task<NoteReprocessor.Outcome, Never> = Task {
            await reprocessor.reprocess(note, mode: mode, progress: progress)
        }
        tasks[noteID] = task

        let outcome = await task.value
        tasks[noteID] = nil
        activities[noteID] = nil
        return outcome
    }

    /// Süren işi durdurur. Not `.failed` olarak kalır ve yeniden denenebilir.
    public func cancel(_ noteID: UUID) {
        tasks[noteID]?.cancel()
    }

    /// Bu not için süren iş bitene kadar bekler (yoksa hemen döner).
    public func waitUntilFinished(_ noteID: UUID) async {
        guard let running = tasks[noteID] else { return }
        _ = await running.value
    }

    /// Motor ilerlemeyi `@Sendable` bir kapanıştan, herhangi bir iş
    /// parçacığından bildiriyor; durum ise ana aktörde yaşıyor.
    public nonisolated func report(_ stage: ProcessingStage, _ fraction: Double, for noteID: UUID) {
        Task { @MainActor in
            // İş bittikten sonra gelen geç bir bildirim kaydı diriltmesin.
            guard self.activities[noteID] != nil else { return }
            self.activities[noteID] = Activity(stage: stage, fraction: max(0, min(1, fraction)))
        }
    }
}
