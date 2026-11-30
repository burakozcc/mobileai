//
//  TetikleyiciTests.swift
//  AuraVoiceTests
//
//  Tetikleyici katmanının sistem servisine dokunmayan kuralları: anahtar
//  kelimede kelime sınırı, bildirim kimlikleri, hatırlatma gecikmesi ve
//  görüşme ipucu defteri.
//
//  Buradaki her test denetimde bulunan gerçek bir kusuru sabitliyor.
//  `UNUserNotificationCenter` ve `CXCallObserver` simülatör testinde
//  sürülemediği için kararlar saf fonksiyonlara çıkarıldı; sınanan onlar.
//

import Testing
import Foundation
@testable import AuraVoice

// MARK: - Anahtar kelimede kelime sınırı

@Suite("Tetikleyici: anahtar kelimede kelime sınırı")
struct TetikleyiciKeywordBoundaryTests {

    @Test("Kısa kelimeyi yalnızca İÇEREN başlık toplantı sayılmaz", arguments: [
        // İspanyolca "calle" = sokak; uygulama İspanyolca yayınlanıyor.
        "Dentista - Calle Mayor 5",
        "Democracy lecture",
        "Demolición del muro",
        "Recall notice",
        "Async work block",
        "Movie preview",
        "Steamship tour",
        "Retrofit kitchen",
        "Briefly check mail",
        // Saat, "1:1" görüşmesi değildir.
        "Lunch 1:15",
        "Lunch 11:15",
        "Codirection du film"
    ])
    func ignoresKeywordInsideAnotherWord(title: String) {
        let match = MeetingKeywordMatcher.matchedKeyword(inTitle: title)
        #expect(match == nil, "yanlış pozitif: '\(title)' -> \(match ?? "?")")
    }

    @Test("Kısa kelime tam kelime ya da çoğul olarak eşleşir", arguments: zip(
        [
            "Call with Ana",
            "Customer calls",
            // İlk "call" bir kelimenin ortasında; arama orada durmamalı.
            "Recall call",
            "Product demo",
            "Team sync-up",
            "Google Meet",
            "Ali ile 1:1",
            "Zoom'da görüşme"
        ],
        ["call", "call", "call", "demo", "sync", "meet", "1:1", "zoom"]
    ))
    func matchesShortKeywordAsWholeWord(title: String, expected: String) {
        #expect(MeetingKeywordMatcher.matchedKeyword(inTitle: title) == expected)
    }

    @Test("Uzun kelimeler ek ve çoğul almış hâliyle de eşleşir", arguments: zip(
        [
            // Türkçe sondan eklemeli: tam kelime şartı bunları kaçırırdı.
            "Proje toplantısı",
            "Müşteri sunumu",
            "Reuniones de equipo",
            "Client interviews",
            // Eskiden "retro" / "brief" alt dizesiyle yakalanıyordu; kısa
            // kelimeler tam kelimeye çekilince kendi girişleri gerekti.
            "Sprint Retrospective",
            "Daily briefing"
        ],
        ["toplantı", "sunum", "reunion", "interview", "retrospective", "briefing"]
    ))
    func matchesLongKeywordWithSuffix(title: String, expected: String) {
        #expect(MeetingKeywordMatcher.matchedKeyword(inTitle: title) == expected)
    }

    @Test("Çince metne bitişik yazılan Latin kelime eşleşir")
    func cjkNeighbourIsAWordBoundary() {
        // Çincede kelimeler boşlukla ayrılmıyor; komşu ideogram "Zoom"
        // kelimesinin devamı değil.
        #expect(MeetingKeywordMatcher.matchedKeyword(inTitle: "和客户Zoom沟通") == "zoom")
    }

    @Test("Arapça belirli takı almış kelime hâlâ alt dize olarak eşleşir")
    func arabicKeepsSubstringMatching() {
        // "الاجتماع" = "ال" takısı + "اجتماع". Kelime sınırı Arapçaya
        // uygulansaydı bu başlık kaçardı.
        #expect(MeetingKeywordMatcher.matchedKeyword(inTitle: "الاجتماع الأسبوعي") != nil)
    }

