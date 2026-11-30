//
//  ModelDownloadView.swift
//  AuraVoice
//
//  Cihaz içi model indirme — mockup'taki "Secure AI Models" ekranı.
//
//  Bu ürünün en kritik ikna anı: kullanıcıdan 77–627 MB indirmesini
//  istiyoruz. Ekran bunu hak etmeli, o yüzden önce KARŞILIĞINDA NE
//  KAZANDIĞI anlatılıyor (uçak modunda çalışma, verinin cihazdan
//  çıkmaması), sonra seçenekler geliyor.
//

import SwiftUI

// MARK: - Yeniden giriş kapısı

/// "İndir" düğmesinin yeniden giriş kapısı — görevlerden ayrılmış saf durum.
///
/// NEDEN AYRI: kapı eskiden tek bir `tasks[kind]` tutamağıydı ve iki ayrı işi
/// (süren indirme, iptal sonrası temizlik) aynı yuvada taşıyordu. İptal
/// edilen indirme görevi biterken o yuvayı koşulsuz boşaltıyor, böylece
/// TEMİZLİK görevinin tutamağını siliyordu. Açılan pencerede "İndir"e basan
/// kullanıcının yeni indirmesi başlıyor, ardından uyanan temizlik o yeni
/// indirmenin klasörünü siliyordu.
///
/// İki küme, iki işi birbirinden bağımsız tutuyor: indirme görevi yalnız
/// kendi kaydını kapatabiliyor, kapı ise ikisi de bitmeden açılmıyor.
struct DownloadReentryGate<Key: Hashable & Sendable>: Sendable {

    private(set) var downloading: Set<Key> = []
    private(set) var cleaning: Set<Key> = []

    init() {}

    /// Yeni indirme başlatılabilir mi.
    func canStart(_ key: Key) -> Bool {
        !downloading.contains(key) && !cleaning.contains(key)
    }

    /// İndirmeyi kaydeder. Kapı kapalıysa `false` döner ve hiçbir şey değişmez.
    mutating func beginDownload(_ key: Key) -> Bool {
        guard canStart(key) else { return false }
        downloading.insert(key)
        return true
    }

    /// İndirme görevi bitti (başarı, hata ya da iptal). Temizlik kaydına
    /// DOKUNMUYOR — eski hatanın tam yeri burasıydı.
    mutating func finishDownload(_ key: Key) {
        downloading.remove(key)
    }

    /// İptal istendi; temizlik bitene kadar kapı kapalı kalacak. Süren bir
    /// indirme yoksa ya da temizlik zaten sürüyorsa `false` (çift dokunuş).
    mutating func beginCleanup(_ key: Key) -> Bool {
        guard downloading.contains(key), !cleaning.contains(key) else { return false }
        cleaning.insert(key)
        return true
    }

    mutating func finishCleanup(_ key: Key) {
        cleaning.remove(key)
    }
}

// MARK: - ViewModel

@MainActor
@Observable
public final class ModelDownloadViewModel {

    /// Uygulama ömürlü tek örnek; ekran bunu kullanıyor.
    ///
    /// İndirme durumu EKRANIN ömrüne bağlıydı: her açılış yeni bir view model
    /// kuruyor, o da satırları yalnız diskteki kurulum kaydından üretiyordu.
    /// 600 MB'lık indirme sürerken ekrandan çıkan kullanıcı geri geldiğinde
    /// satırı "İndir" olarak görüyor (indirme görünmez sürerken), tekrar
    /// basınca aynı varyant için ikinci bir indirme başlıyordu — biri hata
    /// alırsa yarım dosya temizliği ötekinin dosyalarını da siliyordu.
    /// Tek örnek, süren indirmeyi ve yeniden giriş kapısını ekranlar arasında
    /// taşıyor.
    public static let shared = ModelDownloadViewModel()

