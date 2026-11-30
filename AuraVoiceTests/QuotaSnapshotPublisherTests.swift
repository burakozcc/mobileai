//
//  QuotaSnapshotPublisherTests.swift
//  AuraVoiceTests
//
//  Değişmeyen değerler yeniden doğrulandığında widget'ın yenilenip
//  yenilenmeyeceği kararı.
//

import Testing
import Foundation
@testable import AuraVoice

@Suite("Kota anlık görüntüsü: doğrulama yenilemesi")
struct QuotaSnapshotConfirmationReloadTests {

    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    private func snapshot(confirmedHoursAgo hours: Double?) -> SharedQuotaSnapshot {
        SharedQuotaSnapshot(
            lane: .offline,
            offlineRemainingMinutes: 12,
            offlinePlanMinutes: 20,
            onlineRemainingMinutes: 5,
            onlinePlanMinutes: 10,
            updatedAt: now.addingTimeInterval(-48 * 3600),
            confirmedAt: hours.map { now.addingTimeInterval(-$0 * 3600) }
        )
    }

    @Test("Bayatlık sınırı uzaktaysa yenileme bütçesi harcanmıyor")
    func farStaleBoundaryDoesNotReload() {
        // 2 saat önce doğrulandı → 22 saat sonra bayatlıyor; widget'ın kendi
        // saatlik yenilemesi yeni damgayı ondan çok önce okur.
        #expect(!QuotaSnapshotPublisher.shouldReloadForConfirmation(
            existing: snapshot(confirmedHoursAgo: 2), now: now
        ))
    }

    @Test("Bayatlık sınırı yakınsa, şu an bayat olmasa da yenileniyor")
    func nearStaleBoundaryReloads() {
        // Hatanın kendisi: 23 saat önce doğrulandı → bayatlık 1 saat sonra.
        // Eskiden yalnız "şu an bayat mı" soruluyordu (hayır) ve widget
        // çizelgesindeki eski bayatlık girişi bir saat sonra "Güncel değil"
        // gösteriyordu.
        #expect(QuotaSnapshotPublisher.shouldReloadForConfirmation(
            existing: snapshot(confirmedHoursAgo: 23), now: now
        ))
    }

    @Test("Pay sınırı dahil: tam iki saat kala yenileniyor")
    func marginIsInclusive() {
        #expect(QuotaSnapshotPublisher.shouldReloadForConfirmation(
            existing: snapshot(confirmedHoursAgo: 22), now: now
        ))
    }

    @Test("Zaten bayatsa yenileniyor")
    func alreadyStaleReloads() {
        #expect(QuotaSnapshotPublisher.shouldReloadForConfirmation(
            existing: snapshot(confirmedHoursAgo: 30), now: now
        ))
    }

    @Test("Doğrulama anı bilinmiyorsa ya da anlık görüntü yoksa yenilenmiyor")
    func unknownConfirmationDoesNotReload() {
        // Eski biçimde bayatlık girişi çizelgede yok; yenilemek boşa bütçe.
        #expect(!QuotaSnapshotPublisher.shouldReloadForConfirmation(
            existing: snapshot(confirmedHoursAgo: nil), now: now
        ))
        #expect(!QuotaSnapshotPublisher.shouldReloadForConfirmation(existing: nil, now: now))
    }
}
