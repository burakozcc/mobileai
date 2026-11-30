//
//  AudioRecorderService.swift
//  AuraVoice
//
//  AVAudioEngine tabanlı kayıt servisi — 16 kHz / 16-bit / Mono PCM WAV.
//
//  Şablona göre yapılan kritik düzeltmeler:
//   1. Donanım giriş formatı (genelde 44.1/48 kHz Float32) doğrudan 16 kHz Int16
//      dosyaya yazılamaz; `AVAudioConverter` ile gerçek zamanlı dönüştürme eklendi.
//   2. `floatChannelData` yalnızca Float32 buffer'da doludur; seviye ölçümü
//      dönüştürmeden ÖNCE, giriş buffer'ı üzerinden vDSP ile RMS olarak alınır.
//   3. Swift 6 strict concurrency: tap callback gerçek zamanlı ses thread'inde
//      çalışır. `@MainActor` sınıfa dokunmaz; kilitle korunan `RecordingSink`
//      (`@unchecked Sendable`) üzerinden ilerler, UI güncellemesi 40 ms'lik
//      MainActor döngüsüyle yapılır (buffer başına `DispatchQueue.main.async` yok).
//   4. Süre, duvar saati yerine DİSKE YAZILAN frame sayısından hesaplanır →
//      duraklatma, kesinti ve yazma hatasında da doğru kalır (kota bu değere
//      göre düşülür; yazılmamış ses için dakika alınmaz).
//   5. Kayıt yalnızca arama/Siri kesintisinde değil, giriş donanımı
//      değiştiğinde (kulaklık takıp çıkarma, Bluetooth) ve medya servisleri
//      sıfırlandığında da ayakta kalmaya çalışır: motor yeni formatla yeniden
//      kurulur, kurulamazsa durum `stallReason` ile yayınlanır. Hiçbir durumda
//      ekran "Kaydediliyor" derken sessizce ölmez.
//
//  Bu dosyadaki donanım yolları (kesinti, rota değişimi, sıfırlanma) yalnızca
//  kod okumasıyla yazıldı; simülatörde mikrofon olmadığı için testler sadece
//  `RecordingSink`in dosya tarafını ve saf yardımcıları kapsıyor.
//

import Foundation
import AVFoundation
import Accelerate
import Combine

/// Kaydın kullanıcı istemeden durmasının nedeni.
///
/// Tek bir "devam edemedi" bayrağı üç ayrı durumu aynı cümleyle anlatıyordu;
/// oysa kullanıcının yapabileceği şey farklı: kesintide ve giriş kaybında
/// "devam et" işe yarayabilir, diske yazılamıyorsa yaramaz.
public enum RecordingStallReason: Sendable, Equatable {
    /// Kesinti bitti ama sistem devam etmemizi istemedi ya da motor geri
    /// gelemedi (başka bir uygulama mikrofonu aldı).
    case interruption
    /// Ses girişi değişti (kulaklık, Bluetooth, medya servisleri) ve motor
    /// yeni girişle yeniden kurulamadı.
    case inputLost
    /// Ses diske yazılamadı (çoğunlukla dolu disk).
    case writeFailed
}

@MainActor
public final class AudioRecorderService: NSObject, ObservableObject {

    // MARK: - Yayınlanan Durum

    @Published public private(set) var isRecording = false
    @Published public private(set) var isPaused = false
    /// Diske yazılan ses verisinden türetilen gerçek kayıt süresi (saniye).
    @Published public private(set) var currentDuration: TimeInterval = 0
    /// Dalga formu için normalize edilmiş (0...1) kayan seviye penceresi.
    @Published public private(set) var audioLevels: [Float]
    /// Anlık tepe seviye — kayıt butonunun nabız animasyonunu besler.
    @Published public private(set) var peakLevel: Float = 0
    /// Kayıt fiilen durdu ve kendiliğinden geri gelmedi.
    ///
    /// Bu bayrak olmadan ekran "Kaydediliyor" göstermeye devam ederken WAV'a
    /// hiçbir şey yazılmıyordu: Siri ya da alarm kesintisinden sonra kullanıcı
    /// konuşmaya devam ediyor, kayıt sessizce ölüyordu. Nedeni `stallReason`
    /// taşıyor; ikisi her zaman birlikte değişir.
    @Published public private(set) var resumeDidFail = false
    /// `resumeDidFail` doğruyken kaydın NEDEN durduğu.
    @Published public private(set) var stallReason: RecordingStallReason?

    // MARK: - Yapılandırma

    // `nonisolated`: bu sabitlere render thread'inde çalışan `RecordingSink`
    // de erişiyor. @MainActor sınıfın static üyeleri varsayılan olarak
    // MainActor'a bağlıdır ve aktör dışından okunamaz.
    public nonisolated static let targetSampleRate: Double = 16_000
    public nonisolated static let waveformResolution = 56

