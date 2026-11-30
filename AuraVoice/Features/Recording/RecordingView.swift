//
//  RecordingView.swift
//  AuraVoice
//
//  Aktif kayıt ekranı — mockup düzeni: nefes alan kırmızı arka plan parıltısı,
//  büyük süre sayacı, canlı dalga formu, şablon seçici ve üç kontrol.
//
//  NOT: Mockup'ta dalga formu merkeze doğru yükselen dekoratif bir zarf
//  kullanıyor (rastgele veriyle çizildiği için). Bizde çubuklar GERÇEK ses
//  seviyesini gösteriyor ve soldan sağa akıyor; dekoratif zarfı uygulamak
//  veriyi çarpıtırdı, o yüzden yalnızca renk ve ölçü mockup'a uyarlandı.
//
//  Akışın kendisi (durdur → notu yaz → işle → kapat/tekrar dene/sil)
//  `RecordingSessionModel`de. Bu görünüm yalnızca çiziyor ve kayıt servisini
//  modele bağlıyor: akış görünümün içindeyken tek satırı sınanmıyordu ve
//  yeniden giriş yarışı tam oradan çıkmıştı.
//

import SwiftUI
import UIKit
import AVFoundation

/// Kayıt ekranının sonucu: not + zaman damgalı transkript parçaları.
public struct RecordingOutcome: Sendable {
    public let note: NoteSummary
    public let segments: [TranscriptSegment]

    public init(note: NoteSummary, segments: [TranscriptSegment]) {
        self.note = note
        self.segments = segments
    }
}

/// İşleme ilerlemesini taşıyan küçük gözlemlenebilir kutu.
///
/// Motor ilerlemeyi `@Sendable` bir kapanıştan bildiriyor. Ana aktöre bağlı
/// oturum modeli o kapanışa sokulamıyor. Bu sınıf sadece o sınırı geçmek için
/// var.
@MainActor
@Observable
public final class ProcessingProgressModel {

    public var stage: ProcessingStage = .transcribing
    public var fraction: Double = 0

    public init() {}

    public nonisolated func report(_ stage: ProcessingStage, _ fraction: Double) {
        Task { @MainActor in
            self.stage = stage
            self.fraction = max(0, min(1, fraction))
        }
    }

    public func reset() {
        stage = .transcribing
        fraction = 0
    }
}

public struct RecordingView: View {

    // MARK: Girdi

    private let intent: RecordingIntent

    public init(
        intent: RecordingIntent,
        repository: any NoteRepository = DatabaseManager.shared,
        onFinish: @escaping (RecordingOutcome?) -> Void
    ) {
        self.intent = intent
        _template = State(initialValue: intent.template)
        // Model `@State` içinde: SwiftUI struct'ı her geçersizleştirmede
        // yeniden kuruyor ama durum ilk örnekte kalıyor. Modelin kurucusu
        // bilerek ucuz (işleme motoru ilk işlemede kuruluyor).
        _session = State(initialValue: RecordingSessionModel(
            intent: intent,
            repository: repository,
            onFinish: onFinish
        ))
    }

    // MARK: Durum

    @StateObject private var recorder = AudioRecorderService()
    @State private var session: RecordingSessionModel
    @State private var template: SummaryTemplate
    @State private var allowanceSeconds: Double = 0
    @State private var showCancelConfirm = false
    @State private var isBreathing = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var phase: RecordingPhase { session.phase }
    private var accent: Color { AuraTheme.accent(for: intent.mode) }
    private var isLive: Bool { phase == .recording }

    private var remainingAllowance: Double {
        max(0, allowanceSeconds - recorder.currentDuration)
    }

    private var isAllowanceCritical: Bool {
        remainingAllowance <= 60 && allowanceSeconds > 0
    }

    // MARK: Gövde

