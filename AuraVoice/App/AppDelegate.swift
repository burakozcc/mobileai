//
//  AppDelegate.swift
//  AuraVoice
//
//  Bildirim delegate'i ve CallKit gözlemcisi uygulama açılışında, SwiftUI
//  sahnesi kurulmadan ÖNCE bağlanmalı: aksi halde uygulama kapalıyken
//  bildirimdeki "Kaydı Başlat" eylemi kaybolur.
//

import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        NotificationManager.shared.bootstrap()
        CallObserverService.shared.start()
        // Yol raporu ilk saniyelerde geliyor; erken başlatmak panelin açılışta
        // "bilinmiyor" göstermesini engelliyor.
        NetworkMonitor.shared.start()

        // Önceki süreçte başlamış nöral model indirmesini (1,28 GB) sahiplen.
        // Arka plan oturumu aynı kimlikle yeniden kurulmadıkça sistem süren
        // görevi bu sürece bağlamıyor: `isRunning` false kalıyor, kullanıcı
        // "İndir"e yeniden basınca ikinci bir 1,28 GB indirme başlıyordu; inen
        // dosya da teslim edilecek delegate bulamıyordu. Erken çağrılıyor ki
        // Ayarlar açılmadan, uygulama ön plandayken biten indirme de yerine
        // taşınsın. Çağrı ucuz ve senkron dönüyor (görev listesi oturumun
        // kendi kuyruğunda geliyor); oturum `lazy` ve kilit altında kurulduğu
        // için `handleEventsForBackgroundURLSession` yolundaki ikinci çağrı
        // ikinci bir oturum yaratmıyor, sahiplenilen görevi de değiştirmiyor.
        NeuralModelDownloader.shared.reattachBackgroundSession()

        Task.detached(priority: .utility) {
            // Eskiden burada var olmayan bir JSON deposundan "göç" çağrılıyordu;
            // o dosyayı yazan kod hiç olmadı ve çağrı kaldırıldı.

            // Önceki oturum işleme ortasında öldürülmüşse notu kurtar.
            // Temizlikten ÖNCE çalışmalı: kurtarılan not sesini referans
            // ediyor ve o referans olmadan dosya yetim sayılırdı.
            let recovered = (try? await DatabaseManager.shared.recoverInterruptedProcessing()) ?? 0
            if recovered > 0 {
                print("[AuraVoice] \(recovered) yarım kalmış işleme kurtarıldı.")
            }

            // Kayıt SIRASINDA ölen oturumun sesini nota bağla. Not yazılmadan
            // dosya hiçbir yerde görünmüyor ve sonunda yetim diye siliniyordu.
            // Bu da temizlikten önce: not, dosyanın referansı.
            await AppDelegate.adoptInterruptedRecordings()

            // Notu silinmiş ama diskte kalmış ses dosyalarını temizle.
            _ = try? await DatabaseManager.shared.pruneOrphanedRecordings()
        }

        return true
    }

    /// Yarım kalan kayıtları `.failed` notlara çevirir.
    ///
    /// İşaret ancak not YAZILDIKTAN sonra (ya da yazılacak bir şey olmadığı
    /// kesinleşince) kaldırılıyor: arada süreç yine ölürse bir sonraki açılış
    /// aynı dosyayı tekrar bulur. Kalıcı store yoksa (`.deferred`) ya da yazma
    /// hata verdiyse işaret bilerek bırakılıyor — bellekteki not uygulama
    /// kapanınca kaybolur, işaret ise sağlıklı bir açılışta yeniden denenir.
    private nonisolated static func adoptInterruptedRecordings() async {
        for recording in AudioRecorderService.recoverInterruptedRecordings() {
            let outcome = try? await DatabaseManager.shared.adoptInterruptedRecording(
                fileName: recording.fileName,
                durationSeconds: recording.durationSeconds
            )
            guard let outcome, outcome != .deferred else { continue }
            AudioRecorderService.forgetInterruptedRecording(named: recording.fileName)
        }
    }

    /// Nöral model (1,28 GB) arka plan oturumunda iniyor. Sistem, uygulama
    /// arka plandayken biten indirmeyi bu geri çağrıyla teslim ediyor; tamamlama
    /// işleyicisi bağlanmazsa sistem uygulamayı "takıldı" sayıyor. (Uygulama
    /// öldürüldükten sonraki teslimin cihazda çalıştığı henüz doğrulanmadı.)
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == NeuralModelDownloader.sessionIdentifier else {
            completionHandler()
            return
        }
        NeuralModelDownloader.shared.attachSystemCompletionHandler(SystemCompletionBox(completionHandler))
    }
}