    /// Bu süreçte şu an yazılan dosya — açılıştaki "yarım kalan kayıt"
    /// kurtarması canlı kaydı yarım sanmasın diye (bkz.
    /// `InterruptedRecordingRecovery.swift`).
    nonisolated static let liveRecording = LiveRecordingRegistry()

    /// Kayıtların yazıldığı klasör (`Documents/Recordings`).
    public nonisolated static var recordingsDirectoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    private let levelRefreshInterval: Duration = .milliseconds(40)

    /// Motor bu kadar ölçüm turu boyunca çalışmıyor görünürse kurtarma
    /// denenir (25 × 40 ms = 1 sn). Tek turda karar vermek, motorun
    /// yeniden kurulduğu anı arıza sanardı.
    private static let unhealthyTickLimit = 25
    /// Yeniden kurulum fırtınası sınırı: bu pencere içinde bu kadar denemeden
    /// sonra vazgeçip durumu kullanıcıya bırakıyoruz. Yeniden kurulumun
    /// kendisi yeni bir yapılandırma değişikliği tetikleyebilir; sınırsız
    /// döngü pili yer ve dosyaya parça parça ses yazar.
    private static let rebuildWindowSeconds: TimeInterval = 10
    private static let rebuildLimit = 4

    // MARK: - Özel

    private var engine: AVAudioEngine?
    private var sink: RecordingSink?
    private var meterTask: Task<Void, Never>?
    /// `deinit` nonisolated'dır ve `NSObjectProtocol` Sendable değildir;
    /// bu yüzden token'lar bilinçli olarak izolasyon dışında tutulur.
    nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?
    nonisolated(unsafe) private var configurationObserver: NSObjectProtocol?
    nonisolated(unsafe) private var mediaResetObserver: NSObjectProtocol?
    private var currentFileURL: URL?

    /// Kaydın tamamının dalga formu özeti (not kartı önizlemesi için).
    private var overview = WaveformOverview()

    /// Giriş donanımı değişti; motor bir sonraki başlatmada yeni formatla
    /// baştan kurulmalı. Eski tap eski formatla takılı — öylece
    /// `engine.start()` çağırmak format uyuşmazlığıyla patlar.
    private var inputNeedsRebuild = false
    /// Medya servisleri sıfırlandı: oturum kategorisi de baştan kurulmalı.
    private var sessionNeedsReset = false
    private var unhealthyTicks = 0
    private var recentRebuilds: [Date] = []

    public override init() {
        self.audioLevels = AudioWaveformProcessor.emptyWindow(resolution: Self.waveformResolution)
        super.init()
        observeInterruptions()
        observeEngineChanges()
    }

    deinit {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        if let mediaResetObserver {
            NotificationCenter.default.removeObserver(mediaResetObserver)
        }
    }

    // MARK: - İzin

    public static var microphonePermission: AVAudioApplication.recordPermission {
        AVAudioApplication.shared.recordPermission
    }

    @discardableResult
    public static func requestMicrophonePermission() async -> Bool {
        if AVAudioApplication.shared.recordPermission == .granted { return true }
        return await AVAudioApplication.requestRecordPermission()
    }

    // MARK: - Kayıt Kontrolü

    @discardableResult
    public func startRecording() throws -> URL {
        guard !isRecording else {
            guard let url = currentFileURL else { throw AuraError.audioEngineFailure(String(localized: "Aktif dosya yok.")) }
            return url
        }
        guard Self.microphonePermission == .granted else {
            throw AuraError.microphonePermissionDenied
        }

        try configureSession()

        let fileURL = Self.makeRecordingURL()
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AuraError.audioEngineFailure(String(localized: "Giriş formatı hazır değil (rota bulunamadı)."))
        }

        let sink: RecordingSink
        do {
            sink = try RecordingSink(url: fileURL, inputFormat: inputFormat)
        } catch {
            throw AuraError.audioEngineFailure(error.localizedDescription)
        }

