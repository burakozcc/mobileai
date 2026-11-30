//
//  SettingsView.swift
//  AuraVoice
//
//  Ayarlar sekmesi — mockup'taki bölüm düzeni: Hesap, Sistem Durumu,
//  İzinler, Hakkında.
//
//  Model indirme ekranı ayrı bir görünüm (ModelDownloadView) olarak gelecek;
//  buradaki satır ona götürür.
//

import SwiftUI
import AVFoundation
import EventKit
import UserNotifications
import UIKit

// MARK: - ViewModel

@MainActor
@Observable
public final class SettingsViewModel {

    public enum PermissionState: Sendable, Equatable {
        case notDetermined
        case granted
        case denied

        var label: String {
            switch self {
            case .notDetermined: return String(localized: "Sorulmadı")
            case .granted:       return String(localized: "Verildi")
            case .denied:        return String(localized: "Reddedildi")
            }
        }
    }

    // İzinler
    public private(set) var microphone: PermissionState = .notDetermined
    public private(set) var calendar: PermissionState = .notDetermined
    public private(set) var notifications: PermissionState = .notDetermined

    // Modeller
    public private(set) var installedASRVariants: [String] = []
    public private(set) var isDiarizationInstalled = false
    public private(set) var modelsDiskBytes: Int64 = 0

    // Depolama
    public private(set) var recordingsDiskBytes: Int64 = 0
    public private(set) var noteCount = 0

    // Bulut
    public private(set) var cloudRoute: CloudRoute = .makeDefault()
    public private(set) var isCloudConfigured = false

    public var errorMessage: String?

    /// Konuşmacı ayrıştırma açık mı? (Model kurulu değilse etkisi yok.)
    public var isDiarizationEnabled: Bool {
        didSet {
            guard oldValue != isDiarizationEnabled else { return }
            UserDefaults.standard.set(isDiarizationEnabled, forKey: SpeakerLabeler.Keys.enabled)
        }
    }

    /// Bu hesap kurumsal anahtar yönetebiliyor mu.
    ///
    /// Kaynağı SUNUCU; istemcide bir bayrak olsaydı ekranı açmak için
    /// uygulamayı kurcalamak yeterdi. Ulaşılamazsa `.none` — kapalı tarafa
    /// düşüyoruz.
    public private(set) var enterpriseAccess: EnterpriseAccess = .unauthorized

    @ObservationIgnored private let repository: any NoteRepository
    @ObservationIgnored private let credentialStore: any CloudCredentialStore

    public init(
        repository: any NoteRepository = DatabaseManager.shared,
        credentialStore: any CloudCredentialStore = KeychainCredentialStore()
    ) {
        self.repository = repository
        self.credentialStore = credentialStore
        self.isDiarizationEnabled =
            UserDefaults.standard.object(forKey: SpeakerLabeler.Keys.enabled) as? Bool ?? true
    }

    public var offlineReady: Bool { !installedASRVariants.isEmpty }

    /// "Bulut Erişimi" satırının alt başlığı.
    public var cloudAccessSubtitle: String {
        Self.cloudSubtitle(route: cloudRoute, isConfigured: isCloudConfigured)
    }

    /// Satır, kullanıcının yapamayacağı bir şeye işaret etmemeli.
    ///
    /// Proxy tanımlı değilken rota `.userProvidedKey` ve eski metin "Kendi API
    /// anahtarın" + "KAPALI" idi: anahtar girilecek bir yüzey bilinçli olarak
    /// yok, yani satır var olmayan bir ayarı gösteriyordu. O durumda doğru
    /// cümle, özelliğin bu sürümde etkin olmadığı. "Kendi API anahtarın"
    /// yalnız anahtar GERÇEKTEN varken (geliştirme kurulumu) yazılıyor.
    static func cloudSubtitle(route: CloudRoute, isConfigured: Bool) -> String {
        guard route.requiresUserKeys else {
            return String(localized: "AuraVoice hesabı")
        }
        return isConfigured
            ? String(localized: "Kendi API anahtarın")
            : String(localized: "Bu sürümde etkin değil")
    }

