//
//  NoteDetailView.swift
//  AuraVoice
//
//  Not detayı — mockup'taki "bento" düzeni: özet ayrı kartlara bölünmüş,
//  aksiyonlar işaretlenebilir, ham transkript açılır kapanır bir bölümde
//  konuşmacı etiketleriyle.
//

import SwiftUI

// MARK: - ViewModel

@MainActor
@Observable
public final class NoteDetailViewModel {

    public private(set) var note: NoteSummary
    public private(set) var segments: [TranscriptSegment] = []
    public private(set) var isLoadingSegments = false
    /// Notun sesi diskte duruyor mu. Yeniden işlemenin tek girdisi ses;
    /// yoksa düğme göstermek yeni bir ölü yol olurdu.
    public private(set) var isAudioAvailable: Bool
    public var errorMessage: String?

    @ObservationIgnored private let repository: any NoteRepository
    @ObservationIgnored private let center: NoteReprocessingCenter
    @ObservationIgnored private let audioURL: @Sendable (String) -> URL
    /// İlk "yeniden işle"de kuruluyor: gerçek işleyici yönlendiriciyi ve
    /// motorları yaratıyor, liste ise her satır için bir detay modeli kuruyor.
    @ObservationIgnored private var reprocessor: NoteReprocessor?

    public init(
        note: NoteSummary,
        repository: any NoteRepository = DatabaseManager.shared,
        reprocessor: NoteReprocessor? = nil,
        center: NoteReprocessingCenter? = nil,
        audioURL: @escaping @Sendable (String) -> URL = { DatabaseManager.audioURL(for: $0) }
    ) {
        self.note = note
        self.repository = repository
        self.reprocessor = reprocessor
        self.center = center ?? NoteReprocessingCenter.shared
        self.audioURL = audioURL
        // Diske burada BAKILMIYOR (liste her satır için bir model kuruyor);
        // gerçek denetim `load()` içinde. O zamana kadarki en iyi tahmin,
        // notun bir dosya adı taşıyıp taşımadığı.
        self.isAudioAvailable = note.audioFileName != nil
    }

    // MARK: İşleme durumu

    /// Not henüz işlenmemiş: bekliyor ya da başarısız.
    public var needsProcessing: Bool { note.processingState != .ready }

    /// Bu not için şu an süren yeniden işleme (varsa).
    public var reprocessingActivity: NoteReprocessingCenter.Activity? {
        center.activities[note.id]
    }

    public var isReprocessing: Bool { reprocessingActivity != nil }

    /// Yalnızca BAŞARISIZ not yeniden işlenebilir. `.processing` not bu
    /// oturumda başka bir yerde (kayıt ekranında) işleniyor; ona ikinci bir
    /// işleme açmak aynı kaydı iki kez faturalardı. Önceki oturumdan kalan
    /// `.processing` notları açılıştaki kurtarma zaten `.failed` yapıyor.
    public var canReprocess: Bool {
        note.processingState == .failed && isAudioAvailable && !isReprocessing
    }

    /// Bulut modunda alınmış kayıt için ikinci yol: cihazda işlemek.
    ///
    /// Bulut dakikası bittiğinde ya da bulut erişilemediğinde hata metni
    /// kullanıcıya "cihaz içi moda geçebilirsin" diyor; var olan kayıt için
    /// bunu yapabileceği tek yer burası.
    public var offersOnDeviceAlternative: Bool {
        canReprocess && note.mode == .onlineCloudFast
    }

    /// Durum kartında gösterilen açıklama.
    public var pendingReason: String {
        switch note.processingState {
        case .failed:
            // Sebep varsa o, yoksa genel metin (`previewLine` ikisini çözüyor).
            return note.previewLine
        case .processing:
            return String(localized: "Bu kayıt şu anda işleniyor. İşleme yarıda kaldıysa uygulama bir sonraki açılışında kaydı tekrar denenebilir hâle getirir.")
        case .ready:
            return ""
        }
    }

    public var document: SummaryDocument {
        SummaryDocument.parse(note.summaryMarkdown)
    }

    public var taskProgress: (done: Int, total: Int) {
        SummaryDocument.taskProgress(in: note.summaryMarkdown)
    }

