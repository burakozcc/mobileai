//
//  NotesListView.swift
//  AuraVoice
//
//  Notlar sekmesi. Mockup setinde bu ekran yoktu — sekme çubuğu onu
//  gerektirdiği için mevcut tasarım dilinden türetildi: aynı cam kart,
//  aynı `label-caps` bölüm başlıkları, aynı boşluk ritmi.
//

import SwiftUI

@MainActor
@Observable
public final class NotesListViewModel {

    /// Bir seferde yüklenen not sayısı. "Daha fazla" bunu bir dilim artırır.
    public static let pageSize = 200

    public private(set) var notes: [NoteSummary] = []
    /// Arşivdeki toplam not sayısı (sınırsız sayım).
    public private(set) var totalCount = 0
    public private(set) var isLoading = false
    public var searchText = ""
    public var modeFilter: ProcessingMode?
    public var errorMessage: String?

    /// Depoda yapılmış son aramanın sonucu ve hangi sorgu için yapıldığı.
    private var searchResultKey: SearchKey?
    public private(set) var searchResults: [NoteSummary] = []
    /// Yüklenecek en çok not (liste ya da arama sonucu).
    public private(set) var visibleLimit = NotesListViewModel.pageSize

    @ObservationIgnored private let repository: any NoteRepository

    public init(repository: any NoteRepository = DatabaseManager.shared) {
        self.repository = repository
    }

    /// Aramayı tanımlayan değer: sorgu ve mod filtresi. Görünüm bunu
    /// `.task(id:)` ile izleyip değiştiğinde depoda yeniden arıyor.
    public struct SearchKey: Equatable, Sendable {
        public let needle: String
        public let mode: ProcessingMode?

        /// Süzgeç yoksa depoya gitmeye gerek yok; düz liste yeterli.
        public var isActive: Bool { !needle.isEmpty || mode != nil }
    }

    public var searchKey: SearchKey {
        SearchKey(needle: NoteSearch.needle(for: searchText), mode: modeFilter)
    }

    /// Arama ve mod filtresi uygulanmış liste.
    ///
    /// Arama DEPODA yapılıyor: eskiden yalnızca `all()` ile gelen en yeni 500
    /// not bellekte süzülüyordu ve daha eski bir notu ne liste ne arama
    /// gösteriyordu. Depo sonucu gelene kadar (yazarken) yüklü notlar aynı
    /// kuralla (`NoteSearch`) anında süzülüyor; sonuç gelince yerine geçiyor.
    public var filtered: [NoteSummary] {
        let key = searchKey
        guard key.isActive else { return notes }

        if searchResultKey == key {
            return searchResults
        }

        return notes.filter { note in
            if let mode = key.mode, note.mode != mode { return false }
            return NoteSearch.matches(note, needle: key.needle)
        }
    }

    /// Ekranda olmayan, yüklenebilecek not var mı.
    public var canLoadMore: Bool {
        let key = searchKey
        if key.isActive {
            // Arama tam `visibleLimit` sonuç döndürdüyse arkasında daha fazlası
            // olabilir; daha azını döndürdüyse hepsi bu.
            return searchResultKey == key && searchResults.count >= visibleLimit
        }
        return notes.count < totalCount
    }

    /// Tarihe göre gruplanmış bölümler.
    public var sections: [(title: String, notes: [NoteSummary])] {
        let calendar = Calendar.current
        let now = Date()

        var today: [NoteSummary] = []
        var thisWeek: [NoteSummary] = []
        var older: [NoteSummary] = []

        for note in filtered {
            if calendar.isDateInToday(note.createdAt) {
                today.append(note)
            } else if let days = calendar.dateComponents([.day], from: note.createdAt, to: now).day, days < 7 {
                thisWeek.append(note)
            } else {
                older.append(note)
            }
        }

        return [
            (String(localized: "Bugün"), today),
            (String(localized: "Bu Hafta"), thisWeek),
            (String(localized: "Daha Eski"), older)
        ].filter { !$0.1.isEmpty }
    }

    /// Listeyi (ve süren bir arama varsa sonuçlarını) depodan yeniden okur.
    ///
    /// Ekran her göründüğünde çağrılıyor, detaydan dönüş dahil: detayda
    /// işaretlenen görev ya da yeniden işlenen not, listedeki kopyayı
    /// bayatlatıyor ve o kopya bir sonraki açılışta detaya veriliyordu.
    public func refresh() async {
        isLoading = true
        defer { isLoading = false }
        do {
            notes = try await repository.page(offset: 0, limit: visibleLimit)
            totalCount = try await repository.count()
        } catch {
            errorMessage = String(localized: "Kayıtlar okunamadı: \(error.localizedDescription)")
        }
        if searchKey.isActive {
            await search()
        }
    }

    /// Geçerli sorguyu bütün arşivde arar.
    public func search() async {
        let key = searchKey
        guard key.isActive else {
            searchResultKey = nil
            searchResults = []
            return
        }
        do {
            let results = try await repository.search(
                matching: searchText,
                mode: key.mode,
                limit: visibleLimit
            )
            // Beklerken sorgu değiştiyse bu sonuç artık başka bir soruya ait.
            guard searchKey == key else { return }
            searchResults = results
            searchResultKey = key
        } catch {
            errorMessage = String(localized: "Kayıtlar okunamadı: \(error.localizedDescription)")
        }
    }

    /// Bir dilim daha yükler.
    public func loadMore() async {
        visibleLimit += Self.pageSize
        await refresh()
    }

    public func delete(_ note: NoteSummary) async {
        do {
            // Dönen liste `all()`'ın üst sınırlı dilimi; ekranın kendi
            // dilimiyle karışmasın diye yeniden okunuyor.
            _ = try await repository.delete(id: note.id)
            searchResults.removeAll { $0.id == note.id }
            await refresh()
        } catch {
            errorMessage = String(localized: "Not silinemedi: \(error.localizedDescription)")
        }
    }
}

