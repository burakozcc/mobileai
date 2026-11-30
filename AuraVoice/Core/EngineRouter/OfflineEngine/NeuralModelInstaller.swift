//
//  NeuralModelInstaller.swift
//  AuraVoice
//
//  Nöral özetleyici modelinin (1,28 GB GGUF) indirilmesi.
//
//  NEDEN ARKA PLAN OTURUMU: Dosya 1,28 GB. Ön plandaki bir `URLSession`
//  görevi, kullanıcı uygulamadan çıktığı anda ölüyor — 1 GB'ın yarısında
//  ölmesi hem kullanıcının veri paketini hem de sabrını yakıyor. Arka plan
//  oturumu indirmeyi sistem devralıyor ve gerekirse uygulamayı yeniden
//  başlatarak dosyayı teslim ediyor.
//
//  Bunun sonucu şu: dosyayı YERİNE TAŞIMAK, bekleyen bir `async` çağrısına
//  bağlı OLAMAZ. Uygulama arada öldürülmüş olabilir. Bu yüzden taşıma işi
//  delegate geri çağrısında, herhangi bir continuation'dan bağımsız yapılıyor;
//  `install()` yalnızca arayüze ilerleme göstermek için bekliyor.
//
//  İKİNCİ SONUÇ: delegate geri çağrıları yalnızca AYNI KİMLİKLİ oturum
//  yeniden yaratıldığında geliyor. Yeni süreçte oturumu kimse kurmazsa sistem
//  dosyayı teslim edecek adres bulamıyor (bkz. `reattachBackgroundSession`).
//
//  DOĞRULANMADI: arka plan teslimi yalnızca gerçek cihazda görülebilir;
//  simülatör ve CI bu yolu koşturmuyor.
//

import Foundation

/// UIKit'in `handleEventsForBackgroundURLSession` ile verdiği geri çağrı
/// `@Sendable` DEĞİL, ama aktör sınırını geçmesi ve ana iş parçacığında
/// çağrılması gerekiyor. Kutu bu sözü açıkça üstleniyor: içindeki kapanış
/// yalnızca ana aktörde, yalnızca bir kez çalıştırılıyor.
public struct SystemCompletionBox: @unchecked Sendable {

    let handler: () -> Void

    public init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }
}

// MARK: - İndirici

public final class NeuralModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {

    public static let shared = NeuralModelDownloader()

    public static let sessionIdentifier = "com.auravoice.neural-model-download"

    /// Delegate'e gelen bir olayın hangi göreve ait olduğu.
    ///
    /// Eskiden geri çağrılar görev kimliğine hiç bakmıyordu: `cancel()` ile
    /// durdurulan görevin geç gelen "iptal edildi" hatası, o arada başlatılmış
    /// YENİ indirmenin bekleyenine yazılıyor ve yeni görev sahipsiz sürüyordu.
    enum TaskOwnership: Sendable, Equatable {
        /// Şu an izlediğimiz görev.
        case current
        /// `cancel()` ile durdurduğumuz görev; geç gelen olayı yok sayılır.
        case cancelled
        /// İkisi de değil: önceki süreçte başlatılıp sistemin sürdürdüğü görev.
        case foreign
    }

    /// Saf karar — gerçek `URLSessionTask` üretmeden sınanabilsin diye ayrı.
    static func ownership(of identifier: Int, current: Int?, cancelled: Set<Int>) -> TaskOwnership {
        if let current, current == identifier { return .current }
        if cancelled.contains(identifier) { return .cancelled }
        return .foreign
    }

    private let lock = NSLock()
    private var progressHandler: (@Sendable (Double) -> Void)?
    private var completionHandler: (@Sendable (Result<Void, any Error>) -> Void)?
    private var task: URLSessionDownloadTask?
    /// `cancel()` ile durdurulan, ama kapanış olayı henüz gelmemiş görevler.
    private var cancelledTaskIdentifiers: Set<Int> = []

    /// Uygulama arka planda uyandırıldığında sistemin verdiği geri çağrı.
    private var systemCompletionHandler: SystemCompletionBox?

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        // YALNIZCA Wi-Fi. 1,28 GB'ı kullanıcıya sormadan hücresel veriden
        // indirmek paketini bitirebilir. Hücresele izin verilip verilmeyeceği
        // açık bir ürün kararı; karar gelene kadar kapalı ve arayüz de
        // "Wi-Fi gerekir" diyor.
        configuration.allowsCellularAccess = false
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    private override init() { super.init() }