    public enum RowState: Equatable, Sendable {
        case available
        case downloading(Double)
        /// İndirme bitti, model açılabiliyor mu diye deneniyor.
        ///
        /// Ayrı bir faz çünkü doğrulama 627 MB'lık bir modeli belleğe alıyor:
        /// aynı çubuğun altında yapılsaydı ilerleme %100'de dakikalarca
        /// donuk durur, kullanıcı takıldığını sanırdı.
        case verifying
        case installed
        case failed(String)
        /// Bu cihaz modeli çalıştıramıyor; ilişkili değer kullanıcıya
        /// gösterilen neden.
        ///
        /// Ayrı bir durum çünkü `.available` ile çizilseydi satır "İndir"
        /// düğmesi gösterir, kullanıcı basar ve ancak o zaman (kurulumun
        /// bellek kapısından) hata alırdı.
        case unsupported(String)
    }

    public enum Kind: Equatable, Hashable, Sendable {
        case speech(WhisperKitEngine.Variant)
        case diarization
        /// Nöral özetleyici (GGUF). İsteğe bağlı: kurulu değilse çıkarımsal
        /// özetleyici devrede kalıyor ve offline mod yine çalışıyor.
        case neuralSummarizer
    }

    public struct Row: Identifiable, Equatable, Sendable {
        public let id: String
        public let kind: Kind
        public let title: String
        public let subtitle: String
        public let iconName: String
        public let megabytes: Int
        public var state: RowState
        /// Önerilen seçenek vurgulanır.
        public let isRecommended: Bool
    }

    public private(set) var rows: [Row] = []
    public private(set) var totalDiskBytes: Int64 = 0
    public var errorMessage: String?

    @ObservationIgnored private let manager: OfflineModelManager
    @ObservationIgnored private let diarizer: SpeakerKitDiarizer
    @ObservationIgnored private let neuralInstaller: NeuralModelInstaller
    @ObservationIgnored private let quota: QuotaManager
    /// Süren indirme görevleri — yalnızca İPTAL edebilmek için tutuluyor.
    /// "Yeni indirme başlayabilir mi" sorusunu `gate` cevaplıyor.
    @ObservationIgnored private var tasks: [Kind: Task<Void, Never>] = [:]
    @ObservationIgnored private var gate = DownloadReentryGate<Kind>()

    /// "ÖNERİLEN" rozetinin gittiği TEK varyant.
    ///
    /// Rozet eskiden Base satırındaydı, large-v3-turbo'nun alt başlığı ise
    /// "önerilen" diyordu: kullanıcı aynı listede iki çelişen öneri görüyordu.
    /// Rozet metnin gösterdiği yere taşındı; ikisi artık aynı varyantı söylüyor.
    static let recommendedVariant: WhisperKitEngine.Variant = .largeV3Turbo

    public init(
        manager: OfflineModelManager = .shared,
        diarizer: SpeakerKitDiarizer = SpeakerKitDiarizer(),
        neuralInstaller: NeuralModelInstaller = .shared,
        quota: QuotaManager = .shared
    ) {
        self.manager = manager
        self.diarizer = diarizer
        self.neuralInstaller = neuralInstaller
        self.quota = quota
    }

    deinit {
        for task in tasks.values { task.cancel() }
    }

    public var hasAnySpeechModel: Bool {
        rows.contains { row in
            guard case .speech = row.kind else { return false }
            return row.state == .installed
        }
    }

    // MARK: Yükleme