        Self.installTap(on: inputNode, format: inputFormat, sink: sink)

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            sink.close()
            try? FileManager.default.removeItem(at: fileURL)
            throw AuraError.audioEngineFailure(error.localizedDescription)
        }

        self.engine = engine
        self.sink = sink
        self.currentFileURL = fileURL

        // Sıra önemli. Önce süreç içi işaret: arka plandaki kurtarma, aktif
        // anahtarın yeni dosyayı gösterdiği hiçbir anda onu "yarım kalmış"
        // görmemeli. Sonra önceki oturumdan kalan ad kenara alınıyor — yoksa
        // `markActive` üzerine yazar ve o dosya bir sonraki temizlikte yetim
        // diye silinirdi.
        Self.liveRecording.set(fileURL.lastPathComponent)
        Self.stashInterruptedRecording(replacingWith: fileURL.lastPathComponent)
        Self.markActive(fileURL)

        self.isRecording = true
        self.isPaused = false
        // Önceki kaydın uyarısı yeni kayda taşınmasın.
        setStall(nil)
        self.pausedByInterruption = false
        self.inputNeedsRebuild = false
        self.sessionNeedsReset = false
        self.unhealthyTicks = 0
        self.recentRebuilds = []
        self.currentDuration = 0
        self.audioLevels = AudioWaveformProcessor.emptyWindow(resolution: Self.waveformResolution)
        self.overview = WaveformOverview()
        self.peakLevel = 0

        startMeterLoop()
        return fileURL
    }

    /// Kullanıcının kendi duraklatması.
    public func pauseRecording() {
        pauseRecording(byInterruption: false)
    }

    /// - Parameter byInterruption: Duraklatmayı sistem mi yaptı.
    ///   Kesintinin bitmesi YALNIZCA sistemin duraklattığı kaydı geri
    ///   başlatmalı; kullanıcının bilerek kapattığı mikrofonu geri açmak
    ///   izin verilmemiş bir kayıt demek.
    private func pauseRecording(byInterruption: Bool) {
        guard isRecording, !isPaused, let engine else { return }
        pausedByInterruption = byInterruption
        engine.pause()
        sink?.setPaused(true)
        isPaused = true
    }

    @discardableResult
    public func resumeRecording() -> Bool {
        guard isRecording, isPaused else { return false }

        // Diske yazılamıyorken devam etmek, ekranda "Kaydediliyor" yazıp
        // hiçbir şey kaydetmemek demek: sink ilk hatadan sonra tampon kabul
        // etmiyor. Kullanıcının bu durumda yapabileceği tek şey kaydı bitirmek.
        guard stallReason != .writeFailed else { return false }

        let needsRebuild = inputNeedsRebuild || engine == nil
        do {
            if needsRebuild {
                // Giriş donanımı duraklama sırasında değişti: eski tap eski
                // formatla takılı, motor baştan kurulmalı.
                try rebuildEngine()
            } else if let engine {
                // `.shouldResume` gelmeyen kesintide oturum geri alınmamıştı; elle
                // devam denemesinde tekrar deniyoruz, aksi halde `engine.start()`
                // sessizce patlıyor ve kullanıcı ekranın yalanını görüyor.
                try? AVAudioSession.sharedInstance().setActive(true, options: [])
                try engine.start()
            }
            sink?.setPaused(false)
            isPaused = false
            setStall(nil)
            pausedByInterruption = false
            unhealthyTicks = 0
            return true
        } catch {
            // Motor geri gelmezse kaydı kapatmak yerine duraklatılmış bırakıyoruz;
            // kullanıcı durdurup mevcut sesi işleyebilir. Ama bunu SESSİZCE
            // yapmak, ekranda "Kaydediliyor" yazarken hiçbir şey yazmamak
            // demekti — arayüz bayraktan haberdar olmalı.
            setStall(needsRebuild ? .inputLost : .interruption)
            print("[AuraVoice] Kayıt devam ettirilemedi: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    public func stopRecording() -> (fileURL: URL?, duration: TimeInterval) {
        guard isRecording else { return (nil, 0) }

        meterTask?.cancel()
        meterTask = nil

        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil

        // Süre KAPANIŞTAN SONRA okunuyor. `close()` kuyruktaki son tamponları
        // diske indiriyor ve çerçeve sayacı ancak başarılı yazmadan sonra
        // ilerliyor; önce okusaydık kuyrukta bekleyen ses süreye girmezdi.
        let finishedSink = sink
        finishedSink?.close()
        let duration = finishedSink?.recordedSeconds ?? currentDuration
        sink = nil

        let file = currentFileURL
        currentFileURL = nil
        Self.clearActive()
        Self.liveRecording.set(nil)
        isRecording = false
        isPaused = false
        pausedByInterruption = false
        inputNeedsRebuild = false
        sessionNeedsReset = false
        unhealthyTicks = 0
        currentDuration = duration
        peakLevel = 0

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return (file, duration)
    }

    /// Kaydı iptal eder ve ses dosyasını diskten siler (kota düşülmez).
    public func cancelRecording() {
        let result = stopRecording()
        if let url = result.fileURL {
            try? FileManager.default.removeItem(at: url)
        }
        currentDuration = 0
        audioLevels = AudioWaveformProcessor.emptyWindow(resolution: Self.waveformResolution)
        overview = WaveformOverview()
    }

    /// Kaydın TAMAMINI temsil eden dalga formu önizlemesi.
    ///
    /// `audioLevels` yalnızca son ~2 saniyeyi tutan canlı pencere; not
    /// kartının önizlemesi ondan üretilince 40 dakikalık toplantı son iki
    /// saniyesinin şeklini taşıyordu. Durdurmadan sonra da okunabilir: özet
    /// bir sonraki kayıt başlayana kadar duruyor.
    public func waveformPreview(count: Int) -> [Float] {
        overview.preview(count: count)
    }

    // MARK: - Oturum

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        // `allowBluetooth` yeni SDK'da `allowBluetoothHFP` olarak yeniden
        // adlandırıldı. Dağıtım hedefi iOS 17 olduğu için her iki isim de
        // desteklenecek şekilde ayrılıyor.
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
        if #available(iOS 26.0, *) {
            options.insert(.allowBluetoothHFP)
        } else {
            options.insert(.allowBluetooth)
        }

        // `.voiceChat` modu donanımsal yankı bastırmayı (AEC) devreye alır —
        // hoparlörden gelen karşı taraf sesi kaydı bozmaz.
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
        try? session.setPreferredSampleRate(Self.targetSampleRate)
        try? session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true, options: [])
    }

    /// Tap'i izolasyon DIŞINDA kurar.
    ///
    /// Tap bloğu gerçek zamanlı ses thread'inde çağrılıyor. Blok `@MainActor`
    /// bir metodun içinde yazılırsa derleyici onu ana aktöre bağlı sayabiliyor
    /// (blok tipinin `@Sendable` işaretli olup olmadığı SDK sürümüne bağlı) ve
    /// Swift 6 çalışma zamanı ilk tamponda "yanlış kuyruk" diye süreci
    /// öldürüyor. `nonisolated static` bağlamda bu belirsizlik yok.
    private nonisolated static func installTap(
        on node: AVAudioNode,
        format: AVAudioFormat,
        sink: RecordingSink
    ) {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            // Gerçek zamanlı ses thread'i: yalnızca kilitli/lock-free işler.
            sink.consume(buffer)
        }
    }

    private func observeInterruptions() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleInterruption(rawType: raw, rawOptions: rawOptions)
            }
        }
    }

    /// Duraklatmayı KİM yaptı.
    ///
    /// Kullanıcı bilerek duraklattıysa kesintinin bitmesi kaydı geri
    /// başlatmamalı: `sink?.setPaused(false)` kullanıcının kapattığı mikrofonu
    /// geri açardı ve ekran, izin verilmemiş bir kaydı onaylar hâle gelirdi.
    private var pausedByInterruption = false

    private func handleInterruption(rawType: UInt?, rawOptions: UInt?) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            if isRecording, isPaused, stallReason == .inputLost {
                // Motorun "yapılandırma değişti" bildirimi kesinti
                // bildiriminden ÖNCE gelebiliyor: o durumda kayıt çoktan
                // "giriş kayboldu" diye durmuş oluyor ve aşağıdaki duraklatma
                // hiçbir şey yapmıyor. Duruşun asıl sebebi kesinti; bittiğinde
                // devam denenebilsin diye sahipliği sisteme veriyoruz.
                pausedByInterruption = true
            } else {
                // Gelen arama / Siri: motoru duraklat, dosyayı koru.
                pauseRecording(byInterruption: true)
            }
        case .ended:
            // Kayıt yokken ya da duraklatmayı kullanıcı yaptıysa dokunma.
            guard isRecording, pausedByInterruption else { return }
            pausedByInterruption = false
            // `.shouldResume` OKUNMALI. Sistem bazı kesintilerden sonra devam
            // edilmemesini söylüyor (başka bir uygulama sesi ele geçirdi);
            // koşulsuz `engine.start()` çağırmak sessizce başarısız oluyor ve
            // kayıt ölü devam ediyordu.
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions ?? 0)
            guard options.contains(.shouldResume) else {
                setStall(.interruption)
                return
            }
            do {
                try AVAudioSession.sharedInstance().setActive(true, options: [])
                resumeRecording()
            } catch {
                setStall(.interruption)
                print("[AuraVoice] Ses oturumu geri alınamadı: \(error.localizedDescription)")
            }
        @unknown default:
            break
        }
    }

    /// `resumeDidFail` ile `stallReason`ı birlikte değiştirir; ikisi ayrışırsa
    /// ekran uyarıyı gösterip nedenini gösteremezdi (ya da tersi).
    private func setStall(_ reason: RecordingStallReason?) {
        stallReason = reason
        resumeDidFail = reason != nil
    }

    // MARK: - Giriş değişimi

    /// Giriş donanımı ve medya servisleri bildirimlerini dinler.
    ///
    /// Eskiden yalnızca kesinti dinleniyordu. Kayıt sırasında kulaklık takılıp
    /// çıkarıldığında donanım formatı değişiyor, AVAudioEngine kendini
    /// durdurup yalnızca bu bildirimi yolluyor; kimse dinlemediği için ekran
    /// "KAYDEDİLİYOR" yazarken sayaç donuyor ve WAV'a tek bayt gitmiyordu.
    private func observeEngineChanges() {
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // `Notification` Sendable değil; aktöre yalnızca gönderenin
            // kimliği taşınıyor.
            let source = (notification.object as? AVAudioEngine).map { ObjectIdentifier($0) }
            MainActor.assumeIsolated {
                self?.scheduleInputRecovery(source: source, resetSession: false)
            }
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleInputRecovery(source: nil, resetSession: true)
            }
        }
    }

    /// Kurtarmayı bir sonraki ana aktör turuna erteler.
    ///
    /// Yapılandırma bildirimi motorun kendi iç kuyruğundan geliyor ve gönderen
    /// taraf bu blok dönene kadar bekleyebiliyor. Motoru AYNI çağrı içinde
    /// söküp atmak, bizi bekleyen kuyruğu bizim beklememiz demek olurdu.
    private func scheduleInputRecovery(source: ObjectIdentifier?, resetSession: Bool) {
        Task { [weak self] in
            self?.handleInputChange(source: source, resetSession: resetSession)
        }
    }

    private func handleInputChange(source: ObjectIdentifier?, resetSession: Bool) {
        guard isRecording else { return }
        if !resetSession {
            // Başka bir motorun (ya da çoktan bıraktığımız eski motorun)
            // bildirimi bizi ilgilendirmiyor.
            guard let engine, source == ObjectIdentifier(engine) else { return }
        }
        recoverInput(resetSession: resetSession)
    }

    /// Motoru güncel girişle yeniden kurmayı dener; olmazsa kaydı
    /// duraklatılmış bırakıp durumu yayınlar.
    private func recoverInput(resetSession: Bool) {
        guard isRecording, stallReason != .writeFailed else { return }
        if resetSession { sessionNeedsReset = true }

        guard !isPaused else {
            // Duraklatılmış kayıtta motoru ŞİMDİ başlatmak, kullanıcının (ya
            // da sistemin) kapattığı mikrofonu geri açmak olurdu. Yeniden
            // kurulum devam anına bırakılıyor.
            inputNeedsRebuild = true
            return
        }

        let now = Date()
        recentRebuilds = recentRebuilds.filter { now.timeIntervalSince($0) < Self.rebuildWindowSeconds }
        guard recentRebuilds.count < Self.rebuildLimit else {
            print("[AuraVoice] Ses girişi art arda değişti; yeniden kurulumdan vazgeçildi.")
            stallForLostInput()
            return
        }
        recentRebuilds.append(now)

        do {
            try rebuildEngine()
            unhealthyTicks = 0
        } catch {
            print("[AuraVoice] Ses girişi yeniden kurulamadı: \(error.localizedDescription)")
            stallForLostInput()
        }
    }

    /// Giriş geri gelmedi: kayıt fiilen durdu, bunu ekrana söyle.
    private func stallForLostInput() {
        // Motor hâlâ ayaktaysa mikrofonu açık tutmasın: sink duraklatıldığı
        // için gelen ses zaten hiçbir yere gitmiyor.
        engine?.pause()
        sink?.setPaused(true)
        inputNeedsRebuild = true
        pausedByInterruption = false
        isPaused = true
        setStall(.inputLost)
    }

    /// Taze bir motor kurar, sink'in dönüştürücüsünü yeni giriş formatına
    /// çevirir ve kaydı AYNI dosyaya sürdürür.
    ///
    /// Eski motor yeniden kullanılmıyor: yapılandırma değişikliğinden sonra
    /// giriş düğümünün hangi formatı bildireceği cihazda doğrulanmadı.
    /// Başlatmadaki yolun (yeni motor → format oku → tap → başlat) aynısını
    /// izlemek, bilinen tek çalışan sıra.
    private func rebuildEngine() throws {
        guard let sink else {
            throw AuraError.audioEngineFailure(String(localized: "Aktif dosya yok."))
        }

        if let old = engine {
            old.inputNode.removeTap(onBus: 0)
            old.stop()
        }
        engine = nil

        if sessionNeedsReset {
            // Medya servisleri sıfırlandığında kategori ve etkinlik de gider.
            try configureSession()
        } else {
            try AVAudioSession.sharedInstance().setActive(true, options: [])
        }

        let fresh = AVAudioEngine()
        let inputNode = fresh.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AuraError.audioEngineFailure(String(localized: "Giriş formatı hazır değil (rota bulunamadı)."))
        }

        try sink.reconfigure(inputFormat: inputFormat)
        Self.installTap(on: inputNode, format: inputFormat, sink: sink)

        fresh.prepare()
        do {
            try fresh.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw AuraError.audioEngineFailure(error.localizedDescription)
        }

        engine = fresh
        inputNeedsRebuild = false
        sessionNeedsReset = false
    }

    // MARK: - Ölçüm Döngüsü

    private func startMeterLoop() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.levelRefreshInterval ?? .milliseconds(40))
                guard let self, let sink = self.sink else { return }
                self.surfaceWriteFailure(of: sink)
                self.ingest(level: sink.currentLevel, seconds: sink.recordedSeconds)
                self.watchEngineHealth(of: sink)
            }
        }
    }

    private func ingest(level: Float, seconds: Double) {
        // Duraklatmada çubuklar sıfıra doğru sönümlenir, sıfırlanmaz.
        let target = isPaused ? AudioWaveformProcessor.silenceFloor : max(AudioWaveformProcessor.silenceFloor, level)
        let previous = audioLevels.last ?? AudioWaveformProcessor.silenceFloor
        let smoothed = AudioWaveformProcessor.smooth(previous: previous, target: target)

        audioLevels = AudioWaveformProcessor.advance(window: audioLevels, with: smoothed)
        peakLevel = min(1.0, target)
        currentDuration = seconds

        // Özete yalnızca gerçekten kaydedilen anlar giriyor: duraklatma
        // sırasında dosyaya ses gitmiyor, önizlemede de boşluk olmamalı.
        if !isPaused { overview.append(target) }
    }

    /// Diske yazma hatasını ekrana çıkarır.
    ///
    /// Eskiden hata yalnızca konsola yazılıyordu: disk dolduğunda sayaç
    /// ilerlemeye, ekran "KAYDEDİLİYOR" göstermeye devam ediyor, kullanıcı
    /// sesin eksik olduğunu ancak kaydı bitirince görüyordu.
    private func surfaceWriteFailure(of sink: RecordingSink) {
        guard stallReason != .writeFailed, let failure = sink.writeFailure else { return }
        print("[AuraVoice] Kayıt diske yazılamadı, durduruluyor: \(failure)")

        // Mikrofonu açık tutmanın anlamı yok: gelen ses hiçbir yere gitmiyor.
        engine?.pause()
        sink.setPaused(true)
        pausedByInterruption = false
        isPaused = true
        setStall(.writeFailed)
    }

    /// Bildirim gelmeden duran motoru yakalar.
    ///
    /// Yapılandırma bildirimi tek savunma hattı olmasın: motor herhangi bir
    /// sebeple durmuşsa ya da dönüştürücü art arda hata veriyorsa (format
    /// değişmiş ama bildirim ulaşmamış) kayıt yine sessizce ölürdü.
    private func watchEngineHealth(of sink: RecordingSink) {
        guard isRecording, !isPaused else {
            unhealthyTicks = 0
            return
        }
        let isRunning = engine?.isRunning ?? false
        guard !isRunning || sink.isConversionFailing else {
            unhealthyTicks = 0
            return
        }
        unhealthyTicks += 1
        guard unhealthyTicks >= Self.unhealthyTickLimit else { return }
        unhealthyTicks = 0
        recoverInput(resetSession: false)
    }

    // MARK: - Dosya

    /// Yetim temizliğinin dokunmaması gereken dosyayı işaretler.
    ///
    /// Dosya kayıt başlar başlamaz oluşuyor, notu ise ancak kayıt bitince
    /// yazılıyor. Widget/Siri yolunda kayıt açılıştaki temizlikten birkaç yüz
    /// ms sonra başladığı için tam bu pencerede çakışma oluyordu: dosya unlink
    /// ediliyor, recorder açık inode'a yazmaya devam ediyor, sonuçta WAV yok.
    nonisolated static func markActive(_ url: URL) {
        AuraSharedContract.sharedDefaults().set(
            url.lastPathComponent,
            forKey: AuraSharedContract.activeRecordingKey
        )
    }

    nonisolated static func clearActive() {
        AuraSharedContract.sharedDefaults().removeObject(forKey: AuraSharedContract.activeRecordingKey)
    }

    /// Şu an yazılmakta olan dosyanın adı (varsa).
    public nonisolated static func activeRecordingFileName() -> String? {
        AuraSharedContract.sharedDefaults().string(forKey: AuraSharedContract.activeRecordingKey)
    }

    private static func makeRecordingURL() -> URL {
        let directory = recordingsDirectoryURL
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory.appendingPathComponent("rec_\(UUID().uuidString).wav")
    }
}