    // MARK: Genel yüzey

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return task != nil
    }

    /// Sistem arka plan olaylarını teslim ettiğinde AppDelegate'ten çağrılır.
    ///
    /// Kapanışı saklamak YETMİYOR: bu çağrı çoğunlukla yeni bir süreçte
    /// geliyor ve o süreçte oturum henüz hiç yaratılmamış oluyor. Oturum
    /// yoksa `didFinishDownloadingTo` da `urlSessionDidFinishEvents` de
    /// gelmiyor — inen dosya yerine taşınmıyor, sistemin kapanışı hiç
    /// çağrılmıyordu.
    public func attachSystemCompletionHandler(_ handler: SystemCompletionBox) {
        lock.lock()
        systemCompletionHandler = handler
        lock.unlock()

        // Kapanış ÖNCE saklandı: oturum kurulur kurulmaz olaylar akabilir.
        reattachBackgroundSession()
    }

    /// Arka plan oturumunu kurar ve önceki süreçten kalan indirmeyi sahiplenir.
    ///
    /// Uygulama açılışında da çağrılmalı. Çağrılmazsa yeniden açılan
    /// uygulama süren indirmeyi göremiyor (`isRunning` false), kullanıcı
    /// "İndir"e yeniden basıyor ve ikinci bir 1,28 GB indirme başlıyordu.
    ///
    /// - Parameter completion: Süren bir indirme olup olmadığı. Oturumun
    ///   delegate kuyruğunda çağrılır.
    public func reattachBackgroundSession(completion: (@Sendable (Bool) -> Void)? = nil) {
        lock.lock()
        let session = self.session
        lock.unlock()

        session.getAllTasks { tasks in
            let pending = tasks
                .compactMap { $0 as? URLSessionDownloadTask }
                .filter { $0.state == .running || $0.state == .suspended }

            self.lock.lock()
            if self.task == nil {
                self.task = pending.first {
                    !self.cancelledTaskIdentifiers.contains($0.taskIdentifier)
                }
            }
            let adoptedIdentifier = self.task?.taskIdentifier
            // Sahiplenilenin dışında kalan her görev, aynı dosyanın ikinci
            // kopyasını indiriyor demek; bırakılırsa 1,28 GB daha yakar.
            let duplicates = pending.filter { candidate in
                candidate.taskIdentifier != adoptedIdentifier
                    && !self.cancelledTaskIdentifiers.contains(candidate.taskIdentifier)
            }
            for duplicate in duplicates {
                self.cancelledTaskIdentifiers.insert(duplicate.taskIdentifier)
            }
            let running = self.task != nil
            self.lock.unlock()

            for duplicate in duplicates { duplicate.cancel() }
            completion?(running)
        }
    }

    public func start(
        from url: URL,
        progress: (@Sendable (Double) -> Void)?,
        completion: @escaping @Sendable (Result<Void, any Error>) -> Void
    ) {
        lock.lock()
        if task != nil {
            // Görev var ama bekleyeni yok: önceki süreçten sahiplenilmiş bir
            // indirme. Yeni görev başlatmak yerine ona KATILIYORUZ; aksi halde
            // aynı dosya iki kez inerdi.
            guard completionHandler == nil else {
                lock.unlock()
                completion(.failure(AuraError.engineFailure(String(localized: "İndirme zaten sürüyor."))))
                return
            }
            progressHandler = progress
            completionHandler = completion
            lock.unlock()
            return
        }
        progressHandler = progress
        completionHandler = completion

        let downloadTask = session.downloadTask(with: url)
        task = downloadTask
        lock.unlock()

        downloadTask.resume()
    }

    public func cancel() {
        lock.lock()
        let running = task
        task = nil
        if let running {
            // Bu görevin kapanış olayı SONRADAN gelecek; o sırada yeni bir
            // indirme başlamış olabilir. Kimliği işaretliyoruz ki geç gelen
            // olay yeni indirmeye yazılmasın.
            cancelledTaskIdentifiers.insert(running.taskIdentifier)
        }
        let completion = completionHandler
        completionHandler = nil
        progressHandler = nil
        lock.unlock()

        running?.cancel()
        completion?(.failure(CancellationError()))
    }

    // MARK: URLSessionDownloadDelegate

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        // Sunucu uzunluk bildirmezse bilinmeyen ilerleme yerine beklenen
        // boyutu kullanıyoruz; dosya boyutunu zaten biliyoruz.
        let expected = totalBytesExpectedToWrite > 0
            ? totalBytesExpectedToWrite
            : Int64(OfflineModelManager.NeuralModel.expectedBytes)

        let identifier = downloadTask.taskIdentifier

        lock.lock()
        // İzlenen görev yokken veri yazan, iptal edilmemiş bir görev önceki
        // süreçten kalmadır: `getAllTasks` yanıtını beklemeden sahipleniyoruz.
        if task == nil, !cancelledTaskIdentifiers.contains(identifier) {
            task = downloadTask
        }
        // Yalnızca İZLENEN görevin ilerlemesi arayüze gider; başka bir
        // görevin baytları çubuğu ileri geri zıplatırdı.
        let handler = task?.taskIdentifier == identifier ? progressHandler : nil
        lock.unlock()

        handler?(min(1, max(0, Double(totalBytesWritten) / Double(expected))))
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let identifier = downloadTask.taskIdentifier

        lock.lock()
        let ownership = Self.ownership(
            of: identifier,
            current: task?.taskIdentifier,
            cancelled: cancelledTaskIdentifiers
        )
        lock.unlock()

        // Kullanıcı bu indirmeden vazgeçti; iptal ile bitiş yarışıp dosya
        // yine de indiyse onu kurmuyoruz. Geçici dosyayı sistem siliyor.
        guard ownership != .cancelled else { return }

        // BU GERİ ÇAĞRI DÖNER DÖNMEZ geçici dosya siliniyor. Taşımayı burada,
        // senkron olarak yapmak zorundayız — bekleyen bir continuation'a
        // bırakılamaz, çünkü uygulama arada öldürülmüş olabilir. `.foreign`
        // görev de kuruluyor: o, önceki süreçte başlatılan indirmenin ta kendisi.
        let result = Self.installDownloadedFile(at: location)

        var completion: (@Sendable (Result<Void, any Error>) -> Void)?
        var superseded: URLSessionDownloadTask?

        lock.lock()
        // Taşıma sırasında durum değişmiş olabilir; kimliğe YENİDEN bakılıyor.
        if task?.taskIdentifier == identifier {
            completion = completionHandler
            completionHandler = nil
            progressHandler = nil
            task = nil
        } else if case .success = result, let running = task {
            // Model başka bir görevin elinden kuruldu; hâlâ süren indirme
            // artık gereksiz. Bekleyenine başarı bildirip görevi durduruyoruz.
            superseded = running
            cancelledTaskIdentifiers.insert(running.taskIdentifier)
            completion = completionHandler
            completionHandler = nil
            progressHandler = nil
            task = nil
        }
        lock.unlock()

        superseded?.cancel()
        completion?(result)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        let identifier = task.taskIdentifier

        lock.lock()
        // Kapanış olayı geldi: bu kimlik bir daha görülmeyecek.
        let wasCancelled = cancelledTaskIdentifiers.remove(identifier) != nil
        let isCurrent = self.task?.taskIdentifier == identifier

        // Başarı yolu didFinishDownloadingTo'da. İptal ettiğimiz ya da
        // izlemediğimiz bir görevin hatası ise durumu DEĞİŞTİRMEMELİ: o hata
        // şu an süren indirmeye ait değil.
        guard let error, isCurrent, !wasCancelled else {
            lock.unlock()
            return
        }

        let completion = completionHandler
        completionHandler = nil
        progressHandler = nil
        self.task = nil
        lock.unlock()

        completion?(.failure(error))
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = systemCompletionHandler
        systemCompletionHandler = nil
        lock.unlock()

        // Sistem geri çağrısı ana iş parçacığında beklenir.
        if let handler {
            Task { @MainActor in handler.handler() }
        }
    }

    // MARK: Dosya yerleştirme

    static func installDownloadedFile(at location: URL) -> Result<Void, any Error> {
        let fileManager = FileManager.default
        let folder = OfflineModelManager.neuralModelFolder
        let destination = OfflineModelManager.neuralModelURL

        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            // 1,28 GB yeniden indirilebilir veri; App Store kuralı gereği
            // iCloud yedeğine girmemeli.
            OfflineModelManager.excludeFromBackup(folder)

            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: location, to: destination)

            // Boyut tutmuyorsa "kurulu" saymıyoruz: yarım dosya her özetlemede
            // model yüklemeyi patlatıp sessizce çıkarımsala düşürürdü.
            guard OfflineModelManager.isNeuralSummarizerReady() else {
                try? fileManager.removeItem(at: destination)
                return .failure(AuraError.engineFailure(String(localized: "İndirilen model dosyası eksik ya da bozuk.")))
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }
}