    @Test("Tam kelime listesindeki her giriş anahtar kelime listesinde de var")
    func wholeWordKeywordsAreRealKeywords() {
        // Listede yazım hatası olursa o kelime sessizce "kelime başında
        // eşleş" kuralına döner ve "Calle Mayor" yine toplantı sayılır.
        #expect(MeetingKeywordMatcher.wholeWordKeywords.isSubset(of: MeetingKeywordMatcher.keywords))
    }
}

// MARK: - Bildirim kimlikleri

@Suite("Tetikleyici: bildirim kimlikleri")
struct TetikleyiciNotificationIdentifierTests {

    @Test("Senkron erteleme bildirimini bayat saymaz")
    func syncKeepsSnooze() {
        // Kusurun birebir senaryosu: asıl hatırlatma teslim edildi (artık
        // bekleyenlerde değil), kullanıcı "5 dk Ertele" dedi, Dashboard
        // hemen senkronu koşturdu. Toplantı hâlâ takvimde.
        let snooze = NotificationManager.snoozeIdentifier(forMeetingID: "EVT-1#1800000000")
        #expect(snooze == "aura.snooze.EVT-1#1800000000")

        let stale = NotificationManager.staleMeetingIdentifiers(
            pending: [snooze],
            desired: ["aura.meeting.EVT-1#1800000000"]
        )
        #expect(stale.isEmpty)
    }

    @Test("Senkron yalnızca takvimde karşılığı kalmayan hatırlatmayı siler")
    func syncRemovesOnlyOrphanedMeetingReminders() {
        let stale = NotificationManager.staleMeetingIdentifiers(
            pending: [
                "aura.meeting.EVT-1#1800000000",
                "aura.meeting.EVT-2#1800003600",
                "aura.snooze.EVT-2#1800003600",
                "aura.call.active",
                "com.baska.bildirim"
            ],
            desired: ["aura.meeting.EVT-1#1800000000"]
        )
        #expect(stale == ["aura.meeting.EVT-2#1800003600"])
    }

    @Test("Toplu iptal ve sayım ertelemeyi de hatırlatma sayar", arguments: zip(
        [
            "aura.meeting.EVT-1#1800000000",
            "aura.snooze.EVT-1#1800000000",
            "aura.call.active",
            "com.baska.bildirim"
        ],
        [true, true, false, false]
    ))
    func meetingReminderIdentifiers(identifier: String, expected: Bool) {
        #expect(NotificationManager.isMeetingReminderIdentifier(identifier) == expected)
    }

    @Test("Görüşme ipucu sabit kimlik taşır ve temizlik onu kapsar")
    func callPromptCleanupCoversFixedIdentifier() {
        #expect(NotificationManager.activeCallIdentifier == "aura.call.active")

        let prompts = NotificationManager.callPromptIdentifiers(in: [
            "aura.meeting.EVT-1#1800000000",
            "aura.call.active",
            // Güncellemeden önce UUID'li kimlikle teslim edilmiş bildirim
            // de Bildirim Merkezi'nde kalmamalı.
            "aura.call.3F2A9C1E",
            "aura.snooze.EVT-1#1800000000"
        ])
        #expect(prompts == ["aura.call.active", "aura.call.3F2A9C1E"])
    }
}

// MARK: - Hatırlatma gecikmesi

@Suite("Tetikleyici: hatırlatma gecikmesi")
struct TetikleyiciReminderDelayTests {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Gecikme toplantıya kalan süreden ön uyarı payı düşülerek bulunur")
    func delayIsAbsoluteInterval() {
        // Toplantıya 10 dakika var, 2 dakika önce uyarılacak → 8 dakika.
        let delay = NotificationManager.meetingReminderDelay(
            startDate: start,
            leadTimeMinutes: 2,
            now: start.addingTimeInterval(-600)
        )
        #expect(delay == 480)
    }