// MARK: - RecordingSink

/// Ses render thread'i ile MainActor arasındaki sınırı yöneten yardımcı.
/// Tüm mutable durum `NSLock` ile korunur; dosya yazımı ayrı bir seri kuyruğa
/// devredilir ki render thread'i disk I/O nedeniyle takılmasın.
///
/// `private` değil: dosya tarafı (kapanışta kuyruğun boşalması, sayacın
/// dosyayla eşleşmesi) mikrofon olmadan, elle üretilmiş tamponlarla
/// sınanabiliyor.
final class RecordingSink: @unchecked Sendable {

    /// Dönüştürücü bu kadar tamponu art arda çeviremezse giriş formatının
    /// değiştiği varsayılır (1024 çerçevelik tamponla kabaca yarım saniye).
    static let conversionFailureLimit = 25

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "com.auravoice.audio.write", qos: .userInitiated)

    /// Yalnızca `writeQueue` üzerinde okunur/yazılır (kurucudan sonra).
    /// Opsiyonel, çünkü `close()` dosyayı açıkça bırakıyor: WAV başlığındaki
    /// boyut alanları dosya nesnesi serbest kalınca yazılıyor ve bunu
    /// "sink bir ara serbest kalır"a bırakmak, işleme motorunun yarım
    /// başlıklı dosyayı açması demek olabilirdi.
    private var file: AVAudioFile?
    private let targetFormat: AVAudioFormat

    // Giriş donanımı kayıt sırasında değişebildiği için dönüştürücü sabit
    // değil; kilit altında değiştirilip render thread'inde kilit altında
    // okunuyor.
    private var _converter: AVAudioConverter
    private var _ratio: Double

    private var _level: Float = 0
    private var _writtenFrames: AVAudioFramePosition = 0
    private var _isPaused = false
    private var _isClosed = false
    private var _writeFailure: String?
    private var _conversionFailures = 0

    init(url: URL, inputFormat: AVAudioFormat) throws {
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: AudioRecorderService.targetSampleRate,
            channels: 1,
            interleaved: true
        ) else {
            throw AuraError.audioEngineFailure(String(localized: "Hedef ses formatı oluşturulamadı."))
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: target) else {
            throw AuraError.audioEngineFailure(String(localized: "Format dönüştürücü oluşturulamadı."))
        }

        // `commonFormat`/`interleaved` verilerek dosyanın processingFormat'ı
        // hedef formatla birebir eşitlenir; aksi halde `write(from:)` exception atar.
        self.file = try AVAudioFile(
            forWriting: url,
            settings: target.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
        self._converter = converter
        self.targetFormat = target
        self._ratio = target.sampleRate / inputFormat.sampleRate
    }

    /// Giriş formatı değiştiğinde dönüştürücüyü yeniler; dosya ve sayaç aynı
    /// kalır, kayıt aynı WAV'a devam eder.
    func reconfigure(inputFormat: AVAudioFormat) throws {
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw AuraError.audioEngineFailure(String(localized: "Format dönüştürücü oluşturulamadı."))
        }
        lock.lock()
        _converter = converter
        _ratio = targetFormat.sampleRate / inputFormat.sampleRate
        _conversionFailures = 0
        lock.unlock()
    }

    // MARK: Render thread

    func consume(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let paused = _isPaused
        let closed = _isClosed
        let failed = _writeFailure != nil
        let converter = _converter
        let ratio = _ratio
        lock.unlock()
        // İlk yazma hatasından sonra tampon kabul edilmiyor: disk doluyken
        // araya sıkışan tek tük tamponlar dosyada delikli bir kayıt bırakırdı.
        guard !paused, !closed, !failed else { return }

        updateLevel(from: buffer)

        guard let converted = convert(buffer, using: converter, ratio: ratio) else { return }
        let frames = AVAudioFramePosition(converted.frameLength)
        guard frames > 0 else { return }

        let box = BufferBox(buffer: converted)
        writeQueue.async { [weak self] in
            guard let self else { return }

            // Burada `_isClosed` DENETLENMİYOR. Eskiden denetleniyordu ve
            // `close()` bayrağı kuyruğu beklemeden ÖNCE kaldırdığı için
            // durdurma anında kuyrukta bekleyen bütün tamponlar yazılmadan
            // düşüyordu. Kapalıyken yeni tampon zaten yukarıda reddediliyor;
            // kuyruğa girmiş olan her şey diske inmeli.
            self.lock.lock()
            let alreadyFailed = self._writeFailure != nil
            self.lock.unlock()
            guard !alreadyFailed else { return }

            // Kapanıştan sonra dosya bırakılmış olur; kuyruk seri olduğu
            // için buraya ancak kapanıştan ÖNCE sıraya girmiş bloklar gelir.
            guard let file = self.file else { return }

            do {
                try file.write(from: box.buffer)
                // Sayaç yazmadan SONRA ilerliyor. Önce ilerlediğinde süre (ve
                // ondan hesaplanan kota) diske hiç inmemiş sesi de sayıyordu.
                self.lock.lock()
                self._writtenFrames += frames
                self.lock.unlock()
            } catch {
                self.lock.lock()
                if self._writeFailure == nil {
                    self._writeFailure = error.localizedDescription
                }
                self.lock.unlock()
                print("[AuraVoice] Ses yazma hatası: \(error.localizedDescription)")
            }
        }
    }

    private func convert(
        _ buffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        ratio: Double
    ) -> AVAudioPCMBuffer? {
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return nil
        }

        // `AVAudioConverter`ın girdi bloğu `@Sendable`: `var` yakalamak ve
        // Sendable olmayan `AVAudioPCMBuffer` taşımak Swift 6'da uyarı üretir.
        // Tek seferlik tüketimi kilitli bir kutuya devrediyoruz.
        let input = ConverterInput(buffer: buffer)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            guard let next = input.take() else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            inputStatus.pointee = .haveData
            return next
        }

        switch status {
        case .haveData, .inputRanDry:
            noteConversion(failed: false)
            return output.frameLength > 0 ? output : nil
        case .endOfStream:
            return nil
        case .error:
            // Tek tük hata konsola; art arda gelirse `isConversionFailing`
            // servise "giriş değişti" der. Eskiden bu yol tamamen sessizdi.
            noteConversion(failed: true)
            print("[AuraVoice] Dönüştürme hatası: \(conversionError?.localizedDescription ?? "bilinmiyor")")
            return nil
        @unknown default:
            return nil
        }
    }

    private func noteConversion(failed: Bool) {
        lock.lock()
        _conversionFailures = failed ? _conversionFailures + 1 : 0
        lock.unlock()
    }

    private func updateLevel(from buffer: AVAudioPCMBuffer) {
        let frameCount = vDSP_Length(buffer.frameLength)
        guard frameCount > 0, let channels = buffer.floatChannelData else { return }

        var rms: Float = 0
        vDSP_rmsqv(channels[0], 1, &rms, frameCount)

        let shaped = AudioWaveformProcessor.normalize(rms: rms)

        lock.lock()
        _level = shaped
        lock.unlock()
    }

    // MARK: MainActor tarafı

    var currentLevel: Float {
        lock.lock(); defer { lock.unlock() }
        return _level
    }

    /// Diske BAŞARIYLA yazılmış çerçeve sayısı.
    var recordedFrames: AVAudioFramePosition {
        lock.lock(); defer { lock.unlock() }
        return _writtenFrames
    }

    var recordedSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(_writtenFrames) / targetFormat.sampleRate
    }

    /// İlk yazma hatasının açıklaması; hata yoksa `nil`.
    var writeFailure: String? {
        lock.lock(); defer { lock.unlock() }
        return _writeFailure
    }

    /// Dönüştürücü art arda hata veriyor mu.
    var isConversionFailing: Bool {
        lock.lock(); defer { lock.unlock() }
        return _conversionFailures >= Self.conversionFailureLimit
    }

    func setPaused(_ paused: Bool) {
        lock.lock()
        _isPaused = paused
        if paused { _level = 0 }
        lock.unlock()
    }

    func close() {
        lock.lock()
        _isClosed = true
        lock.unlock()
        // Kuyruktaki son buffer'lar diske inene kadar bekle. Bayrak yeni
        // tampon girişini kesiyor; kuyruğa girmiş olanlar yazılıyor. Ardından
        // dosya bırakılıyor ki başlık bu çağrı dönmeden kesinleşsin.
        writeQueue.sync {
            self.file = nil
        }
    }

    /// `AVAudioPCMBuffer` Sendable değil; dönüştürülmüş buffer'ın tek sahibi
    /// bu kutu olduğu için kuyruğa taşınması güvenlidir.
    private struct BufferBox: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    /// Dönüştürücünün girdi bloğuna tek seferlik buffer sunar. Blok `@Sendable`
    /// olduğu için doğrudan `var` yakalamak yerine bu kutu kullanılır.
    private final class ConverterInput: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: AVAudioPCMBuffer?

        init(buffer: AVAudioPCMBuffer) {
            self.buffer = buffer
        }

        /// İlk çağrıda buffer'ı verir, sonrakilerde nil — dönüştürücü aynı
        /// veriyi iki kez işlemesin.
        func take() -> AVAudioPCMBuffer? {
            lock.lock()
            defer { lock.unlock() }
            defer { buffer = nil }
            return buffer
        }
    }
}