    public var body: some View {
        ZStack {
            AuraTheme.background.ignoresSafeArea()
            ambientGlow

            VStack(spacing: 0) {
                header
                Spacer(minLength: AuraTheme.Spacing.stackMD)
                statusBlock
                durationCounter
                waveform
                Spacer(minLength: AuraTheme.Spacing.stackMD)

                // Hata fazında duraklat/durdur anlamsız; kullanıcının burada
                // ihtiyacı olan şey çıkış yolu. Eskiden bu ekranda her düğme
                // devre dışıydı ve sheet de kapatılamıyordu — kullanıcının tek
                // seçeneği uygulamayı öldürmekti, ki kaydı kaybettiren tam
                // olarak o hareketti.
                switch phase {
                case .couldNotStart(let failure):
                    startFailurePanel(failure)
                case .processingFailed(let message):
                    processingFailurePanel(message)
                default:
                    // Şerit yalnızca canlı kayıtta anlamlı: işleme fazında
                    // kaplamanın altında asılı kalıyordu.
                    if recorder.resumeDidFail, recorder.isRecording { stallBanner }
                    templateSelector
                    controls
                }
            }
            .padding(.horizontal, AuraTheme.Spacing.screenMargin)
            .padding(.bottom, AuraTheme.Spacing.stackLG)

            if case .processing = phase {
                processingOverlay.transition(.opacity)
            }
        }
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.25), value: phase)
        .task {
            await beginRecording()
            if !reduceMotion { isBreathing = true }
        }
        // Sistem kaynaklı duraklama (gelen arama, Siri, kulaklık çıkarma,
        // dolu disk) ekrana yansımalı. Eskiden `RecordingView`
        // `recorder.isPaused`'ı hiç gözlemiyordu ve motor duraklamışken ekran
        // "Kaydediliyor" yazmaya devam ediyordu.
        .onChange(of: recorder.isPaused) { _, paused in
            // Durdurma da `isPaused = false` yayınlıyor; onu "devam etti"
            // sanmak, kayıt biterken ekranı kısa süre "KAYDEDİLİYOR"a
            // çeviriyordu.
            guard recorder.isRecording else { return }
            session.syncPaused(paused)
        }
        .onChange(of: recorder.resumeDidFail) { _, failed in
            // Kesinti bitti ama motor geri gelemedi: kayıt fiilen durdu.
            if failed { session.syncPaused(true) }
        }
        .onChange(of: recorder.currentDuration) { _, duration in
            // Kota bittiği anda kaydı otomatik kapat — kullanıcı ödemediği
            // dakikayı kaydetmiş olmasın. Durdurmanın kendisi de
            // `currentDuration` yayınlıyor ve bu gözlemciyi bir kez daha
            // tetikliyor; ikinci çağrıyı modelin eşzamanlı faz kapısı eliyor.
            if allowanceSeconds > 0, duration >= allowanceSeconds, phase == .recording {
                stopAndProcess()
            }
        }
        .onChange(of: phase) { _, newPhase in
            // Onay penceresi açıkken kota otomatik durdurması gelirse pencere
            // artık var olmayan bir kaydı soruyor: "Dakikan düşülmez" sözü,
            // işleme başladıktan sonra tutulamayabilir. Kayıt bitince pencere
            // kapanıyor; silme yine de modelde süren işlemeyi iptal ediyor.
            if !newPhase.isCapturing { showCancelConfirm = false }
        }
        .onChange(of: session.isClosed) { _, closed in
            if closed { dismiss() }
        }
        .confirmationDialog(
            "Kayıt silinsin mi?",
            isPresented: $showCancelConfirm,
            titleVisibility: .visible
        ) {
            Button("Kaydı sil ve çık", role: .destructive) {
                recorder.cancelRecording()
                // İşleme başlamışsa not zaten yazıldı; model onu da, süren
                // işlemeyi de temizliyor.
                session.discardAndClose()
            }
            Button("Kayda devam et", role: .cancel) {}
        } message: {
            Text("Bu kaydın sesi ve metni kalıcı olarak silinir. Dakikan düşülmez.")
        }
    }

    // MARK: Arka plan parıltısı

    private var ambientGlow: some View {
        Circle()
            .fill((isLive ? AuraTheme.error : accent).opacity(0.10))
            .frame(width: 260, height: 260)
            .blur(radius: 90)
            .scaleEffect(isBreathing && isLive ? 1.25 : 1.0)
            .animation(
                reduceMotion ? nil : .easeInOut(duration: 3).repeatForever(autoreverses: true),
                value: isBreathing
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }

    // MARK: Üst bar

    private var header: some View {
        HStack {
            Button {
                closeTapped()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .frame(width: 38, height: 38)
            }
            .buttonStyle(.plain)
            .disabled(phase == .processing)
            .accessibilityLabel("Kapat")

            Spacer()

            HStack(spacing: 5) {
                Image(systemName: intent.mode.systemImage)
                    .font(.system(size: 11, weight: .bold))
                Text(intent.mode == .offlineZeroCloud ? "ZERO-CLOUD" : "BULUT")
                    .font(AuraFont.labelCaps)
                    .tracking(AuraFont.labelCapsTracking)
            }
            .foregroundStyle(accent)
            .padding(.horizontal, AuraTheme.Spacing.gutter)
            .padding(.vertical, 7)
            .glassSurface(cornerRadius: 20, borderColor: accent.opacity(0.20))

            Spacer()

            // Dengeleyici boşluk.
            Color.clear.frame(width: 38, height: 38)
        }
        .padding(.vertical, AuraTheme.Spacing.gutter)
    }

    // MARK: Durum

    private var statusBlock: some View {
        VStack(spacing: 4) {
            Text(statusText.uppercased(with: Locale.current))
                .font(AuraFont.labelCaps)
                .tracking(AuraFont.trackingSafe(1.4))
                .foregroundStyle(isLive ? AuraTheme.error : AuraTheme.onSurfaceVariant)

            if let context = intent.contextTitle {
                Text(context)
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .lineLimit(1)
            }

            if allowanceSeconds > 0, phase.isCapturing {
                Text("\(AuraFormat.clock(remainingAllowance)) kota kaldı")
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(isAllowanceCritical ? AuraTheme.warning : AuraTheme.onSurfaceVariant)
            }
        }
    }

    private var statusText: String {
        switch phase {
        case .preparing:        return String(localized: "Hazırlanıyor")
        case .recording:        return String(localized: "Kaydediliyor")
        case .paused:           return String(localized: "Duraklatıldı")
        case .processing:       return String(localized: "İşleniyor")
        // Hata metninin tamamı buraya gelirse 12pt tracked all-caps'e sokulup
        // Türkçe yazımı bozuluyordu. Ayrıntı artık kurtarma panelinde.
        case .couldNotStart:    return String(localized: "Kayıt başlatılamadı")
        case .processingFailed: return String(localized: "İşlenemedi")
        }
    }

    // MARK: Sayaç

    private var durationCounter: some View {
        Text(AuraFormat.clock(recorder.currentDuration))
            .font(AuraFont.durationDisplay)
            .tracking(AuraFont.durationTracking)
            .monospacedDigit()
            .foregroundStyle(AuraTheme.onSurface)
            .contentTransition(.numericText(countsDown: false))
            .animation(.linear(duration: 0.15), value: Int(recorder.currentDuration))
            .padding(.vertical, AuraTheme.Spacing.stackLG)
            .accessibilityLabel("Kayıt süresi")
            .accessibilityValue(AuraFormat.clock(recorder.currentDuration))
    }

    // MARK: Dalga formu

    private var waveform: some View {
        LiveWaveformView(
            levels: recorder.audioLevels,
            tint: isLive ? AuraTheme.error : accent,
            isActive: isLive,
            barWidth: 4,
            spacing: 4
        )
        .frame(height: 96)
    }

    // MARK: Şablon seçici

    private var templateSelector: some View {
        HStack(spacing: 4) {
            ForEach(SummaryTemplate.allCases) { candidate in
                Button {
                    template = candidate
                } label: {
                    Text(candidate.shortTitle)
                        .font(AuraFont.labelCaps)
                        .tracking(AuraFont.labelCapsTracking)
                        .foregroundStyle(template == candidate ? AuraTheme.onSurface : AuraTheme.onSurfaceVariant)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background {
                            if template == candidate {
                                RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                                    .fill(AuraTheme.surfaceBright)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                                            .strokeBorder(AuraTheme.hairline, lineWidth: 1)
                                    }
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(template == candidate ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(4)
        .background {
            RoundedRectangle(cornerRadius: AuraTheme.Radius.extraLarge, style: .continuous)
                .fill(AuraTheme.surfaceContainerLow)
        }
        .overlay {
            RoundedRectangle(cornerRadius: AuraTheme.Radius.extraLarge, style: .continuous)
                .strokeBorder(AuraTheme.hairline, lineWidth: 1)
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.8), value: template)
        .disabled(phase == .processing)
        .padding(.bottom, AuraTheme.Spacing.stackLG)
    }

    // MARK: Kontroller

    /// Devam düğmesi işe yarar mı. Disk yazılamıyorken devam etmek ekranda
    /// "Kaydediliyor" yazıp hiçbir şey kaydetmemek olurdu; servis de reddediyor.
    private var canResume: Bool {
        recorder.stallReason != .writeFailed
    }

    private var controls: some View {
        HStack(spacing: AuraTheme.Spacing.stackLG) {
            secondaryControl(icon: "trash", label: String(localized: "Kaydı sil")) {
                showCancelConfirm = true
            }
            .disabled(!phase.isCapturing)

            // Ana buton mockup'ta duraklat/devam; durdurma yan tarafta.
            Button {
                if phase == .paused {
                    // Fazı KOŞULSUZ `.recording` yapmak eski bir hatayı geri
                    // getirirdi: devam başarısızsa hiçbir @Published değer
                    // değişmiyor, gözlemciler tetiklenmiyor ve ekran
                    // "KAYDEDİLİYOR" yazarken WAV'a tek bayt gitmiyordu.
                    if recorder.resumeRecording() { session.syncPaused(false) }
                } else {
                    recorder.pauseRecording()
                    session.syncPaused(true)
                }
            } label: {
                Image(systemName: phase == .paused ? "play.fill" : "pause.fill")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(AuraTheme.onError)
                    .frame(width: 80, height: 80)
                    .background { Circle().fill(AuraTheme.error) }
                    .auraGlow(AuraTheme.error, radius: 24, opacity: 0.25)
            }
            .buttonStyle(.plain)
            .disabled(!phase.isCapturing || (phase == .paused && !canResume))
            .sensoryFeedback(.impact(weight: .medium), trigger: phase)
            .accessibilityLabel(phase == .paused ? "Devam et" : "Duraklat")

            secondaryControl(icon: "stop.fill", label: String(localized: "Kaydı bitir")) {
                stopAndProcess()
            }
            .disabled(!phase.isCapturing)
        }
    }

    // MARK: Kayıt durdu uyarısı

    /// Kayıt kendiliğinden durduğunda gösterilir.
    ///
    /// Sessiz bırakıldığında kullanıcı konuşmaya devam ediyor, WAV'a hiçbir
    /// şey yazılmıyor ve bunu ancak kaydı bitirince anlıyordu. Metin NEDENE
    /// göre değişiyor: eskiden kulaklık çıkarıldığında da, disk dolduğunda da
    /// "başka bir uygulama mikrofonu aldı" deniyordu.
    private var stallBanner: some View {
        HStack(alignment: .top, spacing: AuraTheme.Spacing.gutter) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15))
                .foregroundStyle(AuraTheme.warning)

            VStack(alignment: .leading, spacing: 2) {
                Text(stallTitle)
                    .font(AuraFont.bodySmall.weight(.semibold))
                    .foregroundStyle(AuraTheme.onSurface)
                Text(stallMessage)
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(AuraTheme.Spacing.gutter)
        .glassSurface(borderColor: AuraTheme.warning.opacity(0.30))
        .padding(.bottom, AuraTheme.Spacing.stackSM)
    }

    private var stallTitle: String {
        switch recorder.stallReason {
        case .some(.writeFailed):
            return String(localized: "Ses kaydedilemiyor")
        case .some(.interruption), .some(.inputLost), .none:
            return String(localized: "Kayıt kesildi")
        }
    }

    private var stallMessage: String {
        switch recorder.stallReason {
        case .some(.writeFailed):
            return String(localized: "Ses diske yazılamadı; cihazda yer kalmamış olabilir. O ana kadarki ses korunuyor, kaydı bitirip işleyebilirsin.")
        case .some(.inputLost):
            return String(localized: "Ses girişi değişti ve kayıt durdu. Devam etmek için oynat tuşuna bas ya da kaydı bitir.")
        case .some(.interruption), .none:
            return String(localized: "Başka bir uygulama mikrofonu aldı. Devam etmek için oynat tuşuna bas ya da kaydı bitir.")
        }
    }

    // MARK: Hata kurtarma

    /// Kayıt hiç başlamadı: ne ses var ne not.
    ///
    /// Eskiden bu durum işleme hatasıyla aynı paneli kullanıyordu ve mikrofon
    /// iznini reddeden kullanıcı "Kayıt notlarına kaydedildi, sesi duruyor"
    /// okuyordu — var olmayan bir kaydın saklandığı söyleniyor, izni açmanın
    /// yolu gösterilmiyordu.
    private func startFailurePanel(_ failure: RecordingStartFailure) -> some View {
        VStack(spacing: AuraTheme.Spacing.stackMD) {
            failureHeader(title: String(localized: "Kayıt başlatılamadı"), message: failure.message)

            HStack(spacing: AuraTheme.Spacing.gutter) {
                if failure == .microphoneDenied {
                    // Reddedilmiş izin uygulama içinden yeniden sorulamıyor;
                    // düğmenin yapabileceği tek dürüst şey Ayarlar'ı açmak.
                    primaryPanelButton(String(localized: "Ayarları aç")) {
                        openSystemSettings()
                    }
                }
                secondaryPanelButton(String(localized: "Kapat")) {
                    session.closeWithoutSaving()
                }
            }
        }
        .padding(AuraTheme.Spacing.stackMD)
        .glassSurface(borderColor: AuraTheme.warning.opacity(0.30))
    }

    /// Kayıt nota yazıldı ama işleme tamamlanamadı.
    private func processingFailurePanel(_ message: String) -> some View {
        VStack(spacing: AuraTheme.Spacing.stackMD) {
            failureHeader(title: String(localized: "İşleme tamamlanamadı"), message: message)

            // Söz not detayındaki yeniden işleme kartına dayanıyor: ekran
            // kapandıktan sonra da `.failed` not oradan tekrar işlenebiliyor.
            // Söz yalnız not gerçekten yazıldıysa veriliyor; yazılamadıysa
            // dosya korumada ve bir sonraki açılışta nota çevriliyor.
            Text(session.isNoteSaved
                 ? String(localized: "Kayıt notlarına kaydedildi, sesi duruyor. İstediğin zaman tekrar deneyebilirsin.")
                 : String(localized: "Kayıt nota yazılamadı ama ses dosyası korunuyor. Uygulamayı yeniden açtığında notlarında görünecek."))
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: AuraTheme.Spacing.gutter) {
                primaryPanelButton(String(localized: "TEKRAR DENE")) {
                    session.retry()
                }
                .disabled(session.pendingNote == nil)

                secondaryPanelButton(String(localized: "NOTLARA GİT")) {
                    session.keepFailedNoteAndClose()
                }
            }
        }
        .padding(AuraTheme.Spacing.stackMD)
        .glassSurface(borderColor: AuraTheme.warning.opacity(0.30))
    }

    private func failureHeader(title: String, message: String) -> some View {
        HStack(alignment: .top, spacing: AuraTheme.Spacing.gutter) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 18))
                .foregroundStyle(AuraTheme.warning)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(AuraFont.bodyLarge)
                    .foregroundStyle(AuraTheme.onSurface)
                // Hata metni gövde yazısı olarak veriliyor: eskiden tüm
                // cümle 12pt tracked all-caps'e sokuluyordu ve Türkçe
                // yazımı bozuluyordu.
                Text(message)
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }

    /// Panel düğmesi. Metin çağıranda yerelleştiriliyor; büyük harfe çevirme
    /// cihaz diline göre yapılıyor (yerel ayarsız `uppercased()` Türkçede
    /// "i"yi "I" yapar).
    private func primaryPanelButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title.uppercased(with: Locale.current))
                .font(AuraFont.labelCaps)
                .tracking(AuraFont.labelCapsTracking)
                .foregroundStyle(AuraTheme.onPrimary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background {
                    RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                        .fill(AuraTheme.primary)
                }
        }
        .buttonStyle(.plain)
    }

    private func secondaryPanelButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title.uppercased(with: Locale.current))
                .font(AuraFont.labelCaps)
                .tracking(AuraFont.labelCapsTracking)
                .foregroundStyle(AuraTheme.onSurface)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background {
                    RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                        .fill(AuraTheme.surfaceContainerHigh)
                        .overlay {
                            RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                                .strokeBorder(AuraTheme.hairline, lineWidth: 1)
                        }
                }
        }
        .buttonStyle(.plain)
    }

    private func secondaryControl(
        icon: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(AuraTheme.onSurfaceVariant)
                .frame(width: 56, height: 56)
                .background { Circle().fill(AuraTheme.surfaceContainer) }
                .overlay { Circle().strokeBorder(AuraTheme.hairline, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: İşleme katmanı

    private var processingOverlay: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()

            VStack(spacing: AuraTheme.Spacing.stackMD) {

                // Belirsiz spinner yerine gerçek yüzde: 45 dakikalık kayıtta
                // zamanın neredeyse tamamı transkripsiyonda geçiyor ve donuk
                // bir spinner kullanıcıya "takıldı" dedirtiyordu.
                ProgressView(value: session.progress.fraction)
                    .progressViewStyle(.linear)
                    .tint(accent)

                Text(session.progress.stage.label)
                    .font(AuraFont.bodyLarge)
                    .foregroundStyle(AuraTheme.onSurface)
                    .multilineTextAlignment(.center)

                Text("%\(Int((session.progress.fraction * 100).rounded()))")
                    .font(AuraFont.digitMono)
                    .monospacedDigit()
                    .foregroundStyle(AuraTheme.onSurfaceVariant)

                Text(intent.mode == .offlineZeroCloud
                     ? "Tüm işlem cihazında yapılıyor — veri dışarı çıkmıyor."
                     : "Ses şifreli kanal üzerinden işleniyor.")
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .multilineTextAlignment(.center)

                // İptal edilebilirlik şart: uzun bir işlemede tek çıkış yolu
                // uygulamayı öldürmek olmamalı.
                Button {
                    session.cancelProcessing()
                } label: {
                    Text("VAZGEÇ")
                        .font(AuraFont.labelCaps)
                        .tracking(AuraFont.labelCapsTracking)
                        .foregroundStyle(AuraTheme.onSurfaceVariant)
                        .padding(.horizontal, AuraTheme.Spacing.stackLG)
                        .padding(.vertical, 10)
                        .background {
                            Capsule().fill(AuraTheme.surfaceContainerHigh)
                                .overlay { Capsule().strokeBorder(AuraTheme.hairline, lineWidth: 1) }
                        }
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
            .padding(AuraTheme.Spacing.stackLG)
            .frame(maxWidth: .infinity)
            .glassSurface(borderColor: accent.opacity(0.30))
            .padding(.horizontal, 44)
        }
    }

    // MARK: Akış

    private func beginRecording() async {
        guard session.phase == .preparing, !session.isClosed else { return }

        let granted = await AudioRecorderService.requestMicrophonePermission()

        // İzin penceresi açıkken kullanıcı ekranı kapatmış olabilir: kapanmış
        // bir ekranın arkasında mikrofonu açmak, görünmez bir kayıt demek.
        guard session.phase == .preparing, !session.isClosed else { return }
        guard granted else {
            session.startFailed(.microphoneDenied)
            return
        }

        // Kaydı durduran sınır, İSTENEN modun havuzu. Etkin havuza bakmak
        // yanlış olurdu: bu ekran kendi moduyla açılıyor.
        allowanceSeconds = QuotaManager.shared.getRemainingSeconds(QuotaLane(mode: intent.mode))

        do {
            try recorder.startRecording()
            session.recordingStarted()
        } catch {
            session.startFailed(RecordingStartFailure(error: error))
        }
    }

    /// Kaydı durdurup işlemeyi başlatır. Eşzamanlı: ikinci bir çağrıyı
    /// (çift dokunuş, kota gözlemcisinin yeniden tetiklenmesi) model eliyor.
    private func stopAndProcess() {
        let recorder = self.recorder
        session.stopAndProcess(
            template: template,
            title: intent.contextTitle ?? defaultTitle(),
            stopRecorder: { recorder.stopRecording() },
            waveformPreview: { recorder.waveformPreview(count: RecordingSessionModel.previewBarCount) }
        )
    }

    /// Üst bardaki kapatma düğmesi — ne yapacağı faza bağlı.
    private func closeTapped() {
        switch phase {
        case .recording, .paused:
            if recorder.currentDuration > 1 {
                showCancelConfirm = true
            } else {
                recorder.cancelRecording()
                session.closeWithoutSaving()
            }
        case .processingFailed:
            // Eskiden burada da süre 1 saniyeyi geçtiği için silme onayı
            // açılıyordu; başarısız notu bırakıp çıkmak beklenen hareket.
            session.keepFailedNoteAndClose()
        case .preparing, .couldNotStart:
            recorder.cancelRecording()
            session.closeWithoutSaving()
        case .processing:
            break
        }
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url)
    }

    private func defaultTitle() -> String {
        let stamp = Date().formatted(date: .abbreviated, time: .shortened)
        switch template {
        case .meetingNotes:     return String(localized: "Toplantı · \(stamp)")
        case .phoneCallSummary: return String(localized: "Görüşme · \(stamp)")
        case .quickNotes:       return String(localized: "Hızlı Not · \(stamp)")
        }
    }
}

#Preview {
    RecordingView(
        intent: RecordingIntent(
            mode: .offlineZeroCloud,
            template: .meetingNotes,
            source: .calendar,
            contextTitle: "Haftalık Ürün Sync"
        )
    ) { _ in }
}