    public func refresh() async {
        let installed = Set(OfflineModelManager.installations().map(\.variant))
        let diarizationInstalled = OfflineModelManager.isDiarizationInstalled()

        rows = WhisperKitEngine.Variant.allCases.map { variant in
            Row(
                id: variant.rawValue,
                kind: .speech(variant),
                title: variant.displayName,
                subtitle: Self.subtitle(for: variant),
                iconName: Self.icon(for: variant),
                megabytes: variant.approximateMegabytes,
                state: currentState(for: .speech(variant),
                                    fallback: installed.contains(variant.rawValue) ? .installed : .available),
                isRecommended: variant == Self.recommendedVariant
            )
        } + [
            Row(
                id: "diarization",
                kind: .diarization,
                title: String(localized: "Konuşmacı Ayrıştırma"),
                subtitle: String(localized: "Transkriptte kimin konuştuğunu ayırır. Ses tanımadan bağımsız, isteğe bağlı."),
                iconName: "person.2.wave.2.fill",
                megabytes: OfflineModelManager.diarizationApproximateMegabytes,
                state: currentState(for: .diarization,
                                    fallback: diarizationInstalled ? .installed : .available),
                isRecommended: false
            ),
            Row(
                id: "neural-summarizer",
                kind: .neuralSummarizer,
                title: String(localized: "Gelişmiş Özetleyici"),
                subtitle: String(localized: "Cihaz içi dil modeli. Kurmazsan özetler yine çıkar, sadece daha basit olur. Wi-Fi ve 6 GB bellek gerekir."),
                iconName: "brain.head.profile",
                megabytes: OfflineModelManager.NeuralModel.approximateMegabytes,
                state: currentState(for: .neuralSummarizer,
                                    fallback: Self.neuralFallbackState(
                                        isInstalled: OfflineModelManager.isNeuralSummarizerReady(),
                                        isSupported: neuralInstaller.isSupportedOnThisDevice
                                    )),
                isRecommended: false
            )
        ]

        totalDiskBytes = await manager.diskUsageBytes()
            + manager.diarizationDiskUsageBytes()
            + neuralInstaller.diskUsageBytes()

        // Widget cihaz içi kaydın mümkün olup olmadığını kendi hesaplayamıyor.
        // Ayarlar'dan ilk modeli indiren kullanıcı için bu yayın olmadan
        // widget, uygulama arka plana atılıp geri getirilene kadar bayat
        // kalıyordu.
        // Havuz `nil`: bu ekran kullanıcının SEÇİLİ MODUNU bilmiyor. Sabit
        // `.offline` geçmek, bulut modundaki kullanıcı Ayarlar'dan bir model
        // indirdiğinde widget'ını sessizce cihaz içi havuza çevirirdi.
        QuotaSnapshotPublisher.publish(
            lane: nil,
            offlineRemainingMinutes: quota.getRemainingMinutes(.offline),
            offlinePlanMinutes: quota.planMonthlyMinutes(.offline),
            onlineRemainingMinutes: quota.getRemainingMinutes(.online),
            onlinePlanMinutes: quota.planMonthlyMinutes(.online),
            offlineAvailable: OfflineModelManager.isOfflineReady()
        )
    }

    /// Nöral satırın diskten türetilen durumu.
    ///
    /// Sıra önemli: kurulu model, cihaz desteklemese bile "kurulu" görünmeli
    /// ki kullanıcı silip yerini geri alabilsin. Destek yoksa satır indirme
    /// sunmuyor; neden, kurulumun fırlattığı hatayla AYNI cümle — iki yerde
    /// iki farklı açıklama okunmasın.
    static func neuralFallbackState(isInstalled: Bool, isSupported: Bool) -> RowState {
        if isInstalled { return .installed }
        guard isSupported else {
            return .unsupported(
                String(localized: "Bu cihazın belleği Gelişmiş Özetleyici için yetersiz; en az 6 GB bellek gerekir.")
            )
        }
        return .available
    }