    @Test("Çalma anı geçmiş ya da 5 saniyeden yakınsa hatırlatma planlanmaz", arguments: [
        // Çalma anına 4 saniye var.
        -124.0,
        // Çalma anı tam şimdi.
        -120.0,
        // Toplantı bir dakika önce başladı.
        60.0
    ])
    func noReminderWhenTooLate(offsetFromStart: Double) {
        let delay = NotificationManager.meetingReminderDelay(
            startDate: start,
            leadTimeMinutes: 2,
            now: start.addingTimeInterval(offsetFromStart)
        )
        #expect(delay == nil)
    }

    @Test("Eşiğin hemen üstündeki hatırlatma planlanır")
    func reminderJustAboveThreshold() {
        let delay = NotificationManager.meetingReminderDelay(
            startDate: start,
            leadTimeMinutes: 2,
            now: start.addingTimeInterval(-126)
        )
        #expect(delay == 6)
    }
}

// MARK: - Görüşme ipucu defteri

@Suite("Tetikleyici: görüşme ipucu defteri")
struct TetikleyiciCallPromptLedgerTests {

    private let first = UUID()
    private let second = UUID()

    @Test("Beklet / devam aynı görüşme için yeni ipucu üretmez")
    func holdAndResumeDoNotRepeatPrompt() {
        var ledger = CallPromptLedger()

        // CallKit beklemeye almayı da devam ettirmeyi de "bağlı, bitmedi"
        // olarak bildiriyor: ortadaki iki çağrı onlar.
        let decisions = [
            ledger.register(callID: first, isConnected: true, hasEnded: false),
            ledger.register(callID: first, isConnected: true, hasEnded: false),
            ledger.register(callID: first, isConnected: true, hasEnded: false),
            ledger.register(callID: first, isConnected: false, hasEnded: true)
        ]
        let expected: [CallPromptLedger.Decision] = [.prompt, .ignore, .ignore, .withdraw]
        #expect(decisions == expected)
    }

    @Test("Çalan ama henüz açılmamış arama ipucu üretmez")
    func ringingCallDoesNotPrompt() {
        var ledger = CallPromptLedger()
        let decision = ledger.register(callID: first, isConnected: false, hasEnded: false)
        #expect(decision == CallPromptLedger.Decision.ignore)
    }

    @Test("İkinci görüşme sürerken ilkinin bitişi ipucunu kaldırmaz")
    func promptSurvivesWhileAnotherCallIsConnected() {
        var ledger = CallPromptLedger()

        let decisions = [
            ledger.register(callID: first, isConnected: true, hasEnded: false),
            ledger.register(callID: second, isConnected: true, hasEnded: false),
            ledger.register(callID: first, isConnected: false, hasEnded: true),
            ledger.register(callID: second, isConnected: false, hasEnded: true)
        ]
        let expected: [CallPromptLedger.Decision] = [.prompt, .ignore, .ignore, .withdraw]
        #expect(decisions == expected)
    }

    @Test("Biten görüşmeden sonraki yeni görüşme yeniden ipucu alır")
    func nextCallPromptsAgain() {
        var ledger = CallPromptLedger()

        let decisions = [
            ledger.register(callID: first, isConnected: true, hasEnded: false),
            ledger.register(callID: first, isConnected: false, hasEnded: true),
            ledger.register(callID: second, isConnected: true, hasEnded: false)
        ]
        let expected: [CallPromptLedger.Decision] = [.prompt, .withdraw, .prompt]
        #expect(decisions == expected)
    }

    @Test("Defterde olmayan görüşmenin bitişi de bayat ipucunu kaldırır")
    func unknownCallEndingStillWithdraws() {
        // Süreç görüşme ortasında başladıysa defter boştur; önceki süreçten
        // kalan ipucu yine de ekranda durmamalı.
        var ledger = CallPromptLedger()
        let decision = ledger.register(callID: first, isConnected: false, hasEnded: true)
        #expect(decision == CallPromptLedger.Decision.withdraw)
    }
}

