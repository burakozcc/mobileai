//
//  DashboardView.swift
//  AuraVoice
//
//  Panel — mockup'taki düzen: sabit üst bar, kota halkası, mod seçici,
//  yaklaşan toplantılar, son kayıtlar ve sağ altta yüzen kayıt butonu.
//

import SwiftUI
import EventKit
import UIKit

public struct DashboardView: View {

    @State private var viewModel = DashboardViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    public init() {}

    private var accent: Color { AuraTheme.accent(for: viewModel.mode) }

    public var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                AuraTheme.background.ignoresSafeArea()

                VStack(spacing: 0) {
                    topBar

                    ScrollView {
                        VStack(spacing: AuraTheme.Spacing.stackLG) {
                            quotaRing
                            modeSelector

                            if viewModel.isCallActive {
                                callBanner
                            }

                            meetingsSection
                            notesSection

                            // Sekme çubuğu + yüzen buton payı.
                            Color.clear.frame(height: 140)
                        }
                        .padding(.horizontal, AuraTheme.Spacing.screenMargin)
                        .padding(.top, AuraTheme.Spacing.stackMD)
                    }
                    .scrollIndicators(.hidden)
                    .refreshable { await viewModel.refresh() }
                }

                recordButton
                    .padding(.trailing, AuraTheme.Spacing.screenMargin)
                    .padding(.bottom, 108)
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .tint(accent)
        .task { await viewModel.bootstrap() }
        .onChange(of: scenePhase) { _, phase in
            // Bildirimden dönüşte ve arka plandan gelişte kotayı/toplantıları tazele.
            if phase == .active { Task { await viewModel.refresh() } }
        }
        .sheet(item: $viewModel.recordingIntent) { intent in
            RecordingView(intent: intent) { outcome in
                Task { await viewModel.recordingFinished(with: outcome) }
            }
            .presentationDragIndicator(.hidden)
            .interactiveDismissDisabled(true)
        }
        .fullScreenCover(isPresented: $viewModel.isPaywallPresented) {
            SubscriptionPaywallView(
                lane: viewModel.paywallLane,
                offlineRemainingMinutes: viewModel.offlineRemainingMinutes,
                onlineRemainingMinutes: viewModel.onlineRemainingMinutes,
                usedMinutes: viewModel.minutesUsedThisMonth,
                isOfflineModelReady: viewModel.isOfflineModelReady
            ) {
                // "Zero-Cloud modunda devam et" — sadece kapatmakla kalmıyor,
                // kullanıcıyı gerçekten cihaz içi havuzu kullanan moda alıyor.
                viewModel.select(mode: .offlineZeroCloud)
            }
        }
        .sheet(isPresented: $viewModel.isModelDownloadPresented) {
            NavigationStack { ModelDownloadView() }
                // Kapanınca hazırlık durumu tazelensin: kullanıcı burada
                // modeli indirmiş olabilir.
                .onDisappear { Task { await viewModel.refresh() } }
        }
        .alert(
            "Bir sorun var",
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.dismissError() } }
            )
        ) {
            if viewModel.offersModelDownload {
                Button("Modeli indir") {
                    viewModel.dismissError()
                    viewModel.isModelDownloadPresented = true
                }
            }
            Button("Tamam", role: .cancel) { viewModel.dismissError() }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
    }

    // MARK: - Üst bar

    private var topBar: some View {
        HStack {
            // Yalnızca mod göstergesi; eylemi yok. Dokunmaya kapalı olması
            // VoiceOver'ı durdurmuyordu: erişilebilirlik ağacında etiketsiz,
            // basılınca hiçbir şey yapmayan bir "düğme" olarak okunuyordu.
            // Seçili mod zaten mod kartında "seçili" olarak duyuruluyor.
            circleButton(icon: viewModel.mode == .offlineZeroCloud ? "lock.fill" : "cloud.fill", tint: accent) {}
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            Spacer()

            Text("AuraVoice")
                .font(AuraFont.displayLarge)
                .tracking(AuraFont.displayLargeTracking)
                .foregroundStyle(AuraTheme.primary)

            Spacer()

            circleButton(icon: "crown.fill", tint: AuraTheme.warning) {
                viewModel.presentPaywall()
            }
            .accessibilityLabel("Aboneliği yönet")
        }
        .padding(.horizontal, AuraTheme.Spacing.screenMargin)
        .padding(.vertical, AuraTheme.Spacing.gutter)
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(AuraTheme.background.opacity(0.75))
                .ignoresSafeArea(edges: .top)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(AuraTheme.hairline).frame(height: 1)
        }
    }

    private func circleButton(icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .glassSurface(cornerRadius: 19)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Kota halkası

    private var quotaRing: some View {
        VStack(spacing: AuraTheme.Spacing.stackMD) {
            ZStack {
                Circle()
                    .stroke(AuraTheme.surfaceVariant, lineWidth: 2)

                Circle()
                    .trim(from: 0, to: max(0.004, viewModel.quotaFraction))
                    .stroke(
                        viewModel.isQuotaCritical ? AuraTheme.warning : AuraTheme.primaryContainer,
                        style: StrokeStyle(lineWidth: 4, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .auraGlow(
                        viewModel.isQuotaCritical ? AuraTheme.warning : AuraTheme.primaryContainer,
                        radius: 14, opacity: 0.35
                    )
                    .animation(.spring(response: 0.6, dampingFraction: 0.85), value: viewModel.quotaFraction)

                VStack(spacing: 2) {
                    Text("\(Int(viewModel.remainingMinutes.rounded()))")
                        .font(AuraFont.durationDisplay)
                        .tracking(AuraFont.durationTracking)
                        .monospacedDigit()
                        .foregroundStyle(AuraTheme.onSurface)
                        .contentTransition(.numericText())
                        .animation(.snappy, value: viewModel.remainingMinutes)

                    Text("/ \(Int(viewModel.planMonthlyMinutes)) DK")
                        .font(AuraFont.labelCaps)
                        .tracking(AuraFont.trackingSafe(1.4))
                        .foregroundStyle(AuraTheme.onSurfaceVariant)

                    // Halka etkin havuzu gösteriyor; hangisi olduğunu yazmazsak
                    // iki farklı sayı arasında gidip gelen açıklamasız bir
                    // rakam kalırdı.
                    Text(viewModel.activeLane.title)
                        .font(AuraFont.labelCaps)
                        .tracking(AuraFont.trackingSafe(1.2))
                        .foregroundStyle(AuraTheme.onSurfaceVariant.opacity(0.7))
                        .padding(.top, 2)
                }
            }
            .frame(width: 192, height: 192)
            // Halka sabit çaplı; içindeki etiketler artık metin boyutu ayarıyla
            // büyüyor. Üst sınır olmadan en büyük boyutlarda çemberin dışına
            // taşarlardı. Aynı bilgi halkanın altındaki satırda sınırsız büyüyor.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .padding(.top, AuraTheme.Spacing.stackSM)
            .accessibilityElement()
            .accessibilityLabel("Kalan dakika")
            .accessibilityValue(viewModel.quotaAccessibilityValue)

            Text(viewModel.laneSummary)
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)

            quotaPill
        }
    }

    private var quotaPill: some View {
        let tint: Color = viewModel.isQuotaEmpty ? AuraTheme.warning
                        : viewModel.isQuotaCritical ? AuraTheme.warning
                        : AuraTheme.primary
        let text: String = viewModel.isQuotaEmpty ? String(localized: "KOTA BİTTİ")
                         : viewModel.isQuotaCritical ? String(localized: "KOTA AZALDI")
                         : String(localized: "KOTA NORMAL")

        return Button {
            if viewModel.isQuotaCritical { viewModel.presentPaywall() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: viewModel.isQuotaCritical ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                    .font(.system(size: 11, weight: .bold))
                Text(text)
                    .font(AuraFont.labelCaps)
                    .tracking(AuraFont.labelCapsTracking)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, AuraTheme.Spacing.gutter)
            .padding(.vertical, 6)
            .background { Capsule().fill(tint.opacity(0.10)) }
            .overlay { Capsule().strokeBorder(tint.opacity(0.20), lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.isQuotaCritical)
    }

    // MARK: - Mod seçici

    private var modeSelector: some View {
        VStack(spacing: AuraTheme.Spacing.stackSM) {
            HStack(spacing: AuraTheme.Spacing.gutter) {
                ForEach(ProcessingMode.allCases) { mode in
                    modeCard(mode)
                }
            }

            HStack(spacing: 5) {
                Image(systemName: viewModel.mode.systemImage)
                    .font(.system(size: 10, weight: .bold))
                Text(viewModel.mode.privacyStatement)
                    .font(AuraFont.bodySmall)
                Spacer(minLength: 0)
            }
            .foregroundStyle(accent.opacity(0.85))
            .padding(.horizontal, 4)
        }
    }

    private func modeCard(_ mode: ProcessingMode) -> some View {
        let isSelected = viewModel.mode == mode
        let tint = AuraTheme.accent(for: mode)
        // Online kartı da artık gerçeği söylüyor: eskiden koşulsuz "hazır"
        // sayılıyordu ve uçak modundaki kullanıcı 45 dakika kaydettikten sonra
        // duvara tosluyordu. Ağ tek başına yetmiyor: bulut erişimi hiç
        // kurulmamışken de "Hazır" yazıyordu. Kural view model'de tek yerde.
        let readiness = viewModel.readiness(for: mode)

        return Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) {
                viewModel.select(mode: mode)
            }
        } label: {
            VStack(alignment: .leading, spacing: AuraTheme.Spacing.stackSM) {
                HStack {
                    Text(mode.title)
                        .font(AuraFont.headlineMedium)
                        .tracking(AuraFont.headlineMediumTracking)
                        .foregroundStyle(isSelected ? tint : AuraTheme.onSurface)
                    Spacer(minLength: 4)
                    Image(systemName: mode == .offlineZeroCloud ? "icloud.slash.fill" : "icloud.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(isSelected ? tint : AuraTheme.onSurfaceVariant.opacity(0.6))
                }

                Text(mode == .offlineZeroCloud
                     ? "Veri telefondan çıkmaz"
                     : "Daha hızlı işleme")
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                statusChip(readiness, tint: tint)
            }
            .frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
            .padding(AuraTheme.Spacing.stackMD)
            .glassSurface(borderColor: isSelected ? tint.opacity(0.30) : AuraTheme.hairline)
            .auraGlow(isSelected ? tint : .clear, radius: 20, opacity: isSelected ? 0.15 : 0)
            // Seçilemeyen kart soluk: dokununca yalnız nedenini söylüyor.
            .opacity(readiness == .cloudUnavailable ? 0.6 : 1)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: isSelected)
        .accessibilityLabel("\(mode.title) modu")
        // Etiket çocukların yerini aldığı için çipteki durum ("Model gerekli",
        // "Bağlantı yok") VoiceOver'da hiç okunmuyordu.
        .accessibilityValue(readiness.label)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    /// Kural tek yerde: durum `DashboardViewModel.readiness(for:)` içinde
    /// hesaplanıyor; çip yalnızca çiziyor. Metin, renk ve VoiceOver değeri aynı
    /// değerden türediği için birbirinden bağımsız değişemiyor.
    private func statusChip(_ readiness: ModeReadiness, tint: Color) -> some View {
        // Kullanıcının düzeltebileceği eksik (model, bağlantı) uyarı renginde;
        // düzeltemeyeceği (bulut bu kurulumda yok) nötr — amber, yapılacak bir
        // şey varmış gibi okunurdu.
        let chipTint: Color = readiness.isReady ? tint
            : readiness == .cloudUnavailable ? AuraTheme.onSurfaceVariant
            : AuraTheme.warning

        return HStack(spacing: 5) {
            Circle()
                .fill(chipTint)
                .frame(width: 6, height: 6)
            Text(readiness.label)
                .font(AuraFont.labelCaps)
                .tracking(AuraFont.labelCapsTracking)
        }
        .foregroundStyle(chipTint)
        .padding(.horizontal, AuraTheme.Spacing.stackSM)
        .padding(.vertical, 4)
        .background { Capsule().fill(chipTint.opacity(0.10)) }
        .overlay { Capsule().strokeBorder(chipTint.opacity(0.20), lineWidth: 1) }
    }

    // MARK: - Görüşme banner'ı

    private var callBanner: some View {
        HStack(spacing: AuraTheme.Spacing.gutter) {
            Image(systemName: "phone.connected.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(AuraTheme.error)
                .symbolEffect(.pulse)

            VStack(alignment: .leading, spacing: 2) {
                Text("Görüşme sürüyor")
                    .font(AuraFont.bodyLarge.weight(.semibold))
                    .foregroundStyle(AuraTheme.onSurface)
                Text("Hoparlörü açarak kaydı başlatabilirsin.")
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
            }

            Spacer(minLength: 0)

            Button {
                viewModel.startCallRecording()
            } label: {
                Text("KAYDET")
                    .font(AuraFont.labelCaps)
                    .tracking(AuraFont.labelCapsTracking)
                    .foregroundStyle(AuraTheme.onError)
                    .padding(.horizontal, AuraTheme.Spacing.stackMD)
                    .padding(.vertical, 9)
                    .background { Capsule().fill(AuraTheme.error) }
            }
            .buttonStyle(.plain)
        }
        .padding(AuraTheme.Spacing.stackMD)
        .glassSurface(borderColor: AuraTheme.error.opacity(0.35))
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    // MARK: - Toplantılar

    @ViewBuilder
    private var meetingsSection: some View {
        VStack(spacing: AuraTheme.Spacing.stackSM) {
            // Sayaç bir BİLGİ, eylem değil. Eskiden boş kapanışlı bir düğme
            // olarak çiziliyordu: dokunulabilen, VoiceOver'da "düğme" diye
            // okunan ama hiçbir şey yapmayan bir kontrol.
            // Sayaç 72 saatlik planı sayıyor, liste 12 saati gösteriyor; metin
            // bu yüzden kendi penceresini söylüyor (bkz. MeetingReminderCounter).
            AuraSectionTitle(
                String(localized: "Yaklaşan Toplantılar"),
                trailingText: MeetingReminderCounter
                    .make(count: viewModel.scheduledReminderCount)?.text
            )

            switch viewModel.meetingSectionState {
            case let .calendarAccessNeeded(viaSystemSettings):
                permissionCard(viaSystemSettings: viaSystemSettings)

            case let .meetings(reminders):
                // Takvim izni varsa toplantılar bildirim izninden BAĞIMSIZ
                // gösteriliyor: kayıt satırdaki düğmeyle elle de başlatılabiliyor.
                if viewModel.upcomingMeetings.isEmpty {
                    infoCard(icon: "calendar", text: String(localized: "Önümüzdeki 12 saatte toplantı görünmüyor."))
                } else {
                    ForEach(viewModel.upcomingMeetings.prefix(3)) { meeting in
                        meetingRow(meeting)
                    }
                }

                if reminders != .scheduled {
                    reminderHint(viaSystemSettings: reminders == .viaSystemSettings)
                }
            }
        }
    }

    /// Reddedilmiş izin uygulama içinden yeniden sorulamıyor; o durumda
    /// düğmenin yapabileceği tek dürüst şey sistem Ayarları'nı açmak. Dönüşte
    /// `scenePhase` tazelemesi yeni durumu okuyor.
    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url)
    }

    /// Toplantılar görünüyor ama hatırlatma gönderilemiyor: tek satırlık not.
    private func reminderHint(viaSystemSettings: Bool) -> some View {
        HStack(spacing: AuraTheme.Spacing.gutter) {
            Image(systemName: "bell.slash")
                .font(.system(size: 16))
                .foregroundStyle(AuraTheme.onSurfaceVariant)

            Text(String(localized: "Bildirimler kapalı; toplantı öncesi hatırlatma gönderilmiyor."))
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            Button {
                if viaSystemSettings {
                    openSystemSettings()
                } else {
                    Task { await viewModel.enableMeetingTriggers() }
                }
            } label: {
                Text(viaSystemSettings ? String(localized: "AYARLARI AÇ") : String(localized: "İZİN VER"))
                    .font(AuraFont.labelCaps)
                    .tracking(AuraFont.labelCapsTracking)
                    .foregroundStyle(AuraTheme.primary)
            }
            .buttonStyle(.plain)
        }
        .padding(AuraTheme.Spacing.stackMD)
        .glassSurface()
    }

    private func meetingRow(_ meeting: MeetingCandidate) -> some View {
        HStack(spacing: AuraTheme.Spacing.gutter) {
            // Tarih kutusu — mockup'taki gün/ay bloğu.
            VStack(spacing: 0) {
                Text(meeting.startDate, format: .dateTime.day())
                    .font(AuraFont.digitMono)
                    .monospacedDigit()
                    .foregroundStyle(AuraTheme.onSurface)
                // Yerel ayarlı büyük harf: düz `uppercased()` Türkçede "Nis"i
                // "NIS", "Eki"yi "EKI" yapıyordu.
                Text(AuraFormat.caps(meeting.startDate.formatted(.dateTime.month(.abbreviated))))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
            }
            .frame(width: 48, height: 48)
            // Kutu sabit 48pt; gün rakamı artık metin boyutuyla büyüyor.
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .background {
                RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                    .fill(AuraTheme.surfaceContainer)
            }
            .overlay {
                RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                    .strokeBorder(AuraTheme.hairline, lineWidth: 1)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(meeting.title)
                    .font(AuraFont.bodyLarge.weight(.semibold))
                    .foregroundStyle(AuraTheme.onSurface)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Image(systemName: "clock")
                        .font(.system(size: 11))
                    Text(AuraFormat.meetingSubtitle(
                        start: meeting.startDate,
                        durationMinutes: meeting.durationMinutes
                    ))
                    if meeting.isOngoing {
                        Text("· DEVAM EDİYOR")
                            .foregroundStyle(AuraTheme.error)
                    } else if meeting.isImminent {
                        Text("· BİRAZDAN")
                            .foregroundStyle(AuraTheme.warning)
                    }
                }
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)
            }

            Spacer(minLength: 0)

            Button {
                viewModel.startRecording(for: meeting)
            } label: {
                Image(systemName: "mic.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(AuraTheme.onPrimaryFixed)
                    .frame(width: 40, height: 40)
                    .background { Circle().fill(AuraTheme.primaryContainer) }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(meeting.title) için kaydı başlat")
        }
        .padding(AuraTheme.Spacing.stackMD)
        .glassSurface(borderColor: meeting.isOngoing ? AuraTheme.error.opacity(0.30) : AuraTheme.hairline)
    }

    private func permissionCard(viaSystemSettings: Bool) -> some View {
        VStack(alignment: .leading, spacing: AuraTheme.Spacing.gutter) {
            HStack(spacing: 6) {
                Image(systemName: "bell.badge.fill")
                    .foregroundStyle(accent)
                Text("Toplantı algılamayı aç")
                    .font(AuraFont.bodyLarge.weight(.semibold))
                    .foregroundStyle(AuraTheme.onSurface)
            }

            Text("Takvimin cihazda taranır, hiçbir etkinlik dışarı çıkmaz. Toplantı başlamadan önce tek dokunuşla kayda başlayabilirsin.")
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)

            if viaSystemSettings {
                // İzin reddedilmişken "İZİN VER" yalan söylüyordu: sistem
                // soruyu bir daha göstermiyor, düğme yalnızca aynı uyarıyı
                // açıyordu ve kart kalıcıydı.
                Text(String(localized: "Takvim izni kapalı. Ayarlar › AuraVoice üzerinden açabilirsin."))
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(AuraTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                if viaSystemSettings {
                    openSystemSettings()
                } else {
                    Task { await viewModel.enableMeetingTriggers() }
                }
            } label: {
                Text(viaSystemSettings ? String(localized: "AYARLARI AÇ") : String(localized: "İZİN VER"))
                    .font(AuraFont.labelCaps)
                    .tracking(AuraFont.labelCapsTracking)
                    .foregroundStyle(AuraTheme.onPrimaryFixed)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, AuraTheme.Spacing.gutter)
                    .background {
                        RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                            .fill(AuraTheme.primaryContainer)
                    }
            }
            .buttonStyle(.plain)
        }
        .padding(AuraTheme.Spacing.stackMD)
        .glassSurface(borderColor: accent.opacity(0.25))
    }

    // MARK: - Notlar

    @ViewBuilder
    private var notesSection: some View {
        VStack(spacing: AuraTheme.Spacing.stackSM) {
            AuraSectionTitle(String(localized: "Son Kayıtlar"))

            if viewModel.notes.isEmpty {
                infoCard(icon: "waveform.badge.mic", text: String(localized: "Henüz kayıt yok. Kayıt butonuna dokunarak başla."))
            } else {
                ForEach(viewModel.notes.prefix(4)) { note in
                    NavigationLink {
                        NoteDetailView(note: note)
                            // `.task { bootstrap }` NavigationStack'in kendisinde;
                            // yığına itip geri dönmek onu yeniden tetiklemiyor ve
                            // detayda yeniden işlenen/silinen not listede eski
                            // hâliyle kalıyordu. Kök içeriğe `.onAppear` koymak
                            // ilk açılışta ve her sekme dönüşünde `bootstrap` ile
                            // ÇİFT yükleme yapardı; detayın kapanışı ise tam
                            // olarak "geri dönüldü" anı.
                            .onDisappear { Task { await viewModel.reloadNotes() } }
                    } label: {
                        AuraNoteCard(note: note)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            Task { await viewModel.delete(note) }
                        } label: {
                            Label("Sil", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private func infoCard(icon: String, text: String) -> some View {
        HStack(spacing: AuraTheme.Spacing.gutter) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(accent.opacity(0.8))
            Text(text)
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(AuraTheme.Spacing.stackMD)
        .glassSurface()
    }

    // MARK: - Kayıt butonu

    /// Kayıt düğmesi dört durumu ayırt ediyor: hazır, kota bitti, model eksik,
    /// bulut yok. Hepsini tek "kilit" ikonuyla göstermek kullanıcıya ne
    /// yapması gerektiğini söylemiyordu.
    private enum RecordButtonState {
        case ready, quotaEmpty, modelMissing, cloudUnavailable

        var icon: String {
            switch self {
            case .ready:            return "mic.fill"
            case .quotaEmpty:       return "lock.fill"
            case .modelMissing:     return "arrow.down.circle.fill"
            case .cloudUnavailable: return "icloud.slash.fill"
            }
        }

        var label: String {
            switch self {
            case .ready:            return String(localized: "Kaydı başlat")
            case .quotaEmpty:       return String(localized: "Dakika bakiyen bitti")
            case .modelMissing:     return String(localized: "Cihaz içi model indirilmemiş")
            case .cloudUnavailable: return String(localized: "Bulut işleme bu sürümde etkin değil")
            }
        }
    }

    private var recordButtonState: RecordButtonState {
        // Bulut erişimi kotadan önce: kapıdaki sırayla aynı. Erişim yokken
        // "dakikan bitti" demek kullanıcıyı işe yaramayacak bir satın almaya
        // yönlendirirdi.
        if viewModel.mode == .onlineCloudFast, !viewModel.isCloudConfigured { return .cloudUnavailable }
        if viewModel.isQuotaEmpty { return .quotaEmpty }
        if viewModel.mode == .offlineZeroCloud, !viewModel.isOfflineModelReady { return .modelMissing }
        return .ready
    }

    private var recordButton: some View {
        let state = recordButtonState
        let isBlocked = state != .ready

        return Button {
            if state == .modelMissing {
                viewModel.isModelDownloadPresented = true
            } else {
                viewModel.startManualRecording()
            }
        } label: {
            Image(systemName: state.icon)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(isBlocked ? AuraTheme.onSurfaceVariant : AuraTheme.onPrimaryFixed)
                .frame(width: 64, height: 64)
                .background {
                    Circle().fill(
                        isBlocked ? AuraTheme.surfaceContainerHigh : AuraTheme.primaryContainer
                    )
                }
                .auraGlow(isBlocked ? .clear : AuraTheme.primaryContainer, radius: 22, opacity: 0.35)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(state.label)
    }
}

#Preview {
    DashboardView()
}
