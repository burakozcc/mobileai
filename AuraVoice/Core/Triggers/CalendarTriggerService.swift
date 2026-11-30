//
//  CalendarTriggerService.swift
//  AuraVoice
//
//  Cihaz takvimini YEREL olarak tarar. Hiçbir etkinlik verisi cihazdan çıkmaz.
//
//  Swift 6 notu: `EKEventStore` ve `EKEvent` Sendable değildir. Servis bir
//  `actor` olarak izole edildi ve dışarıya yalnızca Sendable DTO
//  (`MeetingCandidate`) verilir — böylece EventKit nesneleri aktör sınırını
//  hiç geçmez.
//

import Foundation
import EventKit

// MARK: - Sendable DTO

public struct MeetingCandidate: Identifiable, Hashable, Sendable, Codable {

    /// Yinelenen etkinliklerde `eventIdentifier` tüm tekrarlarda aynıdır;
    /// bu yüzden kimlik başlangıç zamanıyla birleştirilir.
    public let id: String
    public let eventIdentifier: String
    public let title: String
    public let startDate: Date
    public let endDate: Date
    /// Zoom / Teams / Meet bağlantısı tespit edildiyse true.
    public let isVirtual: Bool
    public let locationHint: String?
    /// Eşleşmeyi tetikleyen anahtar kelime (kullanıcıya "neden bildirim aldım" der).
    public let matchedKeyword: String

    public var durationMinutes: Int {
        max(1, Int(endDate.timeIntervalSince(startDate) / 60))
    }

    /// Henüz başlamamış ama 5 dakika içinde başlayacak.
    public var isImminent: Bool {
        let untilStart = startDate.timeIntervalSinceNow
        return untilStart > 0 && untilStart <= 300
    }

    public var isOngoing: Bool {
        let now = Date()
        return startDate <= now && endDate > now
    }

    public init(
        id: String,
        eventIdentifier: String,
        title: String,
        startDate: Date,
        endDate: Date,
        isVirtual: Bool,
        locationHint: String?,
        matchedKeyword: String
    ) {
        self.id = id
        self.eventIdentifier = eventIdentifier
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.isVirtual = isVirtual
        self.locationHint = locationHint
        self.matchedKeyword = matchedKeyword
    }
}

// MARK: - Eşleştirme (saf mantık — birim testlerle doğrulanır)

public enum MeetingKeywordMatcher {

    /// Başlıkta aranan tetikleyici kelimeler.
    public static let keywords: [String] = [
        "toplantı", "meeting", "sync", "1-on-1", "1:1", "one-on-one",
        "zoom", "teams", "meet", "görüşme", "standup", "stand-up",
        "retro", "review", "demo", "kickoff", "workshop", "mülakat",
        "interview", "call", "webinar", "sunum", "brief",
        // Kısa kelimeler artık yalnızca TAM KELİME olarak eşleşiyor (bkz.
        // `wholeWordKeywords`); eskiden alt dize olarak yakaladıkları meşru
        // uzun biçimler bu yüzden kendi girişleriyle duruyor. Yoksa
        // "Sprint Retrospective" ya da "Daily briefing" sessizce kaçardı.
        "retrospective", "retrospektif", "briefing", "debrief", "meetup",

        // Uygulama sekiz dilde yayınlanıyor; bu liste yalnızca Türkçe ve
        // İngilizce olduğu sürece "Reunión de equipo" ya da "产品会议"
        // başlıklı bir etkinlik HİÇ algılanmıyordu.
        //
        // Boşlukla ayrılmayan yazılarda (aşağıdaki Çince, Arapça, Hintçe,
        // Bengalce girişler) eşleşme hâlâ kelime sınırı kontrol etmeyen bir
        // ALT DİZE araması; bu yüzden o dillerde kısa ve genel kelimeler
        // bilerek dışarıda bırakıldı: yanlış pozitif, alakasız bir etkinlik
        // için kayıt bildirimi göndermek demek ve bu, kaçırılan toplantıdan
        // daha rahatsız edici. Örneğin Çince 站会 (ayakta toplantı) elendi,
        // çünkü 网站会话 ("web sitesi oturumu") içinde alt dize olarak geçiyor.
        // İspanyolca
        "comite", "consejo de administracion", "entrevista", "junta directiva",
        "reunion", "videoconferencia", "videollamada",
        // Fransızca
        "assemblee", "codir", "conference", "entrevue", "point hebdo",
        // Çince
        "会议", "例会", "开会", "晨会", "洽谈", "访谈", "评审", "面试", "面谈",
        // Arapça
        "اجتماع", "مؤتمر", "مقابلة", "مكالمة", "مناقشة", "ندوة",
        // Hintçe
        "इंटरव्यू", "चर्चा", "बैठक", "मीटिंग", "साक्षात्कार",
        // Bengalce
        "ইন্টারভিউ", "ওয়েবিনার", "কনফারেন্স", "কর্মশালা", "বৈঠক", "মিটিং", "সাক্ষাৎকার",
        "সেমিনার"
    ]

