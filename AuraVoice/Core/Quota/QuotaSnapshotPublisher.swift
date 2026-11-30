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
            // görünürdü. Widget zaten bayat gösteriyorsa yenileniyor ki gösterge
            // kalksın; değilse yalnız yazılıyor (yenileme bütçesi korunur).
            let confirmed = existing?.confirmedAt
            if confirmed == nil || now.timeIntervalSince(confirmed!) > 60 * 60 {
                snapshot.write()
                if existing?.isStale(at: now) == true {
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
}
