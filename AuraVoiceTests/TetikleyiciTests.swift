//
//  TetikleyiciTests.swift
//  AuraVoiceTests
//
//  Tetikleyici katmanının sistem servisine dokunmayan kuralları: anahtar
//  kelimede kelime sınırı, bildirim kimlikleri, hatırlatma gecikmesi,
//  hatırlatma ufku (64 bildirim tavanı) ve görüşme ipucu defteri.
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

// MARK: - Hatırlatma ufku

@Suite("Tetikleyici: hatırlatma ufku ve 64 bildirim tavanı")
struct TetikleyiciReminderHorizonTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func meeting(
        _ id: String,
        startsInHours hours: Double,
        title: String = "Proje toplantısı",
        durationMinutes: Double = 30,
        isVirtual: Bool = false
    ) -> MeetingCandidate {
        let start = now.addingTimeInterval(hours * 3600)
        return MeetingCandidate(
            id: id,
            eventIdentifier: id,
            title: title,
            startDate: start,
            endDate: start.addingTimeInterval(durationMinutes * 60),
            isVirtual: isVirtual,
            locationHint: nil,
            matchedKeyword: "toplantı"
        )
    }

    private func select(_ candidates: [MeetingCandidate], limit: Int = 50) -> [String] {
        NotificationManager.meetingsToRemind(
            from: candidates,
            leadTimeMinutes: 2,
            horizonHours: 72,
            limit: limit,
            now: now
        ).map(\.id)
    }

    @Test("Ufuk 12 saatin ötesindeki toplantıyı da kapsar, 72 saatin ötesini almaz")
    func horizonCoversSeveralDays() {
        // Kusur: pencere 12 saatti; uygulamayı o gün açmayan kullanıcıya
        // ertesi sabahın toplantısı için hiç bildirim gelmiyordu.
        let selected = select([
            meeting("yarin-sabah", startsInHours: 30),
            meeting("bugun", startsInHours: 2),
            meeting("pazartesi", startsInHours: 63),
            meeting("cok-uzak", startsInHours: 73)
        ])
        #expect(selected == ["bugun", "yarin-sabah", "pazartesi"])
    }

    @Test("Çalma anı geçmiş toplantı seçilmez, süren toplantı seçilmez")
    func pastFireDatesAreSkipped() {
        let selected = select([
            // Yarım saattir sürüyor.
            meeting("suren", startsInHours: -0.5),
            // 1 dakika sonra başlıyor: 2 dakikalık ön uyarının anı geçti.
            meeting("bir-dakika", startsInHours: 1.0 / 60),
            // 3 dakika sonra başlıyor: uyarı 1 dakika sonra çalacak.
            meeting("uc-dakika", startsInHours: 3.0 / 60)
        ])
        #expect(selected == ["uc-dakika"])
    }

    @Test("Tavan aşılınca en yakın toplantılar kalır")
    func capKeepsNearestMeetings() {
        // iOS en yakın 64 bekleyen bildirimi tutup gerisini sessizce atıyor;
        // seçim sırası gelişigüzel olsaydı yarınki toplantı düşebilirdi.
        let candidates: [MeetingCandidate] = (0..<60).reversed().map { index in
            meeting(String(format: "m%02ld", index), startsInHours: 1 + Double(index))
        }
        let selected = select(candidates)

        #expect(selected.count == 50)
        #expect(selected.first == "m00")
        #expect(selected.last == "m49")
        #expect(!selected.contains("m50"))
    }

    @Test("Eşit başlangıçta tavan sınırındaki seçim kimliğe göre sabit")
    func tieBreakIsDeterministic() {
        let selected = select([
            meeting("b", startsInHours: 5),
            meeting("a", startsInHours: 5)
        ], limit: 1)
        #expect(selected == ["a"])
    }

    @Test("Aynı kimlik iki kez seçilmez")
    func duplicatesAreDropped() {
        let selected = select([
            meeting("ayni", startsInHours: 4),
            meeting("ayni", startsInHours: 4),
            meeting("diger", startsInHours: 6)
        ])
        #expect(selected == ["ayni", "diger"])
    }

    @Test("Panel yalnızca yakın pencereyi listeler; süren toplantı dahil")
    func displayWindowStaysNear() {
        // Ufuk genişledi diye Dashboard üç günlük etkinlikle dolmamalı.
        let shown = NotificationManager.meetingsForDisplay(
            [
                meeting("suren", startsInHours: -0.5),
                meeting("aksam", startsInHours: 11),
                meeting("yarin", startsInHours: 13),
                meeting("pazartesi", startsInHours: 63)
            ],
            withinHours: 12,
            now: now
        ).map(\.id)
        #expect(shown == ["suren", "aksam"])
    }

    @Test("Tavan, sistemin 64 bekleyen bildirim sınırının altında pay bırakır")
    func capLeavesRoomUnderSystemLimit() {
        // Erteleme (5 dk) ve görüşme ipucu (1 sn) en yakın çalanlar; pay
        // kalmazsa sistem onlara yer açmak için toplantı hatırlatması atar.
        #expect(NotificationManager.maxPendingMeetingReminders <= 60)
        // Cuma 18:00'de açılan uygulama pazartesi 09:00'u görmeli (63 saat).
        #expect(NotificationManager.reminderHorizonHours >= 63)
    }

    @Test("Planlanmış, değişmemiş hatırlatma yeniden eklenmez; yenisi eklenir")
    func planSchedulesOnlyMissing() {
        let planned = meeting("a", startsInHours: 3)
        let fresh = meeting("b", startsInHours: 5)

        let plan = NotificationManager.planMeetingReminders(
            selected: [planned, fresh],
            pendingIdentifiers: ["aura.meeting.a"],
            pendingFingerprints: [
                "aura.meeting.a": NotificationManager.reminderFingerprint(for: planned, leadTimeMinutes: 2)
            ],
            leadTimeMinutes: 2
        )

        #expect(plan.toSchedule.map(\.id) == ["b"])
        #expect(plan.staleIdentifiers.isEmpty)
    }

    @Test("Başlığı değişen etkinliğin hatırlatması yeniden planlanır")
    func retitledMeetingIsRescheduled() {
        // Kimlik (etkinlik + başlangıç) aynı kaldığı için eski başlıklı
        // bildirim yerinde duruyordu; ufuk üç güne çıkınca bu olasılık büyüdü.
        let before = meeting("a", startsInHours: 30, title: "Bütçe toplantısı")
        let after = meeting("a", startsInHours: 30, title: "Bütçe toplantısı (iptal edildi, yerine sunum)")

        let plan = NotificationManager.planMeetingReminders(
            selected: [after],
            pendingIdentifiers: ["aura.meeting.a"],
            pendingFingerprints: [
                "aura.meeting.a": NotificationManager.reminderFingerprint(for: before, leadTimeMinutes: 2)
            ],
            leadTimeMinutes: 2
        )

        #expect(plan.toSchedule.map(\.title) == ["Bütçe toplantısı (iptal edildi, yerine sunum)"])
        // Aynı kimlikle yeniden ekleniyor (sistem bekleyeni değiştiriyor);
        // silinecekler listesine girmiyor.
        #expect(plan.staleIdentifiers.isEmpty)
    }

    @Test("Eski sürümün özetsiz hatırlatması bir kez yeniden planlanır")
    func pendingWithoutFingerprintIsRescheduled() {
        let plan = NotificationManager.planMeetingReminders(
            selected: [meeting("a", startsInHours: 3)],
            pendingIdentifiers: ["aura.meeting.a"],
            pendingFingerprints: [:],
            leadTimeMinutes: 2
        )
        #expect(plan.toSchedule.map(\.id) == ["a"])
    }

    @Test("İçerik özeti başlık, bitiş, sanal bağlantı ve ön uyarı payıyla değişir")
    func fingerprintTracksVisibleContent() {
        let base = meeting("a", startsInHours: 3)
        let same = meeting("a", startsInHours: 3)
        let fingerprint = NotificationManager.reminderFingerprint(for: base, leadTimeMinutes: 2)

        #expect(NotificationManager.reminderFingerprint(for: same, leadTimeMinutes: 2) == fingerprint)
        #expect(NotificationManager.reminderFingerprint(
            for: meeting("a", startsInHours: 3, title: "Başka başlık"), leadTimeMinutes: 2) != fingerprint)
        #expect(NotificationManager.reminderFingerprint(
            for: meeting("a", startsInHours: 3, durationMinutes: 90), leadTimeMinutes: 2) != fingerprint)
        #expect(NotificationManager.reminderFingerprint(
            for: meeting("a", startsInHours: 3, isVirtual: true), leadTimeMinutes: 2) != fingerprint)
        #expect(NotificationManager.reminderFingerprint(for: base, leadTimeMinutes: 5) != fingerprint)
    }

    @Test("Tavanın dışına düşen uzak hatırlatma silinir, erteleme kalır")
    func overCapReminderIsRemoved() {
        // Önceki senkron 50 toplantı planladı; araya daha yakın bir toplantı
        // girdi. En uzaktaki artık tavanın dışında: bekleyen hâli silinmezse
        // sistem 64 sınırında hangisini atacağını kendisi seçerdi.
        let candidates: [MeetingCandidate] = (0..<50).map { index in
            meeting(String(format: "m%02ld", index), startsInHours: 2 + Double(index))
        } + [meeting("yeni-yakin", startsInHours: 1)]

        let selected = NotificationManager.meetingsToRemind(
            from: candidates,
            leadTimeMinutes: 2,
            horizonHours: 72,
            limit: 50,
            now: now
        )
        let plan = NotificationManager.planMeetingReminders(
            selected: selected,
            pendingIdentifiers: ["aura.meeting.m49", "aura.meeting.m00", "aura.snooze.m49"],
            pendingFingerprints: [:],
            leadTimeMinutes: 2
        )

        #expect(plan.staleIdentifiers == ["aura.meeting.m49"])
        #expect(plan.toSchedule.map(\.id).contains("yeni-yakin"))
        #expect(!plan.toSchedule.map(\.id).contains("m49"))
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