    /// Yalnızca TAM KELİME olarak (ya da sonuna çoğul "s" almış hâliyle)
    /// eşleşen anahtar kelimeler.
    ///
    /// Diğer Latin harfli kelimeler kelime BAŞINDA aranıyor ve devamına izin
    /// veriyor, çünkü Türkçe sondan eklemeli ("toplantısı", "sunumu") ve
    /// çoğullar ("reuniones", "interviews") kaçmamalı. Buradaki kısa
    /// kelimelerde aynı serbestlik yanlış pozitif üretiyordu: "call" →
    /// "Calle Mayor" (İspanyolca sokak), "demo" → "Democracy", "brief" →
    /// "Briefly", "1:1" → "1:15". Bu bildirimler zamana duyarlı olduğu için
    /// Odaklanma modunu da deliyor; yanlış olanı pahalı.
    public static let wholeWordKeywords: Set<String> = [
        "call", "meet", "demo", "sync", "retro", "brief", "teams", "zoom",
        "codir", "1:1", "1-on-1"
    ]

    /// Sanal toplantı bağlantısı arayan alan adları.
    public static let virtualHosts: [String] = [
        "zoom.us", "teams.microsoft.com", "meet.google.com", "webex.com",
        "whereby.com", "gotomeeting.com", "bluejeans.com", "chime.aws", "slack.com"
    ]

    /// Türkçe harfleri ASCII karşılıklarına indirger: "TOPLANTI" ≡ "toplantı".
    ///
    /// `.diacriticInsensitive` tek başına yetmiyor: 'ı' (U+0131) ayrıştırılabilir
    /// bir karakter değil, dolayısıyla Unicode aksan kaldırma onu 'i' yapmaz.
    /// Türkçe'ye özel eşleme bu yüzden elle yapılıyor; ardından kalan aksanlar
    /// (é, ñ …) için standart katlama uygulanıyor.
    public static func normalize(_ text: String) -> String {
        let turkishFolding: [Character: Character] = [
            "ı": "i", "İ": "i", "I": "i",
            "ş": "s", "Ş": "s",
            "ğ": "g", "Ğ": "g",
            "ü": "u", "Ü": "u",
            "ö": "o", "Ö": "o",
            "ç": "c", "Ç": "c"
        ]
        let mapped = String(text.map { turkishFolding[$0] ?? $0 })
        // Türkçe locale'de "I".lowercased() → "ı" olur; yukarıda zaten
        // çözdüğümüz için burada POSIX locale kullanmak doğru davranışı verir.
        return mapped.folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    /// Başlıkta geçen ilk tetikleyici kelimeyi döner.
    ///
    /// Latin harfli anahtar kelimeler KELİME SINIRINDA aranır. Eskiden hepsi
    /// düz alt dize aramasıydı ve "Recall" içindeki "call", "Async" içindeki
    /// "sync", "Preview" içindeki "review" alakasız etkinliklere kayıt
    /// hatırlatması planlıyordu.
    ///
    /// Boşlukla ayrılmayan ya da ön ek alan yazılarda (Çince, Arapça, Hintçe,
    /// Bengalce) alt dize araması bilerek korunuyor: Arapça "الاجتماع"
    /// (belirli takıyla "toplantı") ancak böyle yakalanıyor.
    public static func matchedKeyword(inTitle title: String) -> String? {
        let haystack = normalize(title)
        guard !haystack.isEmpty else { return nil }
        let haystackCharacters = Array(haystack)

        return keywords.first { keyword in
            let needle = normalize(keyword)
            guard usesWordBoundaries(needle) else {
                return haystack.contains(needle)
            }
            return containsWord(
                Array(needle),
                in: haystackCharacters,
                wholeWord: wholeWordKeywords.contains(keyword)
            )
        }
    }

    /// Anahtar kelime kelime sınırıyla mı aranmalı? Normalize edilmiş Latin
    /// harfli girişlerin hepsi ASCII'ye iniyor; ASCII harf ya da rakam içeren
    /// giriş boşlukla ayrılan bir yazıya aittir.
    static func usesWordBoundaries(_ needle: String) -> Bool {
        needle.contains { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Kelime sınırı sayılMAYAN karakter: önünde/arkasında durduğunda
    /// eşleşmeyi "başka bir kelimenin parçası" yapan harf ya da rakam.
    ///
    /// CJK karakterleri bilerek sınır sayılıyor: o yazılarda Latin kelimeler
    /// boşluksuz yazılır ("和客户Zoom沟通") ve komşu ideogram kelimenin
    /// devamı değildir. U+2E80 CJK bloklarının başlangıcı.
    private static func isWordCharacter(_ character: Character) -> Bool {
        guard character.isLetter || character.isNumber else { return false }
        guard let scalar = character.unicodeScalars.first else { return false }
        return scalar.value < 0x2E80
    }

    /// `needle`, `haystack` içinde bir kelimenin BAŞINDA geçiyor mu?
    /// `wholeWord` ise kelimenin orada bitmesi de (ya da yalnızca çoğul "s"
    /// almış olması) şart.
    ///
    /// İlk bulunan yerde durmuyor: "Recall call" başlığında ilk "call" bir
    /// kelimenin ortasında, ikincisi gerçek eşleşme.
    static func containsWord(_ needle: [Character], in haystack: [Character], wholeWord: Bool) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }

        for start in 0...(haystack.count - needle.count) {
            if start > 0, isWordCharacter(haystack[start - 1]) { continue }

            let end = start + needle.count
            guard haystack[start..<end].elementsEqual(needle) else { continue }
            guard wholeWord else { return true }

            if end == haystack.count || !isWordCharacter(haystack[end]) { return true }

            // "calls", "demos": çoğul eki kelimeyi başka bir kelime yapmıyor.
            // Yalnızca tek "s" — "calles" (İspanyolca sokaklar) geçmemeli.
            let afterPlural = end + 1
            if haystack[end] == "s",
               afterPlural == haystack.count || !isWordCharacter(haystack[afterPlural]) {
                return true
            }
        }
        return false
    }

    /// Verilen metinlerden herhangi birinde video konferans bağlantısı arar.
    public static func virtualHost(in sources: [String?]) -> String? {
        for source in sources.compactMap({ $0 }) {
            let lowered = source.lowercased()
            if let host = virtualHosts.first(where: { lowered.contains($0) }) {
                return host
            }
        }
        return nil
    }
}

// MARK: - Servis

public actor CalendarTriggerService {

    public static let shared = CalendarTriggerService()

    private let eventStore = EKEventStore()

    public init() {}

    // MARK: İzin

    public nonisolated var authorizationStatus: EKAuthorizationStatus {
        EKEventStore.authorizationStatus(for: .event)
    }

    public nonisolated var hasAccess: Bool {
        authorizationStatus == .fullAccess
    }

    @discardableResult
    public func requestAccess() async -> Bool {
        if EKEventStore.authorizationStatus(for: .event) == .fullAccess { return true }
        return (try? await eventStore.requestFullAccessToEvents()) ?? false
    }

    // MARK: Tarama

    /// İzin ister ve önümüzdeki `hours` saat içindeki toplantı adaylarını döner.
    public func requestAccessAndScanUpcomingMeetings(withinHours hours: Int = 12) async -> [MeetingCandidate] {
        guard await requestAccess() else { return [] }
        return upcomingMeetings(withinHours: hours)
    }

    /// İzin istemeden tarar (izin yoksa boş döner).
    public func upcomingMeetings(withinHours hours: Int = 12) -> [MeetingCandidate] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }

