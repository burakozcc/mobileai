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
    /// da "kota bitti" yazmak kadar yanlış olurdu; o durumu
    /// `QuotaWidgetState.unknown` karşılıyor.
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

        // Dönem sınırına ve bayatlık sınırına AYRI girişler: anlık görüntü
        // yalnızca uygulama çalışırken yazılıyor ve uygulama kapalıyken bu
        // anları kimse bildirmiyor. Bu girişler olmasa widget, bir sonraki
        // tazelemeye kadar bayat "kota bitti"yi göstermeye devam ederdi.
        // Saatlik sınırdan sonraya düşseler de ekleniyorlar: iOS yenilemeyi
        // bütçe yüzünden geciktirebilir.
        for boundary in snapshot?.displayBoundaries(after: now) ?? [] {
            entries.append(QuotaEntry(date: boundary, snapshot: snapshot))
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
    /// kullanıcıya kalıcı olarak "kota bitti" deniyordu. Karar artık ortak
    /// dosyadaki `QuotaWidgetState`te ve orada birim testli.
    private var state: QuotaWidgetState {
        QuotaWidgetState(snapshot: entry.snapshot, at: entry.date)
    }

    /// Sayı yerine gösterilen kısa metin — bilinmeyen ve yenilenmiş hâller için.
    private var neutralText: String {
        switch state {
        case .renewed: return String(localized: "Dakikaların yenilendi")
        case .unknown, .known: return String(localized: "Uygulamayı aç")
        }
    }

    private var minutes: Int {
        guard let snapshot = state.snapshot else { return 0 }
        return Int(snapshot.remainingMinutes.rounded(.down))
    }

    /// Ekrandaki sayı. Bilinmeyen değer için "0" değil tire: sıfır yazmak,
    /// bilmediğimiz bir şeyi "bitti" diye söylemek olurdu.
    private var minutesText: String {
        guard hasValue else { return "—" }
        return "\(minutes)"
    }

    private var fraction: Double {
        state.snapshot?.fraction ?? 0
    }

    /// Verinin SÖYLEDİĞİ boşluk ("dakika kalmadı" metni için). Bayat olsa da
    /// sayı neyse metin onu söylüyor; bayatlığı ayrı satır belli ediyor.
    private var isEmpty: Bool {
        state.snapshot?.isEmpty ?? false
    }

    /// Kırmızı ve kilit yalnızca GÜNCEL olduğu bilinen boş bakiyede.
    private var isConfirmedEmpty: Bool { state.isConfirmedEmpty }

    private var isStale: Bool { state.isStale }

    private var hasValue: Bool { state.snapshot != nil }

    /// Gösterilen sayının ait olduğu havuz. Etiketsiz bir rakam, kullanıcı
    /// modunu değiştirdiğinde sebepsiz zıplıyor gibi görünürdü.
    private var laneTitle: String { (entry.snapshot?.lane ?? .offline).title }
    /// Kayıt başlatılabilir mi.
    ///
    /// Yalnızca GÜNCEL olduğu bilinen boş kota düğmeyi kapatıyor. Bilinmeyen,
    /// yenilenmiş ya da bayat hâlde düğme açık: uygulama kaydı zaten kendi
    /// kota kapısından geçiriyor, widget'ın bayat ya da eksik veriyle
    /// kilitlemesine gerek yok.
    ///
    /// Model kapısı da burada YOK: bu düğme mod belirtmeyen bir istek
    /// gönderiyor ve model yalnızca Zero-Cloud için şart. Bulutta çalışan,
    /// modeli bilerek indirmemiş kullanıcı gri ve açıklamasız bir düğme
    /// görüyordu. Model eksikse uyarıyı uygulama kendi kapısında veriyor;
    /// Kontrol Merkezi düğmesi de modele bakmıyor.
    private var canRecord: Bool { state.canRecord }
    /// Bilinmeyen ya da bayat hâlde renk, bakiye hakkında bir şey
    /// söylemeyen nötr ton: bayat bir "az kaldı" kırmızısı da yanlış alarm.
    private var accent: Color {
        hasValue && !isStale
            ? WidgetTheme.accent(for: fraction, isEmpty: isConfirmedEmpty)
            : WidgetTheme.primary
    }

    /// Büyük sayının rengi: kırmızı yalnızca güncel boş bakiyede, bayat
    /// sayı soluk (okunuyor ama "şu an" iddiası taşımıyor).
    private var numberColor: Color {
        if isConfirmedEmpty { return WidgetTheme.error }
        return isStale ? WidgetTheme.onSurfaceVariant : WidgetTheme.onSurface
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            circular
        case .accessoryRectangular:
            rectangular
        case .accessoryInline:
            if !hasValue {
                Text(neutralText)
            } else if isStale {
                Text("\(minutes) dk · güncel değil")
            } else {
                Text("\(minutes) dk kayıt")
            }
        default:
            small
        }
    }

    // MARK: Kilit ekranı — dairesel

    /// Dairesel alanda metne yer yok; bayatlık simgeyle belli ediliyor.
    private var circular: some View {
        Gauge(value: fraction) {
            Image(systemName: isStale ? "clock.arrow.circlepath" : "mic.fill")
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
            // Bayatken havuz adının yerine bu satır geliyor: kilit ekranında
            // dördüncü satıra yer yok ve "hangi havuz"dan önce "bu sayı eski"
            // bilinmeli.
            Group {
                if isStale {
                    Text("Güncel değil")
                } else {
                    Text(laneTitle)
                }
            }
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
                    .foregroundStyle(numberColor)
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
                // Bayatlık, havuz adının satırında ve ondan daha belirgin
                // renkte: düğmeye basmadan önce görülmesi gereken bilgi.
                Group {
                    if isStale {
                        Text("Güncel değil")
                            .foregroundStyle(WidgetTheme.error)
                    } else {
                        Text(laneTitle)
                            .foregroundStyle(WidgetTheme.onSurfaceVariant.opacity(0.7))
                    }
                }
                .font(.system(size: 10, weight: .medium))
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