    /// Aynı konuşmacının art arda gelen segmentleri tek blokta toplanır —
    /// her cümlede etiketi tekrarlamak okumayı zorlaştırıyor.
    public var transcriptBlocks: [TranscriptBlock] {
        var blocks: [TranscriptBlock] = []
        for segment in segments {
            if var last = blocks.last, last.speakerLabel == segment.speakerLabel {
                last.text += " " + segment.text
                last.endSeconds = segment.endSeconds
                blocks[blocks.count - 1] = last
            } else {
                blocks.append(TranscriptBlock(
                    id: segment.id,
                    speakerLabel: segment.speakerLabel,
                    startSeconds: segment.startSeconds,
                    endSeconds: segment.endSeconds,
                    text: segment.text
                ))
            }
        }
        return blocks
    }

    public struct TranscriptBlock: Identifiable, Equatable {
        public let id: UUID
        public let speakerLabel: String?
        public let startSeconds: Double
        public var endSeconds: Double
        public var text: String
    }

    /// Ekran açılırken çağrılır.
    ///
    /// Ekran LİSTENİN elindeki kopyayla kuruluyor ve o kopya bayat olabilir:
    /// liste, detaydan dönüşte her zaman tazelenmiyor. Bayat kopyayı gösterip
    /// üzerine yazmak, daha önce işaretlenmiş görevleri geri alıyordu.
    public func load() async {
        await reload()
        await loadSegments()

        // Yeniden işleme bu ekranın önceki bir açılışında başlatılmış ve
        // hâlâ sürüyor olabilir; bitince sonucu göster.
        if center.isActive(note.id) {
            await center.waitUntilFinished(note.id)
            await reload()
            await loadSegments()
        }
    }

    /// Notu depodaki güncel hâliyle değiştirir. Okunamazsa eldeki kopya kalır.
    public func reload() async {
        if let fresh = try? await repository.note(id: note.id) {
            note = fresh
        }
        refreshAudioAvailability()
    }

    private func refreshAudioAvailability() {
        guard let fileName = note.audioFileName else {
            isAudioAvailable = false
            return
        }
        isAudioAvailable = FileManager.default.fileExists(atPath: audioURL(fileName).path)
    }

    public func loadSegments() async {
        isLoadingSegments = true
        defer { isLoadingSegments = false }
        do {
            segments = try await repository.segments(forNote: note.id)
        } catch {
            segments = []
        }
    }

    /// Aksiyon kutusunu ters çevirir ve markdown'ı kaydeder.
    ///
    /// Yazılan şey notun TAMAMI değil, yalnızca özet alanı — ve dönüşüm
    /// deponun güncel metni üzerinde koşuyor. Eskiden eldeki kopyanın tamamı
    /// upsert ediliyordu: bayat kopyayla yapılan tek işaret, önceki bütün
    /// işaretleri (ve arada silinmiş bir sesin dosya adını) geri yazıyordu.
    public func toggleTask(_ text: String) async {
        let previous = note.summaryMarkdown
        let optimistic = SummaryDocument.toggleTask(withText: text, in: previous)
        guard optimistic != previous else { return }

        // Kutu dokunuşta hemen dönsün; kalıcı sonuç aşağıda yerine geçiyor.
        note.summaryMarkdown = optimistic

        do {
            let stored = try await repository.updateSummaryMarkdown(id: note.id) { current in
                SummaryDocument.toggleTask(withText: text, in: current)
            }
            if let stored {
                note = stored
            } else {
                // Not bu arada silinmiş. Eski kod onu `insert` ile diriltirdi.
                if note.summaryMarkdown == optimistic { note.summaryMarkdown = previous }
                errorMessage = String(localized: "Bu not silinmiş; değişiklik kaydedilemedi.")
            }
        } catch {
            // Kaydedilmemiş işaret ekranda "kaydedilmiş" gibi durmasın.
            // `reload` ancak depo başarısız yazmayı GERİ ALDIĞI için doğru
            // değeri getiriyor (bkz. `DatabaseManager.commit`); eskiden aynı
            // bağlamda bekleyen İŞARETLİ hâli okuyup geri koyuyordu.
            if note.summaryMarkdown == optimistic { note.summaryMarkdown = previous }
            await reload()
            errorMessage = String(localized: "Değişiklik kaydedilemedi: \(error.localizedDescription)")
        }
    }

    // MARK: Yeniden işleme

