//
//  RecordingSessionModel.swift
//  AuraVoice
//
//  Kayıt ekranının akışı: başlat → (duraklat/devam) → durdur → notu yaz →
//  işle → kapat / tekrar dene / sil.
//
//  NEDEN GÖRÜNÜMDEN AYRI: Bu mantık eskiden `RecordingView` struct'ının
//  içindeydi ve tek satırı sınanmıyordu. Üç gerçek kusur tam oradan çıktı:
//
//   • Durdurma yeniden girişe açıktı. Faz ancak işleme başlarken değişiyordu;
//     arada bir veritabanı yazması ve iki görev sıçraması vardı. Kota dolunca
//     gelen otomatik durdurma (ya da düğmeye çift dokunuş) ikinci kez
//     giriyor, "kayıt yok" dalına düşüp ekranı işleme sürerken kapatıyordu.
//   • "Kaydı sil ve çık", o sırada başlamış işlemeyi iptal etmiyordu: iş
//     bitince dakika düşülüyor ve silinen not sesi olmadan geri geliyordu.
//   • Kayıt hiç başlamadığında (mikrofon izni yok) ekran "kayıt notlarına
//     kaydedildi" diyordu, çünkü tek bir `.failed` fazı iki ayrı durumu
//     taşıyordu.
//
//  Model mikrofona, motora ve diske doğrudan dokunmuyor: kaydı durdurmak
//  çağıranın verdiği kapanış, işleme enjekte edilen `Processor`. Böylece akış
//  simülatörde model/ağ/mikrofon olmadan sınanabiliyor.
//

import Foundation
import Observation

// MARK: - Faz

/// Kaydın neden hiç başlayamadığı.
public enum RecordingStartFailure: Equatable, Sendable {
    /// Mikrofon izni yok — çözümü Ayarlar'da.
    case microphoneDenied
    /// Ses motoru/oturumu kurulamadı; ayrıntı kullanıcıya gösterilecek metin.
    case engine(String)

    public init(error: any Error) {
        if let aura = error as? AuraError, case .microphonePermissionDenied = aura {
            self = .microphoneDenied
        } else {
            self = .engine(error.localizedDescription)
        }
    }

    /// Kullanıcıya gösterilecek açıklama.
    public var message: String {
        switch self {
        case .microphoneDenied:
            return AuraError.microphonePermissionDenied.errorDescription
                ?? String(localized: "Mikrofon izni yok")
        case .engine(let detail):
            return detail
        }
    }
}

/// Kayıt ekranının fazı.
///
/// "Başlamadı" ile "işlenemedi" AYRI: ilkinde ne ses var ne not, ikincisinde
/// kayıt notlara yazılmış ve tekrar denenebilir. İkisini tek `.failed` ile
/// taşımak, var olmayan bir kaydın saklandığını söyletiyordu.
public enum RecordingPhase: Equatable, Sendable {
    case preparing
    case recording
    case paused
    /// Kayıt durduruldu; not yazılıyor ya da motor çalışıyor.
    case processing
    /// Kayıt hiç başlamadı.
    case couldNotStart(RecordingStartFailure)
    /// Kayıt alındı ve nota yazıldı ama işleme tamamlanamadı.
    case processingFailed(String)

    /// Mikrofon bu fazda açık (ya da duraklatılmış) mı.
    public var isCapturing: Bool {
        self == .recording || self == .paused
    }
}

// MARK: - Model

@MainActor
@Observable
public final class RecordingSessionModel {

    /// İşlemeyi yapan kapanış. Üretimde `ProcessingRouter.execute`.
    public typealias Processor = @Sendable (ProcessingRequest, ProcessingProgress?) async throws -> ProcessingResult

    /// Bundan kısa kayıt not olarak saklanmaz.
    public static let minimumDurationSeconds: Double = 1.0
    /// Not kartındaki dalga formu önizlemesinin çubuk sayısı.
    public static let previewBarCount = 24

    // MARK: Gözlenen durum

    public private(set) var phase: RecordingPhase = .preparing
    /// Motor çalışmadan önce yazılan not. Hata durumunda tekrar denemek için
    /// elde tutuluyor.
    public private(set) var pendingNote: NoteSummary?
    /// Not deposuna EN AZ BİR yazma başarılı oldu mu.
    ///
    /// Başarısızlık paneli "kayıt notlarına kaydedildi" diyebilmek için buna
    /// bakıyor. Disk dolduğunda (bu dalgada eklenen `.writeFailed` durumu)
    /// SwiftData kaydı da büyük olasılıkla düşüyor; o durumda o söz yalan olur
    /// ve dosya bir sonraki açılışta yetim sayılıp silinirdi.
    public private(set) var isNoteSaved = false
    /// Akış bitti; ekran kapanmalı. `onFinish` tam BİR kez çağrıldıktan sonra
    /// doğru olur.
    public private(set) var isClosed = false