    public func refresh() async {
        microphone = Self.map(AVAudioApplication.shared.recordPermission)
        calendar = Self.map(EKEventStore.authorizationStatus(for: .event))
        notifications = Self.map(await NotificationManager.shared.authorizationStatus())

        installedASRVariants = OfflineModelManager.installations().map(\.variant)
        isDiarizationInstalled = OfflineModelManager.isDiarizationInstalled()
        modelsDiskBytes = await OfflineModelManager.shared.diskUsageBytes()
            + OfflineModelManager.shared.diarizationDiskUsageBytes()

        recordingsDiskBytes = OfflineModelManager.directorySize(at: DatabaseManager.recordingsDirectory)

        do {
            // `all()` üst sınırlı (500): büyük arşivde `all().count` sayıyı
            // sessizce 500'de keserdi. `count()` deponun gerçek toplamı.
            noteCount = try await repository.count()
        } catch {
            noteCount = 0
        }

        cloudRoute = .makeDefault()
        // Kural tek yerde (`CloudAvailability`): Dashboard'daki kayıt kapısı da
        // aynı soruyu soruyor. Burada ayrı bir kopyası dururken iki ekran aynı
        // anda "KAPALI" ve "Hazır" diyebiliyordu.
        isCloudConfigured = CloudAvailability.isConfigured(route: cloudRoute, store: credentialStore)

        // Proxy yapılandırılmamışsa kurucu nil dönüyor ve yüzey hiç yok.
        if let provisioner = ProxyEnterpriseProvisioner(route: cloudRoute, store: credentialStore) {
            enterpriseAccess = await provisioner.currentAccess()
        } else {
            enterpriseAccess = .unauthorized
        }
    }

    // MARK: İzin istekleri

    public func requestMicrophone() async {
        guard microphone == .notDetermined else { return openSystemSettings() }
        _ = await AudioRecorderService.requestMicrophonePermission()
        await refresh()
    }

    public func requestCalendar() async {
        guard calendar == .notDetermined else { return openSystemSettings() }
        _ = await CalendarTriggerService.shared.requestAccess()
        await refresh()
    }

    public func requestNotifications() async {
        guard notifications == .notDetermined else { return openSystemSettings() }
        _ = await NotificationManager.shared.requestAuthorization()
        await refresh()
    }

    public func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    // MARK: Bakım

    /// Notu silinmiş ama diskte kalmış ses dosyalarını temizler.
    public func pruneOrphanedRecordings() async {
        do {
            let removed = try await DatabaseManager.shared.pruneOrphanedRecordings()
            errorMessage = removed > 0
                ? String(localized: "\(removed) artık kullanılmayan ses dosyası silindi.")
                : String(localized: "Temizlenecek dosya bulunamadı.")
            await refresh()
        } catch {
            errorMessage = String(localized: "Temizlik başarısız: \(error.localizedDescription)")
        }
    }

    /// İşlenmiş kayıtların sesini siler, notları korur.
    public func discardProcessedAudio() async {
        do {
            let result = try await DatabaseManager.shared.discardProcessedAudio()
            errorMessage = result.removedFiles > 0
                ? String(localized: "\(result.removedFiles) kaydın sesi silindi, \(OfflineModelManager.formatted(bytes: result.freedBytes)) yer açıldı. Transkript ve özetler duruyor.")
                : String(localized: "Silinecek ses bulunamadı. İşlenmeyi bekleyen kayıtların sesine dokunulmuyor.")
            await refresh()
        } catch {
            errorMessage = String(localized: "Sesler silinemedi: \(error.localizedDescription)")
        }
    }

    // MARK: Eşlemeler

    static func map(_ status: AVAudioApplication.recordPermission) -> PermissionState {
        switch status {
        case .granted:      return .granted
        case .denied:       return .denied
        case .undetermined: return .notDetermined
        @unknown default:   return .notDetermined
        }
    }

    static func map(_ status: EKAuthorizationStatus) -> PermissionState {
        switch status {
        case .fullAccess:    return .granted
        case .denied, .restricted, .writeOnly: return .denied
        case .notDetermined: return .notDetermined
        @unknown default:    return .notDetermined
        }
    }

    static func map(_ status: UNAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized, .provisional, .ephemeral: return .granted
        case .denied:        return .denied
        case .notDetermined: return .notDetermined
        @unknown default:    return .notDetermined
        }
    }
}

// MARK: - Görünüm

public struct SettingsView: View {