    /// İşlenememiş notu yeniden işler.
    ///
    /// - Parameter mode: İstenen mod; verilmezse notun kendi modu.
    public func reprocess(mode: ProcessingMode? = nil) async {
        guard canReprocess else { return }

        let worker = reprocessor ?? NoteReprocessor.makeDefault(repository: repository)
        reprocessor = worker

        let outcome = await center.run(note, mode: mode, using: worker)

        switch outcome {
        case let .completed(updated):
            note = updated
            await loadSegments()
        case let .failed(updated):
            // Yeni sebep kartta görünüyor; ayrıca uyarı açmaya gerek yok.
            note = updated
        case .audioMissing:
            break
        case .noteMissing:
            errorMessage = String(localized: "Bu not silinmiş; yeniden işlenemedi.")
        case .busy:
            // Not başka bir yerde işleniyor; kart güncel durumu göstersin.
            await reload()
        case let .persistenceFailed(message):
            await reload()
            errorMessage = String(localized: "İşleme bitti ama sonuç kaydedilemedi: \(message)")
        }
        refreshAudioAvailability()
    }

    /// Süren yeniden işlemeyi durdurur.
    public func cancelReprocessing() {
        center.cancel(note.id)
    }
}

// MARK: - Görünüm

public struct NoteDetailView: View {

    @State private var viewModel: NoteDetailViewModel
    @State private var isTranscriptExpanded = false

    public init(note: NoteSummary) {
        _viewModel = State(initialValue: NoteDetailViewModel(note: note))
    }

    private var accent: Color { AuraTheme.accent(for: viewModel.note.mode) }

