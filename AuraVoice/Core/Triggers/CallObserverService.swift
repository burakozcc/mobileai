//
//  CallObserverService.swift
//  AuraVoice
//
//  CallKit üzerinden telefon görüşmesi durumu izlenir. CallKit görüşme SESİNE
//  erişim vermez; bu yüzden kullanıcıya "hoparlörü aç" ipucu gösterip kaydı
//  cihaz mikrofonundan alırız.
//
//  Swift 6 notu: `CXCallObserverDelegate` geri çağrısı verilen kuyrukta çalışır.
//  Sınıf aktöre bağlanmaz; olaylar `AsyncStream` ile MainActor tarafına taşınır.
//

import Foundation
import CallKit

public struct CallState: Sendable, Equatable {
    public let isConnected: Bool
    public let isOutgoing: Bool
    public let hasEnded: Bool
}

/// Görüşme ipucu bildiriminin ne zaman gönderilip ne zaman geri çekileceğine
/// karar veren saf durum (CallKit'e bağımlı değil — birim testlerle doğrulanır).
///
/// NEDEN VAR: `callChanged` yalnızca bağlanma ve bitişte değil, beklemeye
/// alma / devam ettirme gibi HER durum değişiminde geliyor ve bağlı bir
/// görüşmede `hasConnected` hep true kalıyor. Eski kod her geri çağrıda yeni
/// bir bildirim planlıyordu: görüşmeyi iki kez beklemeye alan kullanıcı aynı
/// ipucunu sesli olarak üç kez alıyordu.
struct CallPromptLedger: Sendable, Equatable {

    enum Decision: Sendable, Equatable {
        /// İlk bağlı görüşme başladı → ipucunu gönder.
        case prompt
        /// Bağlı görüşme kalmadı → ipucunu kaldır.
        case withdraw
        /// Yapılacak bir şey yok.
        case ignore
    }

    /// İpucunun kapsadığı, hâlâ süren bağlı görüşmeler.
    private(set) var connectedCalls: Set<UUID> = []

    mutating func register(callID: UUID, isConnected: Bool, hasEnded: Bool) -> Decision {
        if hasEnded {
            connectedCalls.remove(callID)
            // Bekleyen ikinci bir görüşme sürüyorsa ipucu hâlâ geçerli.
            // Kayıtta olmayan bir görüşmenin bitişi de (süreç görüşme
            // ortasında başladı, ya da hiç açılmamış bir arama) buraya düşer;
            // kaldırma idempotent olduğu için zararsız.
            return connectedCalls.isEmpty ? .withdraw : .ignore
        }

        // Çalıyor / aranıyor: henüz kaydedilecek bir konuşma yok.
        guard isConnected else { return .ignore }

        let wasIdle = connectedCalls.isEmpty
        let isNewCall = connectedCalls.insert(callID).inserted
        // Aynı görüşmenin yinelenen değişimi (beklet/devam) ya da ilki
        // sürerken bağlanan ikinci görüşme yeni ipucu üretmez: kullanıcı
        // zaten uyarıldı.
        return (wasIdle && isNewCall) ? .prompt : .ignore
    }
}

public final class CallObserverService: NSObject, CXCallObserverDelegate, @unchecked Sendable {

    public static let shared = CallObserverService()

    private let callObserver = CXCallObserver()
    private let continuation: AsyncStream<CallState>.Continuation

    /// `ledger` ve `notificationWork` bu kilitle korunur. Geri çağrılar ana
    /// kuyrukta geliyor, ama sınıf `@unchecked Sendable` — o söz kuyruk
    /// seçimine değil kilide dayanmalı.
    private let lock = NSLock()
    private var ledger = CallPromptLedger()
    /// Son planlanan bildirim işi. Yenisi öncekinin BİTMESİNİ bekler: kısa
    /// bir görüşmede "kaldır" işi "gönder" işinden önce koşarsa ipucu
    /// görüşme bittikten sonra ekrana düşer ve orada kalırdı.
    private var notificationWork: Task<Void, Never>?

    /// Görüşme durum akışı. `DashboardViewModel` bunu dinleyip banner gösterir.
    public let states: AsyncStream<CallState>

    private override init() {
        let (stream, continuation) = AsyncStream<CallState>.makeStream(
            bufferingPolicy: .bufferingNewest(4)
        )
        self.states = stream
        self.continuation = continuation
        super.init()
    }

    /// `AppDelegate` içinde bir kez çağrılır.
    public func start() {
        callObserver.setDelegate(self, queue: DispatchQueue.main)
    }

    /// Şu an bağlı bir görüşme var mı?
    public var hasActiveCall: Bool {
        callObserver.calls.contains { $0.hasConnected && !$0.hasEnded }
    }

    public func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let state = CallState(
            isConnected: call.hasConnected && !call.hasEnded,
            isOutgoing: call.isOutgoing,
            hasEnded: call.hasEnded
        )
        continuation.yield(state)

        // Görüşme bağlandığında kullanıcıya eyleme dönüştürülebilir bildirim
        // gönder, bittiğinde geri çek. Kararı defter veriyor; burada yalnızca
        // uygulanıyor.
        lock.lock()
        defer { lock.unlock() }

        let decision = ledger.register(
            callID: call.uuid,
            isConnected: state.isConnected,
            hasEnded: state.hasEnded
        )
        let previous = notificationWork

        switch decision {
        case .prompt:
            notificationWork = Task {
                _ = await previous?.value
                await NotificationManager.shared.notifyCallConnected()
            }
        case .withdraw:
            notificationWork = Task {
                _ = await previous?.value
                await NotificationManager.shared.cancelCallPrompts()
            }
        case .ignore:
            break
        }
    }
}
