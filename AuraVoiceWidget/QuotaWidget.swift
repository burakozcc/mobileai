//
//  QuotaWidget.swift
//  AuraVoiceWidget
//
//  Kalan dakikayı gösteren widget: ana ekran, kilit ekranı ve saat yüzü.
//
//  Uzantı kota mantığını YENİDEN HESAPLAMIYOR. Uygulama her tazelemede App
//  Group'a bir anlık görüntü yazıyor, widget yalnızca onu okuyor. Kota
//  kuralları (ücretsiz hediye, imzalı bilet, abonelik yenilemesi) tek yerde
//  kalsın diye — iki ayrı hesap iki farklı sayı gösterirdi.
//

import WidgetKit
import SwiftUI

// MARK: - Zaman çizelgesi

struct QuotaEntry: TimelineEntry, Sendable {
    let date: Date
    let snapshot: SharedQuotaSnapshot?

    /// Widget galerisindeki ve yükleme anındaki ÖRNEK görünüm.
    ///
    /// Yalnızca `placeholder(in:)` kullanıyor. Gerçek zaman çizelgesinde anlık
    /// görüntü yoksa bu değer GÖSTERİLMİYOR — uydurma bir "20 dakika" yazmak
    /// da "kota bitti" yazmak kadar yanlış olurdu; o durumu `DisplayState.unknown`
    /// karşılıyor.
    static let placeholder = QuotaEntry(
        date: Date(timeIntervalSince1970: 0),
        snapshot: SharedQuotaSnapshot(
            lane: .offline,
            offlineRemainingMinutes: 20,
            offlinePlanMinutes: 20,
            onlineRemainingMinutes: 10,
            onlinePlanMinutes: 10,
            updatedAt: Date(timeIntervalSince1970: 0),
            offlineAvailable: true
        )
    )
}

struct QuotaProvider: TimelineProvider {

    func placeholder(in context: Context) -> QuotaEntry {
        QuotaEntry.placeholder
    }

    func getSnapshot(in context: Context, completion: @escaping (QuotaEntry) -> Void) {
        completion(QuotaEntry(date: Date(), snapshot: SharedQuotaSnapshot.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaEntry>) -> Void) {
        let now = Date()
        let snapshot = SharedQuotaSnapshot.read()
        var entries = [QuotaEntry(date: now, snapshot: snapshot)]

        // Kota yalnızca kayıt işlendiğinde değişiyor; sık yenilemenin bütçesi
        // boşa gider. Uygulama tazeledikçe zaten `reloadAllTimelines` çağırıyor.
        let next = now.addingTimeInterval(60 * 60)

        // Dönem sınırına İKİNCİ bir giriş: anlık görüntü yalnızca uygulama
        // çalışırken yazılıyor ve uygulama kapalıyken yenileme anını kimse
        // bildirmiyor. Bu giriş olmasa widget, saatlik tazelemeye kadar bayat
        // "kota bitti"yi göstermeye devam ederdi. Saatlik sınırdan sonraya
        // düşse de ekleniyor: iOS yenilemeyi bütçe yüzünden geciktirebilir.
        if let renewal = snapshot?.nextRenewalAt, renewal > now {
            entries.append(QuotaEntry(date: renewal, snapshot: snapshot))
        }
        completion(Timeline(entries: entries, policy: .after(next)))
    }
}

// MARK: - Görünüm

struct QuotaWidgetView: View {

    @Environment(\.widgetFamily) private var family
    let entry: QuotaEntry

    /// Widget'ın neyi bildiği.
    ///
    /// Eskiden yalnızca iki hâl vardı ve anlık görüntü YOKKEN de "kota bitti"
    /// deniyordu: `nil` sıfır sayılıyor, düğme kilitleniyordu. Oysa `nil`
    /// verinin henüz yazılmadığı demek (uygulama Dashboard'u hiç tazelemedi ya
    /// da App Group yetkisi iki hedefte eşleşmiyor) — 20 dakikası olan
    /// kullanıcıya kalıcı olarak "kota bitti" deniyordu.
    private enum DisplayState {
        /// Anlık görüntü yok: sayı bilinmiyor.
        case unknown
        /// Anlık görüntü yazıldıktan sonra dönem sınırı geçti: gösterilecek
        /// sayı bayat, uygulama açılınca plan kovası yenilenecek.
        case renewed
        case value(SharedQuotaSnapshot)
    }

    private var state: DisplayState {
        guard let snapshot = entry.snapshot else { return .unknown }
        if snapshot.isRenewalDue(at: entry.date) { return .renewed }
        return .value(snapshot)
    }

    /// Sayı yerine gösterilen kısa metin — bilinmeyen ve yenilenmiş hâller için.
    private var neutralText: String {
        switch state {
        case .renewed: return String(localized: "Dakikaların yenilendi")
        case .unknown, .value: return String(localized: "Uygulamayı aç")
        }
    }

    private var minutes: Int {
        guard case let .value(snapshot) = state else { return 0 }
        return Int(snapshot.remainingMinutes.rounded(.down))
    }

    /// Ekrandaki sayı. Bilinmeyen değer için "0" değil tire: sıfır yazmak,
    /// bilmediğimiz bir şeyi "bitti" diye söylemek olurdu.
    private var minutesText: String {
        guard case .value = state else { return "—" }
        return "\(minutes)"
    }