    public var body: some View {
        ZStack {
            AuraTheme.background.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: AuraTheme.Spacing.stackLG) {
                    metadata
                    summarySections
                    transcriptSection
                    Color.clear.frame(height: 48)
                }
                .padding(.horizontal, AuraTheme.Spacing.screenMargin)
                .padding(.top, AuraTheme.Spacing.stackMD)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle(viewModel.note.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: viewModel.note.summaryMarkdown) {
                    Image(systemName: "square.and.arrow.up")
                }
                .tint(accent)
            }
        }
        .task { await viewModel.load() }
        .alert(
            "Bir sorun var",
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } }
            )
        ) {
            Button("Tamam", role: .cancel) { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
    }

    // MARK: Üst bilgi

    private var metadata: some View {
        VStack(alignment: .leading, spacing: AuraTheme.Spacing.gutter) {
            HStack(spacing: AuraTheme.Spacing.stackSM) {
                HStack(spacing: 5) {
                    Image(systemName: viewModel.note.mode == .offlineZeroCloud ? "lock.fill" : "cloud.fill")
                        .font(.system(size: 11, weight: .bold))
                    Text(viewModel.note.mode == .offlineZeroCloud ? String(localized: "ZERO-CLOUD") : String(localized: "BULUT"))
                        .font(AuraFont.labelCaps)
                        .tracking(AuraFont.labelCapsTracking)
                }
                .foregroundStyle(accent)
                .padding(.horizontal, AuraTheme.Spacing.gutter)
                .padding(.vertical, 6)
                .background { Capsule().fill(accent.opacity(0.10)) }
                .overlay { Capsule().strokeBorder(accent.opacity(0.20), lineWidth: 1) }

                HStack(spacing: 4) {
                    Image(systemName: "clock")
                        .font(.system(size: 12))
                    Text("\(viewModel.note.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(AuraFormat.clock(viewModel.note.durationSeconds))")
                        .font(AuraFont.bodySmall)
                }
                .foregroundStyle(AuraTheme.onSurfaceVariant)

                Spacer(minLength: 0)
            }

            Text(viewModel.note.title)
                .font(AuraFont.displayLarge)
                .tracking(AuraFont.displayLargeTracking)
                .foregroundStyle(AuraTheme.onSurface)
                .fixedSize(horizontal: false, vertical: true)

            let progress = viewModel.taskProgress
            if progress.total > 0 {
                Text("\(progress.done)/\(progress.total) aksiyon tamamlandı")
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(progress.done == progress.total ? accent : AuraTheme.onSurfaceVariant)
            }
        }
    }

    // MARK: Özet kartları

    @ViewBuilder
    private var summarySections: some View {
        let document = viewModel.document

        VStack(spacing: AuraTheme.Spacing.stackMD) {
            // İşlenmemiş not için "özet üretilmemiş" demek yarım doğruydu:
            // NEDEN üretilmediğini ve ne yapılabileceğini söylemiyordu.
            if viewModel.needsProcessing {
                processingStateCard
            }

            if document.isEmpty {
                if !viewModel.needsProcessing {
                    emptyCard(
                        icon: "doc.text",
                        title: String(localized: "Özet bulunamadı"),
                        detail: String(localized: "Bu kayıt için özet üretilmemiş.")
                    )
                }
            } else {
                if !document.looseItems.isEmpty {
                    sectionCard(title: String(localized: "Özet"), items: document.looseItems)
                }
                ForEach(document.sections) { section in
                    sectionCard(title: section.title, items: section.items)
                }
            }
        }
    }

    // MARK: İşleme durumu

    @ViewBuilder
    private var processingStateCard: some View {
        if let activity = viewModel.reprocessingActivity {
            reprocessingCard(activity)
        } else {
            pendingCard
        }
    }

    /// Başarısız ya da yarım kalmış not: sebep + yeniden işleme.
    private var pendingCard: some View {
        VStack(alignment: .leading, spacing: AuraTheme.Spacing.stackMD) {
            HStack(alignment: .top, spacing: AuraTheme.Spacing.gutter) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(AuraTheme.warning)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.note.processingState.label)
                        .font(AuraFont.bodyLarge.weight(.semibold))
                        .foregroundStyle(AuraTheme.onSurface)
                    Text(viewModel.pendingReason)
                        .font(AuraFont.bodySmall)
                        .foregroundStyle(AuraTheme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            if viewModel.note.processingState == .processing {
                // İşleme başka yerde sürüyor: düğme yok, açıklama yeterli.
                EmptyView()
            } else if viewModel.isAudioAvailable {
                Text(String(localized: "Ses kaydı cihazında duruyor. Yeniden işleyerek transkript ve özeti üretebilirsin."))
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)

                cardButton(String(localized: "TEKRAR DENE"), isProminent: true) {
                    Task { await viewModel.reprocess() }
                }

                if viewModel.offersOnDeviceAlternative {
                    cardButton(String(localized: "CİHAZ İÇİNDE İŞLE"), isProminent: false) {
                        Task { await viewModel.reprocess(mode: .offlineZeroCloud) }
                    }
                }
            } else {
                // Ses yoksa söz de yok: düğme göstermek yeni bir çıkmaz olurdu.
                Text(String(localized: "Bu kaydın ses dosyası bulunamadı, bu yüzden yeniden işlenemiyor. Notu listede basılı tutup silebilirsin."))
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(AuraTheme.Spacing.stackMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(borderColor: AuraTheme.warning.opacity(0.30))
    }

    /// Süren yeniden işleme: aşama, yüzde ve durdurma.
    private func reprocessingCard(_ activity: NoteReprocessingCenter.Activity) -> some View {
        VStack(alignment: .leading, spacing: AuraTheme.Spacing.stackMD) {
            Text(String(localized: "Yeniden işleniyor"))
                .font(AuraFont.bodyLarge.weight(.semibold))
                .foregroundStyle(AuraTheme.onSurface)

            // Belirsiz spinner değil gerçek yüzde: uzun kayıtta donuk bir
            // gösterge "takıldı" dedirtiyor.
            ProgressView(value: activity.fraction)
                .progressViewStyle(.linear)
                .tint(accent)

            HStack(spacing: AuraTheme.Spacing.stackSM) {
                Text(activity.stage.label)
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                Spacer(minLength: 0)
                // Yüzde işaretinin yeri dile göre değişiyor (%50 / 50%);
                // biçimlendiriciye bırakıyoruz.
                Text(verbatim: activity.fraction.formatted(.percent.precision(.fractionLength(0))))
                    .font(AuraFont.digitMono)
                    .monospacedDigit()
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
            }

            Text(String(localized: "Bu ekrandan çıkabilirsin; uygulama açık kaldıkça işleme sürer."))
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)

            // Uzun bir işlemede tek çıkış yolu uygulamayı öldürmek olmamalı.
            cardButton(String(localized: "VAZGEÇ"), isProminent: false) {
                viewModel.cancelReprocessing()
            }
        }
        .padding(AuraTheme.Spacing.stackMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(borderColor: accent.opacity(0.25))
    }

    private func cardButton(
        _ title: String,
        isProminent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(AuraFont.labelCaps)
                .tracking(AuraFont.labelCapsTracking)
                .foregroundStyle(isProminent ? AuraTheme.onPrimary : AuraTheme.onSurface)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background {
                    RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                        .fill(isProminent ? AuraTheme.primary : AuraTheme.surfaceContainerHigh)
                        .overlay {
                            RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                                .strokeBorder(isProminent ? Color.clear : AuraTheme.hairline, lineWidth: 1)
                        }
                }
        }
        .buttonStyle(.plain)
    }

    private func sectionCard(title: String, items: [SummaryDocument.Item]) -> some View {
        VStack(alignment: .leading, spacing: AuraTheme.Spacing.gutter) {
            HStack(spacing: AuraTheme.Spacing.stackSM) {
                Image(systemName: Self.icon(for: title))
                    .font(.system(size: 16))
                    .foregroundStyle(accent)
                Text(title)
                    .font(AuraFont.headlineMedium)
                    .tracking(AuraFont.headlineMediumTracking)
                    .foregroundStyle(AuraTheme.onSurface)
            }

            VStack(alignment: .leading, spacing: AuraTheme.Spacing.gutter) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    itemRow(item)
                }
            }
        }
        .padding(AuraTheme.Spacing.stackMD)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface()
        // Bölümün tamamı içeriğin yönünde: başlık KAYDIN dilinde üretiliyor
        // (SummaryVocabulary), arayüz dilinde değil. Madde imi ve onay kutusu
        // HStack sırasından geldiği için kendiliğinden doğru tarafa geçiyor.
        .contentDirection(of: title)
    }

    @ViewBuilder
    private func itemRow(_ item: SummaryDocument.Item) -> some View {
        switch item {
        case let .bullet(text):
            HStack(alignment: .top, spacing: AuraTheme.Spacing.stackSM) {
                Circle()
                    .fill(accent)
                    .frame(width: 5, height: 5)
                    .padding(.top, 8)
                Text(text)
                    .font(AuraFont.bodyLarge)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }

        case let .task(text, isDone):
            Button {
                Task { await viewModel.toggleTask(text) }
            } label: {
                HStack(alignment: .top, spacing: AuraTheme.Spacing.stackSM) {
                    Image(systemName: isDone ? "checkmark.square.fill" : "square")
                        .font(.system(size: 17))
                        .foregroundStyle(isDone ? accent : AuraTheme.onSurfaceVariant)

                    Text(text)
                        .font(AuraFont.bodyLarge)
                        .foregroundStyle(isDone ? AuraTheme.onSurfaceVariant : AuraTheme.onSurface)
                        .strikethrough(isDone, color: AuraTheme.onSurfaceVariant)
                        .opacity(isDone ? 0.55 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sensoryFeedback(.selection, trigger: isDone)
            .accessibilityLabel(text)
            .accessibilityValue(isDone ? String(localized: "Tamamlandı") : String(localized: "Bekliyor"))
            .accessibilityAddTraits(.isButton)
        }
    }

    // MARK: Transkript

    private var transcriptSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    isTranscriptExpanded.toggle()
                }
            } label: {
                HStack(spacing: AuraTheme.Spacing.stackSM) {
                    Image(systemName: "doc.plaintext")
                        .font(.system(size: 16))
                        .foregroundStyle(AuraTheme.onSurfaceVariant)
                    Text("Ham Transkript")
                        .font(AuraFont.headlineMedium)
                        .tracking(AuraFont.headlineMediumTracking)
                        .foregroundStyle(AuraTheme.onSurface)

                    Spacer(minLength: 0)

                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AuraTheme.onSurfaceVariant)
                        .rotationEffect(.degrees(isTranscriptExpanded ? 180 : 0))
                }
                .padding(AuraTheme.Spacing.stackMD)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isTranscriptExpanded {
                Rectangle()
                    .fill(AuraTheme.hairline)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: AuraTheme.Spacing.stackMD) {
                    if viewModel.transcriptBlocks.isEmpty {
                        // Segment yoksa (eski kayıt veya segment üretmeyen motor)
                        // düz metne düş.
                        // Ölçülen metin ile ÇİZİLEN metin aynı olmalı:
                        // transkript boşken yer tutucu çiziliyordu ama yön boş
                        // dizgeden hesaplanıyordu ve Arapça yer tutucu zorla
                        // soldan sağa hizalanıyordu.
                        let shownTranscript = viewModel.note.rawTranscript.isEmpty
                            ? String(localized: "Bu kayıt için transkript saklanmamış.")
                            : viewModel.note.rawTranscript
                        Text(shownTranscript)
                            .font(AuraFont.bodyLarge)
                            .foregroundStyle(AuraTheme.onSurfaceVariant)
                            .textSelection(.enabled)
                            .contentDirection(of: shownTranscript)
                    } else {
                        ForEach(viewModel.transcriptBlocks) { block in
                            transcriptBlockView(block)
                        }
                    }
                }
                .padding(AuraTheme.Spacing.stackMD)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .glassSurface()
    }

    private func transcriptBlockView(_ block: NoteDetailViewModel.TranscriptBlock) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let speaker = block.speakerLabel {
                    // Yerel ayarsız `uppercased()` Türkçe "i"yi "I" yapıyor.
                    // Tek yardımcıdan geçiyor ki büyük harf kuralı bir yerde
                    // değişince bütün etiketler birlikte değişsin.
                    Text(AuraFormat.caps(speaker))
                        .foregroundStyle(accent)
                    Text("·")
                        .foregroundStyle(AuraTheme.onSurfaceVariant)
                }
                Text(AuraFormat.clock(block.startSeconds))
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .monospacedDigit()
            }
            .font(AuraFont.labelCaps)
            .tracking(AuraFont.labelCapsTracking)

            Text(block.text)
                .font(AuraFont.bodyLarge)
                .foregroundStyle(AuraTheme.onSurface)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .contentDirection(of: block.text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Yardımcılar

    private func emptyCard(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: AuraTheme.Spacing.stackSM) {
            Image(systemName: icon)
                .font(.system(size: 26))
                .foregroundStyle(AuraTheme.onSurfaceVariant)
            Text(title)
                .font(AuraFont.bodyLarge.weight(.semibold))
                .foregroundStyle(AuraTheme.onSurface)
            Text(detail)
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(AuraTheme.Spacing.stackLG)
        .glassSurface()
    }

    /// Bölüm başlığına göre ikon — özet motor tarafından üretildiği için
    /// başlıklar sabit değil, anahtar kelimeyle eşleştiriyoruz.
    static func icon(for title: String) -> String {
        let normalized = MeetingKeywordMatcher.normalize(title)

        // ÖNCE sözlüklerle tam eşleşme. Başlıklar artık sekiz dilde
        // üretiliyor ve anahtar kelime zinciri yalnızca Türkçe ile
        // İngilizce'yi tanıyordu: Çince bir özette her bölüm aynı
        // varsayılan ikonu alırdı. Eşleştirmeyi sözlüğe bağlamak, yeni
        // dil eklendiğinde burayı güncelleme ihtiyacını da kaldırıyor.
        for vocabulary in SummaryVocabulary.all {
            if normalized == MeetingKeywordMatcher.normalize(vocabulary.actions) {
                return "checklist"
            }
            if normalized == MeetingKeywordMatcher.normalize(vocabulary.decisions) {
                return "checkmark.seal.fill"
            }
            if normalized == MeetingKeywordMatcher.normalize(vocabulary.keyPointsCall) {
                return "bubble.left.and.bubble.right.fill"
            }
        }

        // Yedek: kullanıcı özeti elle düzenlemiş ya da bulut modeli
        // sözlükte olmayan bir başlık üretmiş olabilir.
        if normalized.contains("aksiyon") || normalized.contains("action") || normalized.contains("takip") {
            return "checklist"
        }
        if normalized.contains("karar") || normalized.contains("decision") {
            return "checkmark.seal.fill"
        }
        if normalized.contains("konusul") || normalized.contains("discussed") {
            return "bubble.left.and.bubble.right.fill"
        }
        return "sparkles"
    }
}

#Preview {
    NavigationStack {
        NoteDetailView(note: NoteSummary(
            title: "Haftalık Ürün Sync",
            durationSeconds: 2712,
            mode: .offlineZeroCloud,
            template: .meetingNotes,
            summaryMarkdown: """
            ### Toplantı Özeti
            _Cihaz içi · Zero-Cloud · 45 dk_

            **Ana Başlıklar**
            - Q3 lansmanı iki hafta öne çekildi.
            - Tasarım sistemi geçişi %80 tamamlandı.

            **Kararlar**
            - Güvenlik denetimi için bütçe artışı onaylandı.

            **Aksiyonlar**
            - [ ] App Store metinlerini güncelle (Mehmet)
            - [x] TestFlight build'i yayınla (Ayşe)
            """,
            rawTranscript: "Bu alanda kaydın tam metni yer alır…",
            waveformPreview: (0..<24).map { _ in Float.random(in: 0.1...0.9) }
        ))
    }
    .preferredColorScheme(.dark)
}