// MARK: - Görünüm

public struct NotesListView: View {

    @State private var viewModel = NotesListViewModel()

    public init() {}

    public var body: some View {
        NavigationStack {
            ZStack {
                AuraTheme.background.ignoresSafeArea()

                ScrollView {
                    LazyVStack(spacing: AuraTheme.Spacing.stackLG, pinnedViews: []) {
                        searchField
                        modeFilterRow

                        if viewModel.sections.isEmpty {
                            emptyState
                                .padding(.top, AuraTheme.Spacing.stackLG)
                        } else {
                            ForEach(viewModel.sections, id: \.title) { section in
                                VStack(spacing: AuraTheme.Spacing.stackSM) {
                                    AuraSectionTitle(section.title)
                                    ForEach(section.notes) { note in
                                        NavigationLink {
                                            NoteDetailView(note: note)
                                        } label: {
                                            AuraNoteCard(note: note, showsModeBadge: true)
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

                            if viewModel.canLoadMore {
                                loadMoreButton
                            }
                        }

                        // Sekme çubuğunun altında kalan boşluk.
                        Color.clear.frame(height: 96)
                    }
                    .padding(.horizontal, AuraTheme.Spacing.screenMargin)
                    .padding(.top, AuraTheme.Spacing.stackMD)
                }
                .scrollIndicators(.hidden)
                .refreshable { await viewModel.refresh() }
            }
            // Görev yığının KÖKÜNE bağlı: detaydan geri dönüşte de çalışıyor.
            // Eskiden NavigationStack'in kendisine bağlıydı ve push/pop onu
            // tetiklemiyordu; liste bayat kalıyor, bayat kopya detaya geri
            // veriliyordu.
            .task { await viewModel.refresh() }
            // Yazarken her tuşta depoya gitmemek için kısa bekleme; sorgu
            // değişince önceki görev iptal ediliyor.
            .task(id: viewModel.searchKey) {
                guard viewModel.searchKey.isActive else { return }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                await viewModel.search()
            }
            .navigationTitle("Notlar")
            .navigationBarTitleDisplayMode(.large)
        }
        .tint(AuraTheme.primary)
    }

    private var loadMoreButton: some View {
        Button {
            Task { await viewModel.loadMore() }
        } label: {
            Text(String(localized: "Daha fazla göster"))
                .font(AuraFont.labelCaps)
                .tracking(AuraFont.labelCapsTracking)
                .foregroundStyle(AuraTheme.onSurface)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .buttonStyle(.plain)
        .glassSurface()
    }

    // MARK: Arama

    private var searchField: some View {
        HStack(spacing: AuraTheme.Spacing.stackSM) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(AuraTheme.onSurfaceVariant)

            TextField("Notlarda ara", text: $viewModel.searchText)
                .font(AuraFont.bodyLarge)
                .foregroundStyle(AuraTheme.onSurface)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            if !viewModel.searchText.isEmpty {
                Button {
                    viewModel.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(AuraTheme.onSurfaceVariant)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Aramayı temizle")
            }
        }
        .padding(.horizontal, AuraTheme.Spacing.stackMD)
        .frame(height: 44)
        .glassSurface(cornerRadius: AuraTheme.Radius.extraLarge)
    }

    // MARK: Mod filtresi

    private var modeFilterRow: some View {
        HStack(spacing: AuraTheme.Spacing.stackSM) {
            filterChip(title: String(localized: "Tümü"), isActive: viewModel.modeFilter == nil, tint: AuraTheme.onSurfaceVariant) {
                viewModel.modeFilter = nil
            }
            ForEach(ProcessingMode.allCases) { mode in
                filterChip(
                    title: mode.title,
                    isActive: viewModel.modeFilter == mode,
                    tint: AuraTheme.accent(for: mode)
                ) {
                    viewModel.modeFilter = viewModel.modeFilter == mode ? nil : mode
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func filterChip(
        title: String,
        isActive: Bool,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(AuraFont.labelCaps)
                .tracking(AuraFont.labelCapsTracking)
                .foregroundStyle(isActive ? tint : AuraTheme.onSurfaceVariant)
                .padding(.horizontal, AuraTheme.Spacing.gutter)
                .padding(.vertical, 7)
                .background {
                    Capsule(style: .continuous)
                        .fill(isActive ? tint.opacity(0.10) : AuraTheme.surfaceContainer)
                }
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(isActive ? tint.opacity(0.20) : AuraTheme.hairline, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
    }

    // MARK: Boş durum

    private var emptyState: some View {
        VStack(spacing: AuraTheme.Spacing.gutter) {
            Image(systemName: viewModel.searchText.isEmpty ? "waveform.badge.mic" : "magnifyingglass")
                .font(.system(size: 34))
                .foregroundStyle(AuraTheme.primary.opacity(0.7))

            Text(viewModel.searchText.isEmpty ? String(localized: "Henüz kayıt yok") : String(localized: "Sonuç bulunamadı"))
                .font(AuraFont.headlineMedium)
                .tracking(AuraFont.headlineMediumTracking)
                .foregroundStyle(AuraTheme.onSurface)

            Text(viewModel.searchText.isEmpty
                 ? String(localized: "Panel sekmesindeki kayıt butonuyla ilk toplantını kaydet.")
                 : String(localized: "Farklı bir kelime dene ya da filtreyi kaldır."))
                .font(AuraFont.bodySmall)
                .foregroundStyle(AuraTheme.onSurfaceVariant)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(AuraTheme.Spacing.stackLG)
        .glassSurface()
    }
}

#Preview {
    NotesListView()
}
