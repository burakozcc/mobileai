//
//  QuotaSnapshotPublisher.swift
//  AuraVoice
//
//  Kota durumunu widget'ın okuyabileceği App Group alanına yazar.
//
//  Uzantı kotayı yeniden hesaplamıyor; tek doğruluk kaynağı uygulama.
//  Ücretsiz hediye, imzalı bilet ve abonelik yenilemesi kurallarının iki
//  yerde yaşaması, iki farklı sayı gösterilmesi demek olurdu.
//

import Foundation
import WidgetKit

public enum QuotaSnapshotPublisher {

    /// Değer gerçekten değiştiyse yazar ve widget'ları yeniler.
    ///
    /// Her tazelemede körlemesine `reloadAllTimelines` çağırmak iOS'un widget
    /// yenileme bütçesini tüketiyor ve bir süre sonra widget'ı bayat
    /// bırakıyor — bu yüzden değişiklik kontrolü var.
    /// - Parameter lane: Widget'ın büyük sayı olarak göstereceği havuz.
    ///   `nil` → yayında duran havuz KORUNUR. Modu bilmeyen ekranlar (Ayarlar
    ///   içindeki model indirme gibi) bunu kullanmalı; sabit bir havuz
    ///   geçmeleri, bulut modundaki kullanıcının widget'ını sessizce cihaz içi
    ///   havuza çevirirdi.
    /// - Parameter nextRenewalAt: Plan kovasının yenileneceği an. Widget, bu
    ///   tarih geçtiğinde bayat sıfırı "kota bitti" diye göstermesin diye.
    ///   Varsayılan paylaşılan yöneticiden okunuyor; başka bir `QuotaManager`
    ///   kullanan çağıran kendi değerini geçmeli.
    @discardableResult
    public static func publish(
        lane: QuotaLane?,
        offlineRemainingMinutes: Double,
        offlinePlanMinutes: Double,
        onlineRemainingMinutes: Double,
        onlinePlanMinutes: Double,
        offlineAvailable: Bool = OfflineModelManager.isOfflineReady(),
        nextRenewalAt: Date? = QuotaManager.shared.nextRenewalDate(),
        now: Date = Date()
    ) -> Bool {

        let existing = SharedQuotaSnapshot.read()
        let snapshot = SharedQuotaSnapshot(
            lane: lane ?? existing?.lane ?? .offline,
            offlineRemainingMinutes: max(0, offlineRemainingMinutes),
            offlinePlanMinutes: max(0, offlinePlanMinutes),
            onlineRemainingMinutes: max(0, onlineRemainingMinutes),
            onlinePlanMinutes: max(0, onlinePlanMinutes),
            updatedAt: now,
            offlineAvailable: offlineAvailable,
            nextRenewalAt: nextRenewalAt,
            // Uygulama değerleri ŞİMDİ doğruladı. Bu alan verilmeseydi widget
            // bayatlık göstergesi hiç uyanmaz, eski bir sayıyı güncel sanardı.
            confirmedAt: now
        )

        // Karşılaştırma İKİ havuzu ve etkin havuzun kimliğini de kapsıyor.
        // Yalnızca gösterilen sayıya bakılsaydı, iki havuzun bakiyesi eşitken
        // yapılan mod değişimi yayınlanmaz ve widget yanlış etiketle kalırdı.
        let visibleUnchanged: Bool
        if let existing {
            visibleUnchanged = existing.lane == snapshot.lane
                && existing.nextRenewalAt == snapshot.nextRenewalAt
                && abs(existing.offlineRemainingMinutes - snapshot.offlineRemainingMinutes) < 0.01
                && abs(existing.offlinePlanMinutes - snapshot.offlinePlanMinutes) < 0.01
                && abs(existing.onlineRemainingMinutes - snapshot.onlineRemainingMinutes) < 0.01
                && abs(existing.onlinePlanMinutes - snapshot.onlinePlanMinutes) < 0.01
        } else {
            visibleUnchanged = false
        }

        if visibleUnchanged {
            // Değerler aynı ama doğrulama damgası eskiyse yeniden yazılıyor:
            // aksi halde değişmeyen bakiye, saatler sonra widget'ta "bayat"
            // görünürdü. Yenileme kararı `shouldReloadForConfirmation`da.
            let confirmed = existing?.confirmedAt
            if confirmed == nil || now.timeIntervalSince(confirmed!) > 60 * 60 {
                snapshot.write()
                if shouldReloadForConfirmation(existing: existing, now: now) {
                    WidgetCenter.shared.reloadAllTimelines()
                    return true
                }
                return false
            }
            // `offlineAvailable` uzantıda okunmuyor. Değiştiyse veri güncel
            // kalsın diye yazılıyor ama widget YENİLENMİYOR: her model kurulum
            // değişiminde yenileme bütçesini görünmeyen bir alan için harcamak
            // bir süre sonra widget'ı bayat bırakırdı.
            if existing?.offlineAvailable != snapshot.offlineAvailable {
                snapshot.write()
            }
            return false
        }

        snapshot.write()

        WidgetCenter.shared.reloadAllTimelines()
        return true
    }

    /// Bayatlık sınırına bu kadar kala yapılan doğrulama widget'ı yeniler.
    ///
    /// Widget kendi zaman çizelgesini saatlik istiyor (`QuotaProvider`) ve
    /// yayıncı damgayı en sık saatte bir tazeliyor; iki saatlik pay, sınırdan
    /// önce en az bir fırsatın kaçmamasını sağlıyor. Daha uzak sınırlar için
    /// widget'ın kendi saatlik yenilemesi yeni damgayı zaten okuyor; orada
    /// `reloadAllTimelines` harcamak bütçeyi boşa tüketirdi.
    static let confirmationReloadMargin: TimeInterval = 2 * 60 * 60

    /// Görünür değerler DEĞİŞMEDEN doğrulama damgası tazelendiğinde widget
    /// zaman çizelgeleri yeniden yüklenmeli mi.
    ///
    /// Yalnız "yayındaki anlık görüntü şu an bayat mı" diye bakmak yetmiyor:
    /// widget, eski anlık görüntüden kurduğu çizelgeye eski `staleAt` anına
    /// bir giriş koymuş olabilir (`displayBoundaries`). O an geldiğinde iOS
    /// çizelgeyi yeniden istemeden o girişi çiziyor ve uygulama az önce
    /// doğrulamış olsa bile "Güncel değil" görünüyor. Bu yüzden sınır YAKINSA
    /// (ya da geçmişse) da yenileniyor.
    ///
    /// Doğrulama anı bilinmeyen (eski biçim) anlık görüntüde widget bayatlık
    /// iddiasında bulunmuyor ve çizelgede bayatlık girişi yok; yenilemeye
    /// gerek yok.
    static func shouldReloadForConfirmation(existing: SharedQuotaSnapshot?, now: Date) -> Bool {
        guard let staleAt = existing?.staleAt else { return false }
        return staleAt <= now.addingTimeInterval(confirmationReloadMargin)
    }
}