// MARK: - Kurulum yüzeyi

public actor NeuralModelInstaller {

    public static let shared = NeuralModelInstaller()

    private let downloader: NeuralModelDownloader
    private let physicalMemoryBytes: UInt64

    /// - Parameter physicalMemoryBytes: Bellek kapısının baktığı değer.
    ///   Testler düşük bellekli cihazı taklit etmek için veriyor; simülatör
    ///   host Mac'in belleğini bildirdiği için kapı orada hep açık.
    public init(
        downloader: NeuralModelDownloader = .shared,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) {
        self.downloader = downloader
        self.physicalMemoryBytes = physicalMemoryBytes
    }

    public nonisolated var isInstalled: Bool {
        OfflineModelManager.isNeuralSummarizerReady()
    }

    /// Bu cihaz nöral özetleyiciyi çalıştırabilir mi.
    ///
    /// Arayüz satırı buna bakıp "bu cihazda desteklenmiyor" diyebilsin diye
    /// açık. Kapı `LocalSummarizerFactory.makeDefault` ile AYNI ölçütü
    /// kullanıyor: indirilebilen ama hiç kullanılmayan bir model kalmasın.
    public nonisolated var isSupportedOnThisDevice: Bool {
        LocalSummarizerFactory.hasMemoryHeadroom(physicalBytes: physicalMemoryBytes)
    }

    /// Önceki süreçte başlatılıp sistemin sürdürdüğü bir indirme var mı.
    ///
    /// Arka plan oturumunu kurar; süren görev varsa sahiplenir, böylece
    /// ardından gelen `install` yeni indirme başlatmak yerine ona katılır.
    public func hasDownloadInFlight() async -> Bool {
        let downloader = self.downloader
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            downloader.reattachBackgroundSession { running in
                continuation.resume(returning: running)
            }
        }
    }

    public func install(progress: (@Sendable (Double) -> Void)? = nil) async throws {

        if OfflineModelManager.isNeuralSummarizerReady() {
            progress?(1.0)
            return
        }

        // BELLEK KAPISI, İNDİRMEDEN ÖNCE. Özetleyici seçimi 6 GB'ın altında
        // nöral modeli hiç kullanmıyor; kapı yalnızca orada durduğunda
        // kullanıcı 1,28 GB indiriyor, satır "kurulu" diyor, özetler
        // değişmiyor ve nedenini görecek hiçbir yer kalmıyordu.
        guard isSupportedOnThisDevice else {
            throw AuraError.engineFailure(
                String(localized: "Bu cihazın belleği Gelişmiş Özetleyici için yetersiz; en az 6 GB bellek gerekir.")
            )
        }

        // Önceki yarım kalmış deneme varsa temizle: aksi halde taşıma
        // "dosya zaten var" ile takılırdı.
        OfflineModelManager.discardIncompleteNeuralModel()

        guard let url = OfflineModelManager.NeuralModel.downloadURL else {
            throw AuraError.engineFailure(String(localized: "Model indirme adresi geçersiz."))
        }

        // Uygulama indirme sürerken öldürülüp yeniden açıldıysa görev sistemde
        // hâlâ yaşıyor. Onu önce sahipleniyoruz; `start` bekleyeni olmayan
        // bir görev görünce yenisini başlatmak yerine ona bağlanıyor.
        _ = await hasDownloadInFlight()
        try Task.checkCancellation()

        let downloader = self.downloader
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                downloader.start(from: url, progress: progress) { result in
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            downloader.cancel()
        }
    }

    public func remove() throws {
        let url = OfflineModelManager.neuralModelURL
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    public nonisolated func diskUsageBytes() -> Int64 {
        let url = OfflineModelManager.neuralModelURL
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }
}