    private var fraction: Double {
        guard case let .value(snapshot) = state else { return 0 }
        return snapshot.fraction
    }

    /// Yalnızca BİLİNEN bir boş bakiye "boş". Bilinmeyen ya da yenilenmiş
    /// hâlde kota bitti demek için elimizde bir veri yok.
    private var isEmpty: Bool {
        guard case let .value(snapshot) = state else { return false }
        return snapshot.isEmpty
    }

    private var hasValue: Bool {
        if case .value = state { return true }
        return false
    }

    /// Gösterilen sayının ait olduğu havuz. Etiketsiz bir rakam, kullanıcı
    /// modunu değiştirdiğinde sebepsiz zıplıyor gibi görünürdü.
    private var laneTitle: String { (entry.snapshot?.lane ?? .offline).title }
    /// Kayıt başlatılabilir mi.
    ///
    /// Yalnızca BİLİNEN boş kota düğmeyi kapatıyor. Bilinmeyen ya da
    /// yenilenmiş hâlde düğme açık: uygulama kaydı zaten kendi kota kapısından
    /// geçiriyor, widget'ın bayat ya da eksik veriyle kilitlemesine gerek yok.
    ///
    /// Model kapısı da burada YOK: bu düğme mod belirtmeyen bir istek
    /// gönderiyor ve model yalnızca Zero-Cloud için şart. Bulutta çalışan,
    /// modeli bilerek indirmemiş kullanıcı gri ve açıklamasız bir düğme
    /// görüyordu. Model eksikse uyarıyı uygulama kendi kapısında veriyor;
    /// Kontrol Merkezi düğmesi de modele bakmıyor.
    private var canRecord: Bool { !isEmpty }
    /// Bilinmeyen hâlde renk, bakiye dolu varsayılarak değil nötr seçiliyor.
    private var accent: Color {
        hasValue
            ? WidgetTheme.accent(for: fraction, isEmpty: isEmpty)
            : WidgetTheme.primary
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            circular
        case .accessoryRectangular:
            rectangular
        case .accessoryInline:
            if hasValue {
                Text("\(minutes) dk kayıt")
            } else {
                Text(neutralText)
            }
        default:
            small
        }
    }

    // MARK: Kilit ekranı — dairesel

    private var circular: some View {
        Gauge(value: fraction) {
            Image(systemName: "mic.fill")
        } currentValueLabel: {
            Text(minutesText)
        }
        .gaugeStyle(.accessoryCircularCapacity)
    }

    // MARK: Kilit ekranı — dikdörtgen

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("AuraVoice", systemImage: "mic.fill")
                .font(.caption2.weight(.semibold))
            Group {
                if !hasValue {
                    Text(neutralText)
                } else if isEmpty {
                    Text("Kota bitti")
                } else {
                    Text("\(minutes) dakika kaldı")
                }
            }
            .font(.headline)
            Text(laneTitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
            if hasValue {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
            }
        }
    }

    // MARK: Ana ekran — küçük

    private var small: some View {
        VStack(alignment: .leading, spacing: 10) {

            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .semibold))
                Text("AuraVoice")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(WidgetTheme.primary)

            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 2) {
                Text(minutesText)
                    .font(.system(size: 40, weight: .semibold, design: .rounded))
                    .foregroundStyle(isEmpty ? WidgetTheme.error : WidgetTheme.onSurface)
                    .contentTransition(.numericText())
                Group {
                    if !hasValue {
                        Text(neutralText)
                    } else if isEmpty {
                        Text("dakika kalmadı")
                    } else {
                        Text("dakika kaldı")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(WidgetTheme.onSurfaceVariant)
                Text(laneTitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(WidgetTheme.onSurfaceVariant.opacity(0.7))
            }

            // İnteraktif widget: uygulamayı açıp kayıt ekranını hazırlıyor.
            // Kaydı uzantı başlatamaz (mikrofon erişimi yok), o yüzden düğme
            // "başlat" değil "hazırla" işi yapıyor — kullanıcı kayıt ekranını
            // görüyor ve ne olduğunu biliyor.
            Button(intent: StartRecordingFromWidgetIntent()) {
                HStack(spacing: 5) {
                    Image(systemName: "mic.fill")
                    Text("Kaydet")
                }
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(canRecord ? accent : WidgetTheme.onSurfaceVariant.opacity(0.25), in: Capsule())
                .foregroundStyle(canRecord ? WidgetTheme.onPrimaryContainer : WidgetTheme.onSurfaceVariant)
            }
            .buttonStyle(.plain)
            .disabled(!canRecord)
        }
    }
}

// MARK: - Widget tanımı

struct AuraQuotaWidget: Widget {

    static let kind = "AuraQuotaWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: QuotaProvider()) { entry in
            QuotaWidgetView(entry: entry)
                .containerBackground(WidgetTheme.surface, for: .widget)
        }
        .configurationDisplayName("Kalan Dakika")
        .description("Kalan kayıt dakikanı gösterir, tek dokunuşla kayda başlar.")
        .supportedFamilies([
            .systemSmall,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline
        ])
    }
}