    /// Önceki süreçte başlatılıp sistemin sürdürdüğü nöral indirmeyi ekrana bağlar.
    ///
    /// Uygulama 1,28 GB'lık indirme sürerken kapatılıp açıldığında indirme
    /// arka plan oturumunda devam ediyor, ama satır yalnız diskteki kayda
    /// baktığı için "İndir" gösteriyordu. Kullanıcı indirmenin sürdüğünü
    /// bilmiyor, ilerlemeyi ancak yeniden "İndir"e basınca görüyordu.
    ///
    /// `download` yolu kullanılıyor çünkü kurulum süren göreve KATILIYOR
    /// (`NeuralModelDownloader.start`): ilerleme, doğrulama, hata ve iptal
    /// aynı tek yoldan akıyor; ikinci bir izleme yolu yazılmıyor.
    ///
    /// `refresh` içinde değil, yalnız ekran açılışında çağrılıyor: `refresh`
    /// her indirme bitişinde ve iptal temizliğinde de koşuyor; orada bir daha
    /// sormak gereksiz oturum sorgusu olurdu.
    public func adoptInFlightDownloads() async {
        let kind = Kind.neuralSummarizer
        // Bu süreçte başlatılmış (ya da temizliği süren) indirme varsa zaten
        // görünüyor; kapı kapalıyken katılmak ikinci bekleyen yaratırdı.
        guard gate.canStart(kind), tasks[kind] == nil else { return }
        guard let row = rows.first(where: { $0.kind == kind }), row.state == .available else { return }
        guard await neuralInstaller.hasDownloadInFlight() else { return }
        // Sorgu sırasında kullanıcı "İndir"e basmış olabilir; kapı yeniden
        // denetleniyor (`download` kendisi de denetliyor, bu erken çıkış).
        guard gate.canStart(kind) else { return }
        download(kind)
    }

    /// Sürmekte olan indirmenin ilerlemesini ve BAŞARISIZ durumu koru.
    ///
    /// `.failed` korunmazsa satır sessizce "İndir"e dönüyordu: kullanıcının
    /// gördüğü tek iz tek seferlik bir uyarıydı, o da kapanınca hatanın hiç
    /// olmadığı izlenimi kalıyordu.
    private func currentState(for kind: Kind, fallback: RowState) -> RowState {
        guard let existing = rows.first(where: { $0.kind == kind })?.state else { return fallback }

        switch existing {
        case .downloading:
            return existing
        case .failed:
            // Disk artık kurulu diyorsa gerçeği kazanır (kullanıcı tekrar
            // denemiş ve başarmış olabilir).
            return fallback == .installed ? fallback : existing
        case .verifying:
            return existing
        case .available, .installed, .unsupported:
            // Destek kararı her tazelemede yeniden hesaplanıyor; eski
            // değeri taşımanın anlamı yok.
            return fallback
        }
    }

    // MARK: Eylemler

    public func download(_ kind: Kind) {
        // Kapı hem süren indirmeye hem süren temizliğe bakıyor.
        guard gate.beginDownload(kind) else { return }
        setState(.downloading(0), for: kind)

        tasks[kind] = Task { [weak self] in
            guard let self else { return }
            do {
                switch kind {
                case let .speech(variant):
                    try await self.manager.install(variant: variant) { fraction in
                        Task { @MainActor [weak self] in
                            self?.setState(.downloading(fraction), for: kind)
                        }
                    }
                    // Ağ hâlâ varken açılabildiğini doğrula.
                    self.setState(.verifying, for: kind)
                    try await self.manager.verifyInstallation(variant: variant)
                case .diarization:
                    try await self.diarizer.install { fraction in
                        Task { @MainActor [weak self] in
                            self?.setState(.downloading(fraction), for: kind)
                        }
                    }
                case .neuralSummarizer:
                    try await self.neuralInstaller.install { fraction in
                        Task { @MainActor [weak self] in
                            self?.setState(.downloading(fraction), for: kind)
                        }
                    }
                }
                self.setState(.installed, for: kind)
            } catch {
                // `Task.isCancelled` yapısal güvence: alt katman iptali
                // sarmalarsa bile kullanıcının ✕'i hata gibi sunulmasın.
                if error is CancellationError || Task.isCancelled {
                    self.setState(.available, for: kind)
                } else {
                    let reason = Self.readableReason(for: error)
                    self.setState(.failed(reason), for: kind)
                    self.errorMessage = reason
                    await self.discardPartialDownload(kind)
                }
            }
            // Görev yalnız KENDİ kaydını kapatıyor. İptal yolunda temizlik
            // kaydı `gate` içinde ayrı duruyor; kapı o bitene kadar açılmıyor.
            self.tasks[kind] = nil
            self.gate.finishDownload(kind)
            await self.refresh()
        }
    }