    @State private var showAudioDiscardConfirm = false

    @State private var viewModel = SettingsViewModel()
    @Environment(\.scenePhase) private var scenePhase

    public init() {}

    public var body: some View {
        NavigationStack {
            ZStack {
                AuraTheme.background.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: AuraTheme.Spacing.stackLG) {
                        systemSection
                        permissionsSection
                        storageSection
                        aboutSection
                        Color.clear.frame(height: 96)
                    }
                    .padding(.horizontal, AuraTheme.Spacing.screenMargin)
                    .padding(.top, AuraTheme.Spacing.stackMD)
                }
                .scrollIndicators(.hidden)
            }
            .navigationTitle("Ayarlar")
            .navigationBarTitleDisplayMode(.large)
            // KÖK İÇERİĞE bağlı, `NavigationStack`e değil. Yığına bağlı `.task`
            // yalnız sekme ilk göründüğünde çalışıyordu: model indirme ya da
            // bilet ekranına girip geri dönmek yığını yeniden göstermediği için
            // modeli indiren kullanıcı sekme değiştirene kadar "EKSİK" ve eski
            // depolama rakamlarını görüyordu. Kök içerik ise alt ekrandan her
            // dönüşte yeniden beliriyor.
            .onAppear { Task { await viewModel.refresh() } }
        }
        .tint(AuraTheme.primary)
        .onChange(of: scenePhase) { _, phase in
            // İzinler sistem Ayarları'nda değişiyor; oradan dönen kullanıcı
            // eski "Reddedildi" etiketini görmesin.
            if phase == .active { Task { await viewModel.refresh() } }
        }
        .alert(
            "Bilgi",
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

    // MARK: Sistem durumu

    private var systemSection: some View {
        VStack(spacing: AuraTheme.Spacing.stackSM) {
            AuraSectionTitle(String(localized: "Sistem Durumu"))

            VStack(spacing: 0) {
                NavigationLink {
                    ModelDownloadView()
                } label: {
                    row(
                        icon: "cpu",
                        iconTint: viewModel.offlineReady ? AuraTheme.primary : AuraTheme.onSurfaceVariant,
                        title: String(localized: "Cihaz İçi Modeller"),
                        subtitle: viewModel.offlineReady
                            ? String(localized: "Offline mod hazır")
                            : String(localized: "Offline mod için model indirilmeli")
                    ) {
                        HStack(spacing: 6) {
                            statusPill(
                                text: viewModel.offlineReady ? String(localized: "KURULU") : String(localized: "EKSİK"),
                                tint: viewModel.offlineReady ? AuraTheme.primary : AuraTheme.warning
                            )
                            Image(systemName: "chevron.forward")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AuraTheme.onSurfaceVariant)
                        }
                    }
                }
                .buttonStyle(.plain)

                divider

                row(
                    icon: "person.wave.2",
                    iconTint: viewModel.isDiarizationInstalled ? AuraTheme.primary : AuraTheme.onSurfaceVariant,
                    title: String(localized: "Konuşmacı Ayrıştırma"),
                    subtitle: viewModel.isDiarizationInstalled
                        ? String(localized: "Transkriptte konuşmacılar ayrılır")
                        : String(localized: "Model indirilmemiş (~\(OfflineModelManager.diarizationApproximateMegabytes) MB)")
                ) {
                    if viewModel.isDiarizationInstalled {
                        Toggle("", isOn: $viewModel.isDiarizationEnabled)
                            .labelsHidden()
                            .tint(AuraTheme.primaryContainer)
                    } else {
                        NavigationLink {
                            ModelDownloadView()
                        } label: {
                            Text("İNDİR")
                                .font(AuraFont.labelCaps)
                                .tracking(AuraFont.labelCapsTracking)
                                .foregroundStyle(AuraTheme.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                divider

                row(
                    icon: viewModel.isCloudConfigured ? "cloud.fill" : "cloud",
                    iconTint: viewModel.isCloudConfigured ? AuraTheme.secondary : AuraTheme.onSurfaceVariant,
                    title: String(localized: "Bulut Erişimi"),
                    subtitle: viewModel.cloudAccessSubtitle
                ) {
                    statusPill(
                        text: viewModel.isCloudConfigured ? String(localized: "BAĞLI") : String(localized: "KAPALI"),
                        tint: viewModel.isCloudConfigured ? AuraTheme.secondary : AuraTheme.onSurfaceVariant
                    )
                }

                // Bireysel kullanıcıda kendi anahtarını getir kurgusu yok:
                // bu satır yalnızca sunucu hesabı yetkili dediğinde çiziliyor.
                if viewModel.enterpriseAccess.canManageProviderKeys {
                    divider

                    NavigationLink {
                        EnterpriseKeyView()
                    } label: {
                        row(
                            icon: "building.2",
                            iconTint: AuraTheme.secondary,
                            title: String(localized: "Kurumsal Anahtar"),
                            subtitle: viewModel.enterpriseAccess.organizationName
                                ?? String(localized: "Kurumun sağlayıcı anahtarı")
                        ) {
                            Image(systemName: "chevron.forward")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AuraTheme.onSurfaceVariant)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .glassSurface()
        }
    }

    // MARK: İzinler

    private var permissionsSection: some View {
        VStack(spacing: AuraTheme.Spacing.stackSM) {
            AuraSectionTitle(String(localized: "İzinler"))

            VStack(spacing: 0) {
                permissionRow(
                    icon: "mic",
                    title: String(localized: "Mikrofon"),
                    subtitle: String(localized: "Kayıt için zorunlu"),
                    state: viewModel.microphone
                ) { await viewModel.requestMicrophone() }

                divider

                permissionRow(
                    icon: "calendar",
                    title: String(localized: "Takvim"),
                    subtitle: String(localized: "Toplantı algılama"),
                    state: viewModel.calendar
                ) { await viewModel.requestCalendar() }

                divider

                permissionRow(
                    icon: "bell",
                    title: String(localized: "Bildirimler"),
                    subtitle: String(localized: "Toplantı hatırlatmaları"),
                    state: viewModel.notifications
                ) { await viewModel.requestNotifications() }
            }
            .glassSurface()
        }
    }

    // MARK: Depolama

    private var storageSection: some View {
        VStack(spacing: AuraTheme.Spacing.stackSM) {
            AuraSectionTitle(String(localized: "Depolama"))

            VStack(spacing: 0) {
                row(
                    icon: "externaldrive",
                    iconTint: AuraTheme.onSurfaceVariant,
                    title: String(localized: "Modeller"),
                    subtitle: OfflineModelManager.formatted(bytes: viewModel.modelsDiskBytes)
                ) { EmptyView() }

                divider

                row(
                    icon: "waveform",
                    iconTint: AuraTheme.onSurfaceVariant,
                    title: String(localized: "Ses Kayıtları"),
                    subtitle: String(localized: "\(viewModel.noteCount) not · \(OfflineModelManager.formatted(bytes: viewModel.recordingsDiskBytes))")
                ) { EmptyView() }

                divider

                Button {
                    Task { await viewModel.pruneOrphanedRecordings() }
                } label: {
                    row(
                        icon: "trash",
                        iconTint: AuraTheme.onSurfaceVariant,
                        title: String(localized: "Artık Dosyaları Temizle"),
                        subtitle: String(localized: "Notu silinmiş ses dosyaları")
                    ) {
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AuraTheme.onSurfaceVariant)
                    }
                }
                .buttonStyle(.plain)

                divider

                // İmzalı bilet, kotası biten kullanıcının OFFLINE dakika
                // yükleyebildiği tek yol. Ekran olmadan tüm Ed25519 katmanı
                // ölü koddu.
                NavigationLink {
                    TicketRedemptionView()
                } label: {
                    row(
                        icon: "ticket.fill",
                        iconTint: AuraTheme.secondary,
                        title: String(localized: "Dakika Bileti Kullan"),
                        subtitle: String(localized: "Bağlantı olmadan da çalışır")
                    ) {
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AuraTheme.onSurfaceVariant)
                    }
                }
                .buttonStyle(.plain)

                divider

                // Depolama sonsuza kadar büyüyordu ve yer açmanın tek yolu
                // notu — dolayısıyla transkripti — silmekti.
                Button {
                    showAudioDiscardConfirm = true
                } label: {
                    row(
                        icon: "waveform.slash",
                        iconTint: AuraTheme.warning,
                        title: String(localized: "Sesleri Sil, Notları Koru"),
                        subtitle: String(localized: "İşlenmiş kayıtların sesi silinir; transkript ve özet kalır")
                    ) {
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AuraTheme.onSurfaceVariant)
                    }
                }
                .buttonStyle(.plain)
                .confirmationDialog(
                    "İşlenmiş kayıtların sesi silinsin mi?",
                    isPresented: $showAudioDiscardConfirm,
                    titleVisibility: .visible
                ) {
                    Button("Sesleri sil", role: .destructive) {
                        Task { await viewModel.discardProcessedAudio() }
                    }
                    Button("Vazgeç", role: .cancel) {}
                } message: {
                    Text("Transkript ve özetler korunur, geri alınamaz. İşlenmeyi bekleyen kayıtların sesine dokunulmaz — onlar için ses, tekrar denemenin tek girdisi.")
                }
            }
            .glassSurface()
        }
    }

    // MARK: Hakkında

    private var aboutSection: some View {
        VStack(spacing: AuraTheme.Spacing.stackSM) {
            VStack(spacing: 0) {
                row(
                    icon: "lock.shield",
                    iconTint: AuraTheme.primary,
                    title: String(localized: "Gizlilik"),
                    // "Veri cihazdan çıkmaz" doğru değildi: offline modda da kota
                    // senkronu tüketilen saniyeyi ve cihaz kimliğini gönderiyor.
                    // Söz, gerçekten tutulan kapsamla — ses ve metin — sınırlı.
                    subtitle: String(localized: "Offline modda ses ve metin cihazdan çıkmaz")
                ) { EmptyView() }
            }
            .glassSurface()

            Text("AuraVoice \(Bundle.main.appVersionString)")
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant.opacity(0.5))
                .padding(.top, AuraTheme.Spacing.stackSM)
        }
    }

    // MARK: Yapı taşları

    private var divider: some View {
        Rectangle()
            .fill(AuraTheme.hairline)
            .frame(height: 1)
    }

    private func row<Trailing: View>(
        icon: String,
        iconTint: Color,
        title: String,
        subtitle: String?,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: AuraTheme.Spacing.gutter) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(iconTint)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(AuraFont.bodyLarge)
                    .foregroundStyle(AuraTheme.onSurface)
                if let subtitle {
                    Text(subtitle)
                        .font(AuraFont.bodySmall)
                        .foregroundStyle(AuraTheme.onSurfaceVariant)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: AuraTheme.Spacing.stackSM)

            trailing()
        }
        .padding(AuraTheme.Spacing.stackMD)
        .contentShape(Rectangle())
    }

    private func permissionRow(
        icon: String,
        title: String,
        subtitle: String,
        state: SettingsViewModel.PermissionState,
        action: @escaping () async -> Void
    ) -> some View {
        Button {
            Task { await action() }
        } label: {
            row(
                icon: icon,
                iconTint: state == .granted ? AuraTheme.primary : AuraTheme.onSurfaceVariant,
                title: title,
                subtitle: subtitle
            ) {
                Text(state.label)
                    .font(AuraFont.bodySmall)
                    .foregroundStyle(Self.tint(for: state))
            }
        }
        .buttonStyle(.plain)
        // Verilmiş izin için dokunmanın bir işi yok; reddedilmişse Ayarlar'a götürür.
        .disabled(state == .granted)
    }

    private static func tint(for state: SettingsViewModel.PermissionState) -> Color {
        switch state {
        case .granted:       return AuraTheme.primary
        case .denied:        return AuraTheme.warning
        case .notDetermined: return AuraTheme.onSurfaceVariant
        }
    }

    private func statusPill(text: String, tint: Color) -> some View {
        Text(text)
            .font(AuraFont.labelCaps)
            .tracking(AuraFont.labelCapsTracking)
            .foregroundStyle(tint)
            .padding(.horizontal, AuraTheme.Spacing.gutter)
            .padding(.vertical, 5)
            .background { Capsule().fill(tint.opacity(0.10)) }
            .overlay { Capsule().strokeBorder(tint.opacity(0.20), lineWidth: 1) }
    }
}

// MARK: - Sürüm

public extension Bundle {
    var appVersionString: String {
        let version = object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"
        let build = object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(version) (\(build))"
    }
}

#Preview {
    SettingsView()
}