    /// İşleme ilerlemesi (kaplamadaki yüzde ve aşama).
    public let progress = ProcessingProgressModel()

    // MARK: Bağımlılıklar

    private let intent: RecordingIntent
    private let repository: any NoteRepository
    private let onFinish: (RecordingOutcome?) -> Void

    @ObservationIgnored private var processor: Processor?
    @ObservationIgnored private var processingTask: Task<Void, Never>?
    @ObservationIgnored private var discardTask: Task<Void, Never>?
    /// Kullanıcı "sil ve çık" dedi. Bundan sonra biten hiçbir işleme notu
    /// yazamaz, ekranı sonuçla kapatamaz.
    @ObservationIgnored private var isDiscarded = false

    /// - Parameter processor: Verilmezse ilk işlemede gerçek yönlendirici
    ///   kurulur. Burada kurulmuyor: SwiftUI görünüm struct'ını her yeniden
    ///   kurduğunda bu init de koşuyor ve her seferinde yeni bir motor aktörü
    ///   üretmek, kayıt boyunca boşa Core ML yükleme hazırlığı demekti.
    public init(
        intent: RecordingIntent,
        repository: any NoteRepository,
        processor: Processor? = nil,
        onFinish: @escaping (RecordingOutcome?) -> Void
    ) {
        self.intent = intent
        self.repository = repository
        self.processor = processor
        self.onFinish = onFinish
    }

    // MARK: Başlatma

    /// Mikrofon açıldı.
    public func recordingStarted() {
        guard phase == .preparing else { return }
        phase = .recording
    }

    /// Kayıt başlayamadı. Not YOK; ekran bunu "işlenemedi" gibi sunmamalı.
    public func startFailed(_ failure: RecordingStartFailure) {
        guard phase == .preparing else { return }
        phase = .couldNotStart(failure)
    }

    // MARK: Duraklat / devam

    /// Kayıt servisinin duraklama durumunu faza yansıtır.
    ///
    /// Yalnızca canlı fazlarda etkili: durdurma da servis tarafında
    /// "duraklatılmadı" yayınlıyor ve onu "devam etti" sanmak, işleme
    /// başlarken ekranı kısa süre "KAYDEDİLİYOR"a çevirirdi.
    public func syncPaused(_ paused: Bool) {
        if paused, phase == .recording { phase = .paused }
        if !paused, phase == .paused { phase = .recording }
    }

    // MARK: Durdurma

    /// Kaydı durdurur, notu yazar ve işlemeyi başlatır.
    ///
    /// EŞZAMANLI: faz, ilk askı noktasından önce değişiyor. İkinci bir çağrı
    /// (çift dokunuş, kota gözlemcisinin durdurmanın kendi yayınıyla yeniden
    /// tetiklenmesi) baştaki kapıdan geçemiyor.
    ///
    /// - Parameters:
    ///   - stopRecorder: Mikrofonu kapatıp dosyayı ve yazılan süreyi döndürür.
    ///   - waveformPreview: Kaydın tamamını temsil eden önizleme. Durdurmadan
    ///     SONRA çağrılır.
    /// - Returns: Durdurmayı bu çağrı mı başlattı.
    @discardableResult
    public func stopAndProcess(
        template: SummaryTemplate,
        title: String,
        stopRecorder: () -> (fileURL: URL?, duration: TimeInterval),
        waveformPreview: () -> [Float]
    ) -> Bool {
        guard phase.isCapturing, !isClosed, !isDiscarded else { return false }
        phase = .processing

        let result = stopRecorder()
        guard let fileURL = result.fileURL, result.duration >= Self.minimumDurationSeconds else {
            // 1 saniyeden kısa kayıtları not olarak saklamanın anlamı yok.
            if let url = result.fileURL { try? FileManager.default.removeItem(at: url) }
            close(with: nil)
            return true
        }

        // Motor çalışmadan ÖNCE notu yaz.
        //
        // Eskiden ses dosyası "kullanıcı tekrar denesin diye" korunuyordu ama
        // hiçbir NoteEntity onu referans etmediği için bir sonraki açılışta
        // prune siliyordu: uçakta işleme patlayan kullanıcı uygulamayı kapatıp
        // açtığında kaydını bulamıyordu. Artık bu noktadan sonra ne olursa
        // olsun (hata, çökme, kullanıcının uygulamayı öldürmesi) kayıt duruyor.
        let note = NoteSummary(
            title: title,
            durationSeconds: result.duration,
            mode: intent.mode,
            template: template,
            summaryMarkdown: "",
            rawTranscript: "",
            waveformPreview: waveformPreview(),
            audioFileName: fileURL.lastPathComponent,
            sourceTrigger: intent.source,
            processingState: .processing
        )
        pendingNote = note
        progress.reset()

        // Görev de eşzamanlı kuruluyor: "VAZGEÇ" not yazılırken basılsa bile
        // iptal edecek bir görev var.
        processingTask = Task { await self.persistAndProcess(note) }
        return true
    }