    public func remove(_ kind: Kind) async {
        do {
            switch kind {
            case let .speech(variant): try await manager.remove(variant: variant)
            case .diarization:         try await manager.removeDiarization()
            case .neuralSummarizer:    try await neuralInstaller.remove()
            }
            await refresh()
        } catch {
            errorMessage = String(localized: "Silinemedi: \(error.localizedDescription)")
        }
    }

    public func cancel(_ kind: Kind) {
        guard let running = tasks[kind], gate.beginCleanup(kind) else { return }
        running.cancel()
        setState(.available, for: kind)

        // Kapı ŞİMDİ açılmıyor. Açılsaydı kullanıcı hemen tekrar "İndir"e
        // basabilir ve kuyruğa alınmış temizlik YENİ indirmenin klasörünü
        // silerdi. Temizlik kaydı indirme görevinin tutamağından AYRI: görev
        // biterken kendi kaydını kapatması bu kaydı silmiyor.
        Task { [weak self] in
            _ = await running.value
            guard let self else { return }
            await self.discardPartialDownload(kind)
            self.gate.finishCleanup(kind)
        }
    }

    /// İptal ya da hata sonrası yarım kalan dosyaları temizler.
    private func discardPartialDownload(_ kind: Kind) async {
        switch kind {
        case let .speech(variant):
            // Yerleşim swift-transformers kaynağından doğrulandı; temizlik
            // varyantla sınırlı ve kurulu bir modele asla dokunmuyor.
            OfflineModelManager.discardIncompleteSpeechDownload(variant: variant)
        case .diarization:
            try? await manager.removeDiarization()
        case .neuralSummarizer:
            OfflineModelManager.discardIncompleteNeuralModel()
        }
        await refresh()
    }

    private func setState(_ state: RowState, for kind: Kind) {
        guard let index = rows.firstIndex(where: { $0.kind == kind }) else { return }
        rows[index].state = state
    }

    /// Ağ hatalarını kullanıcının anlayacağı bir cümleye çevirir.
    static func readableReason(for error: any Error) -> String {
        if let aura = error as? AuraError {
            return aura.errorDescription ?? "\(aura)"
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return AuraError.networkUnavailable.errorDescription ?? String(localized: "Bağlantı yok.")
            case .dataNotAllowed:
                return String(localized: "İndirme Wi-Fi gerektiriyor; hücresel veriyle indirilmiyor.")
            case .cancelled:
                return String(localized: "İndirme iptal edildi.")
            default:
                break
            }
        }
        return error.localizedDescription
    }

    // MARK: Metinler

    static func subtitle(for variant: WhisperKitEngine.Variant) -> String {
        switch variant {
        case .tiny:
            return String(localized: "Eski cihazlar için. En düşük pil tüketimi.")
        case .base:
            // Artık "önerilen" bu değil: Türkçe'de large sınıfıyla arasında
            // Whisper makalesinin ölçtüğü kadar büyük fark var. Rozet de
            // (`recommendedVariant`) bu satırdan alındı.
            return String(localized: "Küçük cihazlar için denge.")
        case .small:
            return String(localized: "Karmaşık terimler ve çok konuşmacılı kayıtlar için iyi.")
        case .largeV3Turbo:
            return String(localized: "Türkçe için önerilen. Şive, özel isim ve teknik terimde belirgin fark.")
        }
    }

    static func icon(for variant: WhisperKitEngine.Variant) -> String {
        switch variant {
        case .tiny:         return "bolt.fill"
        case .base:         return "scalemass.fill"
        case .small:        return "diamond.fill"
        case .largeV3Turbo: return "sparkles"
        }
    }
}