        let now = Date()
        // Devam eden toplantıları da yakalamak için 1 saat geriden başla.
        let windowStart = Calendar.current.date(byAdding: .hour, value: -1, to: now) ?? now
        let windowEnd = Calendar.current.date(byAdding: .hour, value: hours, to: now) ?? now

        let predicate = eventStore.predicateForEvents(withStart: windowStart, end: windowEnd, calendars: nil)

        return eventStore.events(matching: predicate)
            .filter { !$0.isAllDay && $0.status != .canceled }
            .compactMap(Self.makeCandidate(from:))
            .filter { $0.endDate > now }
            .sorted { $0.startDate < $1.startDate }
    }

    /// Belirli bir etkinliğin hâlâ takvimde ve aynı saatte olup olmadığını doğrular
    /// (bildirim gönderilmeden önce "iptal edilmiş toplantı" kontrolü).
    public func isStillValid(_ candidate: MeetingCandidate) -> Bool {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess,
              let event = eventStore.event(withIdentifier: candidate.eventIdentifier)
        else { return false }
        return event.status != .canceled && abs(event.startDate.timeIntervalSince(candidate.startDate)) < 60
    }

    // MARK: Eşleştirme

    private static func makeCandidate(from event: EKEvent) -> MeetingCandidate? {
        guard let start = event.startDate, let end = event.endDate else { return nil }
        let rawTitle = event.title ?? ""

        let virtualLink = MeetingKeywordMatcher.virtualHost(in: [
            event.url?.absoluteString, event.location, event.notes
        ])
        let keyword = MeetingKeywordMatcher.matchedKeyword(inTitle: rawTitle)

        // Başlıkta anahtar kelime yoksa ama sanal toplantı bağlantısı varsa da tetikle.
        guard let matched = keyword ?? (virtualLink != nil ? "video-link" : nil) else { return nil }

        return MeetingCandidate(
            id: "\(event.eventIdentifier ?? UUID().uuidString)#\(Int(start.timeIntervalSince1970))",
            eventIdentifier: event.eventIdentifier ?? UUID().uuidString,
            title: rawTitle.isEmpty ? String(localized: "İsimsiz Toplantı") : rawTitle,
            startDate: start,
            endDate: end,
            isVirtual: virtualLink != nil,
            locationHint: virtualLink ?? event.location,
            matchedKeyword: matched
        )
    }
}