    private func persistAndProcess(_ note: NoteSummary) async {
        guard !isDiscarded else { return }
        await saveNote(note)

        // Silme, yazma sürerken gelmiş olabilir: o durumda silme isteği notu
        // henüz bulamadı ve bu yazma onu diriltti. Geri al.
        guard !isDiscarded else {
            _ = try? await repository.delete(id: note.id)
            return
        }
        await process(note)
    }

    // MARK: İşleme

    /// Başarısız notu yeniden işler.
    public func retry() {
        guard case .processingFailed = phase, !isClosed, !isDiscarded,
              let note = pendingNote
        else { return }

        processingTask?.cancel()
        progress.reset()
        // Faz burada da eşzamanlı değişiyor: düğmeye çift dokunuş iki işleme
        // (ve iki kota düşümü) başlatmasın.
        phase = .processing
        processingTask = Task { await self.process(note) }
    }

    /// Süren işlemeyi durdurur. Not `.failed` olarak kalır.
    public func cancelProcessing() {
        processingTask?.cancel()
    }

    /// Transkripsiyon + özetleme. "Tekrar dene" de buraya giriyor.
    private func process(_ note: NoteSummary) async {
        guard let fileName = note.audioFileName else {
            // Bu modelin yazdığı her notun sesi var; yine de buraya düşülürse
            // ekranı "işleniyor"da asılı bırakma.
            close(with: nil)
            return
        }

        phase = .processing

        // Kapanış yalnızca bu yerel referansları yakalıyor; model ana aktöre
        // bağlı ve motorun `@Sendable` ilerleme kapanışına giremez.
        let reporter = progress
        let run = resolveProcessor()

        var updated = note
        do {
            // Not yazılırken "VAZGEÇ"e basıldıysa motoru hiç başlatma.
            try Task.checkCancellation()

            let output = try await run(
                ProcessingRequest(
                    audioFileURL: DatabaseManager.audioURL(for: fileName),
                    durationSeconds: note.durationSeconds,
                    mode: note.mode,
                    summaryTemplate: note.template
                ),
                { stage, value in reporter.report(stage, value) }
            )

            // "Sil ve çık" işleme sürerken geldi: sonucu yazma, ekranı
            // sonuçla kapatma — Dashboard silinen notu geri getirirdi.
            guard !isDiscarded else { return }

            updated.summaryMarkdown = output.summaryMarkdown
            updated.rawTranscript = output.rawTranscript
            updated.detectedLanguage = output.detectedLanguage
            updated.processingState = .ready
            updated.failureReason = nil

            // Son yazma DashboardViewModel'de: `insert` upsert olduğu için
            // aynı kimlik üzerine yazıyor, ikinci bir not oluşmuyor.
            close(with: RecordingOutcome(note: updated, segments: output.segments))

        } catch {
            guard !isDiscarded else { return }

            // İptal kullanıcının kendi kararı; hata gibi sunulmamalı ama not
            // yine de tekrar denenebilir kalmalı. Motorların bir kısmı iptali
            // kendi hata tipine sardığı için görevin bayrağına da bakılıyor.
            //
            // Metin nota YAZILIYOR ve bu ekran kapandıktan sonra da
            // gösteriliyor; o yüzden "buradan tekrar dene" gibi yalnızca bu
            // ekranda doğru olan bir söz içermiyor. "İstediğin zaman" sözü not
            // detayındaki yeniden işleme kartına dayanıyor.
            let wasCancelled = error is CancellationError || Task.isCancelled
            let reason = wasCancelled
                ? String(localized: "İşleme durduruldu. Ses duruyor, istediğin zaman tekrar deneyebilirsin.")
                : error.localizedDescription

            updated.processingState = .failed
            updated.failureReason = reason
            pendingNote = updated
            await saveNote(updated)

            guard !isDiscarded else {
                _ = try? await repository.delete(id: updated.id)
                return
            }
            phase = .processingFailed(reason)
        }
    }