// MARK: - Görünüm

public struct ModelDownloadView: View {

    /// Paylaşılan örnek: süren indirme ekran kapanıp açıldığında da görünür
    /// kalsın ve ikinci kez başlatılamasın (bkz. `ModelDownloadViewModel.shared`).
    @State private var viewModel = ModelDownloadViewModel.shared

    public init() {}

    public var body: some View {
        ZStack {
            AuraTheme.background.ignoresSafeArea()

            ScrollView {
                VStack(spacing: AuraTheme.Spacing.stackLG) {
                    header
                    benefits
                    modelSection
                    Color.clear.frame(height: 96)
                }
                .padding(.horizontal, AuraTheme.Spacing.screenMargin)
                .padding(.top, AuraTheme.Spacing.stackMD)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Cihaz İçi Modeller")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await viewModel.refresh()
            // Satırlar kurulduktan SONRA: katılma kararı satırın durumuna bakıyor.
            await viewModel.adoptInFlightDownloads()
        }
        .alert(
            "İndirme sorunu",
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

    // MARK: Başlık

    private var header: some View {
        VStack(spacing: AuraTheme.Spacing.gutter) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 12, weight: .bold))
                Text("ZERO-CLOUD İŞLEME")
                    .font(AuraFont.labelCaps)
                    .tracking(AuraFont.trackingSafe(1.2))
            }
            .foregroundStyle(AuraTheme.primary)
            .padding(.horizontal, AuraTheme.Spacing.gutter)
            .padding(.vertical, 6)
            .background { Capsule().fill(AuraTheme.primary.opacity(0.10)) }
            .overlay { Capsule().strokeBorder(AuraTheme.primary.opacity(0.20), lineWidth: 1) }

            Text("Güvenli yapay zekâ modelleri")
                .font(AuraFont.headlineMedium)
                .tracking(AuraFont.headlineMediumTracking)
                .foregroundStyle(AuraTheme.onSurface)
                .multilineTextAlignment(.center)

            Text("Offline modda sesin telefondan hiç çıkmaz. Bunun için modeli bir kez indirmen gerekiyor — sonrasında internet olmadan da çalışır.")
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, AuraTheme.Spacing.stackSM)
    }

    // MARK: Kazanımlar

    private var benefits: some View {
        HStack(spacing: AuraTheme.Spacing.gutter) {
            benefit(icon: "airplane", title: String(localized: "Uçak Modu"), detail: String(localized: "Bağlantı olmadan çalışır"))
            benefit(icon: "lock.fill", title: String(localized: "Sıfır Sızıntı"), detail: String(localized: "Ses cihazdan çıkmaz"))
            benefit(icon: "cpu", title: String(localized: "Neural Engine"), detail: String(localized: "Cihazda hızlı çıkarım"))
        }
    }

    private func benefit(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(AuraTheme.primary)
            Text(title)
                .font(AuraFont.labelCaps)
                .tracking(AuraFont.labelCapsTracking)
                .foregroundStyle(AuraTheme.onSurface)
            Text(detail)
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, AuraTheme.Spacing.stackMD)
        .padding(.horizontal, AuraTheme.Spacing.stackSM)
        .glassSurface()
    }

    // MARK: Model listesi

    private var modelSection: some View {
        VStack(spacing: AuraTheme.Spacing.gutter) {
            HStack {
                AuraSectionTitle(String(localized: "Mevcut Modeller"))
                Spacer(minLength: 0)
                if viewModel.totalDiskBytes > 0 {
                    Text(OfflineModelManager.formatted(bytes: viewModel.totalDiskBytes))
                        .font(AuraFont.labelCaps)
                        .foregroundStyle(AuraTheme.onSurfaceVariant)
                }
            }

            ForEach(viewModel.rows) { row in
                modelCard(row)
            }
        }
    }

    private func modelCard(_ row: ModelDownloadViewModel.Row) -> some View {
        let isActive = row.state == .installed || row.isDownloading
        let tint: Color = isActive ? AuraTheme.primary : AuraTheme.onSurfaceVariant

        return VStack(spacing: AuraTheme.Spacing.gutter) {
            HStack(spacing: AuraTheme.Spacing.gutter) {
                ZStack {
                    Circle()
                        .fill(isActive ? AuraTheme.primary.opacity(0.10) : AuraTheme.surfaceContainerHigh)
                    Circle()
                        .strokeBorder(isActive ? AuraTheme.primary.opacity(0.30) : AuraTheme.hairline, lineWidth: 1)
                    Image(systemName: row.iconName)
                        .font(.system(size: 16))
                        .foregroundStyle(tint)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(row.title)
                            .font(AuraFont.bodyLarge.weight(.semibold))
                            .foregroundStyle(isActive ? AuraTheme.primary : AuraTheme.onSurface)
                        // `.failed` artık kalıcı olduğu için `== .available`
                        // koşulu rozeti sonsuza kadar gizliyordu; öneri geri
                        // çekilmiş gibi okunuyordu.
                        if row.isRecommended, row.state != .installed, !row.isDownloading {
                            Text("ÖNERİLEN")
                                .font(.system(.caption2, design: .default, weight: .bold))
                                .tracking(AuraFont.trackingSafe(0.5))
                                .foregroundStyle(AuraTheme.primary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background { Capsule().fill(AuraTheme.primary.opacity(0.12)) }
                        }
                    }
                    Text(row.subtitle)
                        .font(AuraFont.bodySmall)
                        .foregroundStyle(AuraTheme.onSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: AuraTheme.Spacing.stackSM)

                VStack(alignment: .trailing, spacing: 6) {
                    Text(ModelDownloadViewModel.Row.sizeLabel(megabytes: row.megabytes))
                        .font(AuraFont.digitMono)
                        .foregroundStyle(isActive ? AuraTheme.primary : AuraTheme.onSurfaceVariant)
                    actionControl(row)
                }
            }

            if case let .downloading(fraction) = row.state {
                progressBar(fraction)
            }
        }
        .padding(AuraTheme.Spacing.stackMD)
        .glassSurface(
            borderColor: isActive ? AuraTheme.primary.opacity(0.35) : AuraTheme.hairline
        )
    }

    @ViewBuilder
    private func downloadButton(
        _ row: ModelDownloadViewModel.Row,
        title: String,
        tint: Color
    ) -> some View {
        Button(title) { viewModel.download(row.kind) }
            .font(AuraFont.labelCaps)
            .foregroundStyle(tint)
            .padding(.horizontal, AuraTheme.Spacing.gutter)
            .padding(.vertical, 7)
            .background {
                RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                    .fill(AuraTheme.surfaceContainerHigh)
            }
            .overlay {
                RoundedRectangle(cornerRadius: AuraTheme.Radius.large, style: .continuous)
                    .strokeBorder(tint.opacity(0.30), lineWidth: 1)
            }
            .buttonStyle(.plain)
    }

    @ViewBuilder
    private func actionControl(_ row: ModelDownloadViewModel.Row) -> some View {
        switch row.state {
        case .available:
            downloadButton(row, title: String(localized: "İndir"), tint: AuraTheme.onSurface)

        case .failed(let reason):
            // Başarısızlık GÖRÜNÜR olmalı. Eskiden bu satır `.available` ile
            // aynı çiziliyordu: `RowState.failed(String)` içindeki sebep hiçbir
            // yerde okunmuyordu ve kullanıcının gördüğü tek iz, kapanınca
            // kaybolan tek seferlik bir uyarıydı.
            VStack(alignment: .trailing, spacing: 4) {
                downloadButton(row, title: String(localized: "TEKRAR DENE"), tint: AuraTheme.warning)
                Text(reason)
                    .font(AuraFont.labelCaps)
                    .foregroundStyle(AuraTheme.warning)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
                    .frame(maxWidth: 180, alignment: .trailing)
            }

        case .unsupported(let reason):
            // Düğme YOK: basılabilen ama her seferinde hata veren bir "İndir"
            // kullanıcıyı denemeye davet ederdi. Neden satırın içinde kalıcı.
            VStack(alignment: .trailing, spacing: 4) {
                Text(String(localized: "DESTEKLENMİYOR"))
                    .font(AuraFont.labelCaps)
                    .tracking(AuraFont.labelCapsTracking)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                Text(reason)
                    .font(AuraFont.labelCaps)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(3)
                    .frame(maxWidth: 180, alignment: .trailing)
            }
            .accessibilityElement(children: .combine)

        case .verifying:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .tint(AuraTheme.primary)
                Text("DOĞRULANIYOR")
                    .font(AuraFont.labelCaps)
                    .tracking(AuraFont.labelCapsTracking)
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
            }

        case .downloading:
            Button {
                viewModel.cancel(row.kind)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(AuraTheme.onSurfaceVariant)
                    .frame(width: 32, height: 32)
                    .background { Circle().fill(AuraTheme.surfaceContainerHigh) }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("İndirmeyi iptal et")

        case .installed:
            Menu {
                Button(role: .destructive) {
                    Task { await viewModel.remove(row.kind) }
                } label: {
                    Label("Modeli sil", systemImage: "trash")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                    Text("KURULU")
                        .font(AuraFont.labelCaps)
                        .tracking(AuraFont.labelCapsTracking)
                }
                .foregroundStyle(AuraTheme.primary)
                .padding(.horizontal, AuraTheme.Spacing.gutter)
                .padding(.vertical, 6)
                .background { Capsule().fill(AuraTheme.primary.opacity(0.10)) }
                .overlay { Capsule().strokeBorder(AuraTheme.primary.opacity(0.20), lineWidth: 1) }
            }
        }
    }

    private func progressBar(_ fraction: Double) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text("İndiriliyor…")
                    .font(AuraFont.labelCaps)
                    .tracking(AuraFont.labelCapsTracking)
                    .foregroundStyle(AuraTheme.primary)
                Spacer()
                Text("%\(Int((fraction * 100).rounded()))")
                    .font(AuraFont.digitMono)
                    .monospacedDigit()
                    .foregroundStyle(AuraTheme.primary)
            }

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(AuraTheme.surfaceContainerHigh)
                    Capsule()
                        .fill(AuraTheme.primaryContainer)
                        .frame(width: max(4, geometry.size.width * min(1, max(0, fraction))))
                        .auraGlow(AuraTheme.primaryContainer, radius: 8, opacity: 0.4)
                }
            }
            .frame(height: 8)
            .animation(.easeOut(duration: 0.25), value: fraction)
        }
    }
}

extension ModelDownloadViewModel.Row {
    /// 1.221 MB yerine "~1,2 GB": dört haneli megabayt okunmuyor.
    static func sizeLabel(megabytes: Int) -> String {
        guard megabytes >= 1_024 else { return String(localized: "~\(megabytes) MB") }
        let gigabytes = Double(megabytes) / 1_024
        return String(format: String(localized: "~%.1f GB"), gigabytes)
    }

    /// İndirme ya da doğrulama sürüyor.
    var isDownloading: Bool {
        if case .downloading = state { return true }
        if case .verifying = state { return true }
        return false
    }
}

#Preview {
    NavigationStack {
        ModelDownloadView()
    }
    .preferredColorScheme(.dark)
}