    /// Notu yazar; yazılamazsa ses dosyasını KORUMAYA alır.
    ///
    /// Not yoksa dosyayı hiçbir şey referans etmiyor ve `stopRecording` aktif
    /// kayıt işaretini çoktan kaldırdı: bir sonraki açılışta yetim temizliği
    /// onu silerdi. Dosya "notu yazılamadı" diye işaretleniyor; bu işaret onu
    /// temizlikten koruyor ve açılış kurtarmasının ona `.failed` bir not
    /// yazmasını sağlıyor.
    ///
    /// Eskiden dosya yeniden "aktif kayıt" işaretleniyordu ve açılış onu
    /// ÇÖKMÜŞ kayıt sanıyordu: "uygulama kayıt sürerken kapandı" gerekçesi,
    /// zorla cihaz içi mod ve hızlı not şablonu. Kayıt kesilmemişti; bulut
    /// modunda ses işlemeye gitmiş olabilirdi ve Zero-Cloud rozeti yalan
    /// olurdu. Yeni işaret notun modunu ve şablonunu taşıyor.
    private func saveNote(_ note: NoteSummary) async {
        do {
            _ = try await repository.insert(note)
            isNoteSaved = true
            // Önceki deneme işaret bırakmışsa artık gereksiz; kalsaydı dosya
            // gereğinden uzun "korunan" sayılırdı. (Kalsa da zararsız: açılış
            // dosyanın bir notu olduğunu görüp işareti kendisi temizliyor.)
            if let fileName = note.audioFileName {
                AudioRecorderService.forgetUnsavedRecording(named: fileName)
            }
        } catch {
            guard !isNoteSaved, let info = UnsavedRecordingNote(note: note) else { return }
            AudioRecorderService.markUnsavedRecording(info)
        }
    }

    private func resolveProcessor() -> Processor {
        if let processor { return processor }
        let router = ProcessingRouter()
        let made: Processor = { request, progress in
            try await router.execute(request: request, progress: progress)
        }
        processor = made
        return made
    }

    // MARK: Kapanış

    /// Kaydedilecek bir şey yokken ekranı kapatır (kayıt başlamadı ya da
    /// çağıran kaydı çoktan iptal etti).
    public func closeWithoutSaving() {
        close(with: nil)
    }

    /// Başarısız notu listede bırakıp ekranı kapatır.
    public func keepFailedNoteAndClose() {
        close(with: nil)
    }

    /// Kaydı, notunu ve sesini silip ekranı kapatır.
    ///
    /// Onay penceresi açıkken kota otomatik durdurması gelebiliyor; o durumda
    /// not yazılmış ve işleme başlamış oluyor. Süren işleme İPTAL edilmeli:
    /// edilmezse iş bitince dakika düşülür ve pencerenin "dakikan düşülmez"
    /// sözü yalan olur.
    public func discardAndClose() {
        guard !isClosed, !isDiscarded else { return }
        isDiscarded = true
        processingTask?.cancel()

        let note = pendingNote
        discardTask = Task {
            if let note {
                _ = try? await self.repository.delete(id: note.id)
                // Not henüz veritabanına inmemişse depo sesi bulup silemez;
                // "sesi kalıcı olarak silinir" sözü yine de tutulmalı.
                if let fileName = note.audioFileName {
                    try? FileManager.default.removeItem(at: DatabaseManager.audioURL(for: fileName))
                }
            }
            self.close(with: nil)
        }
    }

    /// Süren arka plan işleri (işleme, silme) bitene kadar bekler.
    ///
    /// Testler için: akışın sonucunu zamanlamaya bağlı beklemeler olmadan
    /// okuyabilmenin tek yolu.
    public func waitUntilIdle() async {
        await processingTask?.value
        await discardTask?.value
    }

    private func close(with outcome: RecordingOutcome?) {
        // Tam bir kez. Eskiden ikinci bir durdurma `onFinish(nil)` çağırıp
        // ekranı kapatıyor, iş bitince `onFinish` BİR DAHA çağrılıyor ve o
        // sırada açılmış yeni bir kayıt ekranını da kapatıyordu.
        guard !isClosed else { return }
        isClosed = true
        onFinish(outcome)
    }
}
