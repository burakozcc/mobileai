//
//  UzunKayitTests.swift
//  AuraVoiceTests
//
//  Uzun kayıt yolunun GERÇEKTEN koşturulması: sentezlenmiş bir WAV,
//  `AudioUploadPreparer`ın AAC sıkıştırması, `AudioUploadPlanner`ın parça
//  planı ve `CloudASRClient`ın çok parçalı yükleme döngüsü.
//
//  NEDEN: Bu yol README'de "Tam" işaretliydi ama hiç çalışmamıştı — bulut
//  testleri `PassthroughUploadPreparer` kullanıyor, planlayıcı testleri de
//  saf sayılarla koşuyor. AVFoundation'ın kodladığı dosyanın gerçek boyutu ve
//  süresiyle planın birbirini tuttuğu hiç görülmemişti.
//
//  SINIRI KÜÇÜLTME: Hazırlayıcı sınırı parametre olarak alıyor. 25 MB'lık
//  gerçek sınırda parçalamayı görmek için ~100 dakikalık (≈200 MB) bir WAV
//  gerekirdi; burada 75 saniyelik bir kayıt ve o kaydın KENDİ AAC boyutundan
//  türetilen küçük bir sınır kullanılıyor. Sınır ölçülen boyuttan türediği
//  için test, kodlayıcının seçtiği bit hızından bağımsız.
//
//  AAC YOKSA: Kodlayıcı bir ortamda (ör. bazı simülatör görüntüleri)
//  bulunmayabilir. AAC'ye dayanan testler `.enabled(if:)` ile önce 1
//  saniyelik bir yoklama yapıyor; kodlayıcı çalışmıyorsa test kırmızı değil
//  ATLANDI olarak görünüyor ve gerekçe test raporunda yazıyor.
//

import Testing
import Foundation
import AVFoundation
@testable import AuraVoice

// MARK: - Sentezlenmiş kayıt

enum UzunKayitSes {

    /// Uygulamanın kayıt biçimi: 16 kHz mono 16-bit PCM WAV.
    static let ornekleme: Double = 16_000

    /// 75 sn: parça planının üç parçaya bölündüğü ve son parçanın kısa
    /// kaldığı en küçük kullanışlı uzunluk (bkz. beklenen plan).
    static let sureSaniye: Double = 75

    /// Sinüs + düşük seviyeli belirlenimli gürültü yazar.
    ///
    /// NEDEN sessizlik DEĞİL: AAC sessizliği çok az baytla kodluyor. Kayıt
    /// sessizlik ve ses karışık olsaydı parçaların bit hızı eşit olmaz, tüm
    /// kayıttan ölçülen ortalama bit hızına dayanan sınır bazı parçalara
    /// yetmezdi. Gürültü kodlayıcıyı her saniye aynı bütçeyi harcamaya
    /// zorluyor; plan ortalamaya göre yapıldığı için bu varsayım şart.
    static func sentezle(saniye: Double, hedef: URL) throws {
        let ayarlar: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: ornekleme,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let dosya = try AVAudioFile(
            forWriting: hedef,
            settings: ayarlar,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let bicim = dosya.processingFormat
        let toplam = AVAudioFramePosition((saniye * ornekleme).rounded())
        let blok: AVAudioFramePosition = 16_000
        var yazilan: AVAudioFramePosition = 0
        // Doğrusal eşlik üreteci: her koşuda aynı "gürültü".
        var durum: UInt32 = 0x2545_F491

        while yazilan < toplam {
            let adet = AVAudioFrameCount(min(blok, toplam - yazilan))
            guard let tampon = AVAudioPCMBuffer(pcmFormat: bicim, frameCapacity: adet),
                  let kanal = tampon.floatChannelData?[0] else {
                throw AuraError.engineFailure("Test tamponu ayrılamadı.")
            }
            for i in 0..<Int(adet) {
                let t = Double(yazilan + AVAudioFramePosition(i)) / ornekleme
                durum = durum &* 1_664_525 &+ 1_013_904_223
                let gurultu = Float(durum >> 8) / Float(16_777_216) * 2 - 1
                kanal[i] = Float(0.25 * sin(2 * Double.pi * 440 * t)) + 0.05 * gurultu
            }
            tampon.frameLength = adet
            try dosya.write(from: tampon)
            yazilan += AVAudioFramePosition(adet)
        }
    }

    /// Bu ortamda AAC kodlama çalışıyor mu — 1 saniyelik gerçek bir deneme.
    static func aacKodlamaCalisiyor() -> Bool {
        guard let dizin = try? sozlesmeGeciciDizin() else { return false }
        defer { try? FileManager.default.removeItem(at: dizin) }

        let wav = dizin.appendingPathComponent("yoklama.wav")
        let m4a = dizin.appendingPathComponent("yoklama.m4a")
        do {
            try sentezle(saniye: 1, hedef: wav)
            try AudioUploadPreparer.encodeM4A(source: wav, startSeconds: 0, durationSeconds: 1, destination: m4a)
        } catch {
            return false
        }
        return AudioUploadPreparer.byteSize(of: m4a) > 0
    }

    /// Kaydın tamamının AAC boyutu. Sınırlar bundan türetiliyor ki test
    /// kodlayıcının seçtiği bit hızına bağlı olmasın.
    static func aacBoyutu(_ kaynak: URL, dizin: URL) throws -> Int {
        let hedef = dizin.appendingPathComponent("olcum.m4a")
        defer { try? FileManager.default.removeItem(at: hedef) }
        try AudioUploadPreparer.encodeM4A(
            source: kaynak,
            startSeconds: 0,
            durationSeconds: sureSaniye,
            destination: hedef
        )
        return AudioUploadPreparer.byteSize(of: hedef)
    }

    /// Parçalamayı zorlayan sınır.
    ///
    /// Kaydın tamamının AAC boyutunun 34/75'i: planlayıcı bununla
    /// 0,85 × 34 = 28,9 sn'lik parça hesaplıyor, bu da 30 sn'lik asgari
    /// parça süresinin altında kaldığı için parça 30 sn'ye çıkıyor. Böylece
    /// beklenen plan ölçülen bit hızından bağımsız ve elle yazılabiliyor;
    /// 30 sn'lik bir parça ise (≈ 30/75'i) sınıra rahatça sığıyor.
    static func parcalatanSinir(aacBoyutu: Int) -> Int {
        aacBoyutu * 34 / 75
    }

    static let aacYokGerekcesi: Comment =
        "AAC kodlayıcı bu ortamda çalışmıyor; sıkıştırma ve parçalama yolu burada sınanamıyor."
}

/// Gerçek hazırlayıcıyı KÜÇÜK bir sınırla çağıran sarmalayıcı.
///
/// `CloudASRClient` sınırı 25 MB'a sabitliyor; istemcinin döngüsüne
/// dokunmadan yalnız hazırlayıcının gördüğü sınırı küçültüyor. Ürettiği
/// geçici dizini de kaydediyor ki yüklemeden sonra silindiği sınansın.
private struct KucukSinirliHazirlayici: AudioUploadPreparing {
    let sinir: Int
    let dizinler: SozlesmeKutu<URL>

    func prepare(audioURL: URL, limitBytes: Int) async throws -> PreparedUpload {
        let upload = try await AudioUploadPreparer().prepare(audioURL: audioURL, limitBytes: sinir)
        if let dizin = upload.temporaryDirectory { dizinler.append(dizin) }
        return upload
    }
}

// MARK: - Testler

@Suite("Uzun kayıt — AAC sıkıştırma ve parçalama", .serialized)
struct UzunKayitTests {

    /// AAC'den çözülen dosyanın süresinde kodlayıcının ön doldurması ve son
    /// paketin dolgusu (1024 örneklik paketler, 16 kHz'de 64 ms) yüzünden
    /// küçük bir sapma olabiliyor; 0,25 sn bunu karşılıyor, yanlış kesilmiş
    /// bir parçayı (saniyeler mertebesinde) karşılamıyor.
    private static let sureToleransi = 0.25

    private func kayitHazirla() throws -> (dizin: URL, kayit: URL) {
        let dizin = try sozlesmeGeciciDizin()
        let kayit = dizin.appendingPathComponent("uzun-kayit.wav")
        try UzunKayitSes.sentezle(saniye: UzunKayitSes.sureSaniye, hedef: kayit)
        return (dizin, kayit)
    }

    @Test("Sentezlenen kayıt beklenen süre ve boyutta")
    func synthesizedRecordingIsSane() throws {
        // AAC'ye ihtiyaç duymayan ön koşul: aşağıdaki testler bu dosyaya
        // dayanıyor; kayıt yanlışsa hatanın yeri burada görünsün.
        let (dizin, kayit) = try kayitHazirla()
        defer { try? FileManager.default.removeItem(at: dizin) }

        #expect(try AudioUploadPreparer.duration(of: kayit) == 75)
        // 75 sn × 16 000 örnek × 2 bayt = 2 400 000 bayt + WAV başlığı.
        let boyut = AudioUploadPreparer.byteSize(of: kayit)
        #expect(boyut > 2_400_000)
        #expect(boyut < 2_410_000)
    }

    @Test("Sınırı aşan WAV, AAC'ye sıkıştırılınca tek parça olarak gidiyor",
          .enabled(if: UzunKayitSes.aacKodlamaCalisiyor(), UzunKayitSes.aacYokGerekcesi))
    func compressedWholeFitsInOnePart() async throws {
        let (dizin, kayit) = try kayitHazirla()
        defer { try? FileManager.default.removeItem(at: dizin) }

        let kaynakBoyutu = AudioUploadPreparer.byteSize(of: kayit)
        // WAV sınırın iki katı: sıkıştırmasız gidemez, ama 32 kbps AAC
        // (PCM'in ~1/8'i) rahatça sığar.
        let sinir = kaynakBoyutu / 2

        let upload = try await AudioUploadPreparer().prepare(audioURL: kayit, limitBytes: sinir)
        defer { upload.discardTemporaryFiles() }

        #expect(upload.parts.count == 1)
        let parca = try #require(upload.parts.first)
        #expect(parca.chunk == AudioUploadChunk(index: 0, startSeconds: 0, durationSeconds: 75))
        #expect(parca.mimeType == "audio/mp4")
        #expect(parca.fileURL.pathExtension == "m4a")
        #expect(parca.fileURL != kayit)

        let parcaBoyutu = AudioUploadPreparer.byteSize(of: parca.fileURL)
        #expect(parcaBoyutu > 0)
        #expect(parcaBoyutu <= sinir)
        // Sıkıştırma gerçekten yapıldı: en az dört kat küçük.
        #expect(parcaBoyutu * 4 < kaynakBoyutu)

        let sure = try AudioUploadPreparer.duration(of: parca.fileURL)
        #expect(abs(sure - 75) <= Self.sureToleransi)
    }

    @Test("Sıkıştırma yetmezse bindirmeli parçalara bölünüyor; toplam süre korunuyor",
          .enabled(if: UzunKayitSes.aacKodlamaCalisiyor(), UzunKayitSes.aacYokGerekcesi))
    func splitsIntoOverlappingParts() async throws {
        let (dizin, kayit) = try kayitHazirla()
        defer { try? FileManager.default.removeItem(at: dizin) }

        let aacBoyutu = try UzunKayitSes.aacBoyutu(kayit, dizin: dizin)
        let sinir = UzunKayitSes.parcalatanSinir(aacBoyutu: aacBoyutu)

        let upload = try await AudioUploadPreparer().prepare(audioURL: kayit, limitBytes: sinir)
        // Bir #require erken çıkarsa da parçalar geride kalmasın; ikinci
        // çağrı zararsız.
        defer { upload.discardTemporaryFiles() }

        // Beklenen plan (elle): 30 sn'lik parçalar, komşular 1,5 sn bindirmeli.
        //   0    – 30    (30 sn)
        //   28,5 – 58,5  (30 sn)  ← 1,5 sn önceki parçanın kuyruğu
        //   57   – 75    (18 sn)  ← son parça kaydın sonunda bitiyor
        #expect(upload.parts.map(\.chunk) == [
            AudioUploadChunk(index: 0, startSeconds: 0, durationSeconds: 30),
            AudioUploadChunk(index: 1, startSeconds: 28.5, durationSeconds: 30),
            AudioUploadChunk(index: 2, startSeconds: 57, durationSeconds: 18)
        ])
        // Sözleşme §5.2 sunucuya bu sayıyla "bindirmeyi sayma" diyor.
        #expect(AudioUploadPlanner.overlapSeconds == 1.5)

        // Her parça gerçekten kodlanmış, sınırın altında ve planlanan
        // uzunlukta. Süreler DOSYADAN okunuyor: planın söylediği değil,
        // kodlayıcının yazdığı.
        var cozulenSureler: [Double] = []
        for parca in upload.parts {
            #expect(parca.mimeType == "audio/mp4")
            let boyut = AudioUploadPreparer.byteSize(of: parca.fileURL)
            #expect(boyut > 0)
            #expect(boyut <= sinir)

            let sure = try AudioUploadPreparer.duration(of: parca.fileURL)
            #expect(abs(sure - parca.chunk.durationSeconds) <= Self.sureToleransi)
            cozulenSureler.append(sure)
        }

        // Toplam süre: parça süreleri − iki bindirme = kaydın süresi (§5.2
        // "net süre" formülünün istemci tarafı karşılığı).
        let netSure = cozulenSureler.reduce(0, +) - 2 * 1.5
        #expect(abs(netSure - 75) <= 3 * Self.sureToleransi)

        // Temizlik: geçici dizin gidiyor, kaynak kayıt kalıyor.
        let geciciDizin = try #require(upload.temporaryDirectory)
        #expect(FileManager.default.fileExists(atPath: geciciDizin.path))
        upload.discardTemporaryFiles()
        #expect(!FileManager.default.fileExists(atPath: geciciDizin.path))
        #expect(FileManager.default.fileExists(atPath: kayit.path))
    }

    @Test("30 sn'lik parça bile sınıra sığmıyorsa sessizce 413 yerine açık boyut hatası",
          .enabled(if: UzunKayitSes.aacKodlamaCalisiyor(), UzunKayitSes.aacYokGerekcesi))
    func tooSmallLimitFailsLoudly() async throws {
        let (dizin, kayit) = try kayitHazirla()
        defer { try? FileManager.default.removeItem(at: dizin) }

        // Tüm kaydın AAC boyutunun 20/75'i: planlayıcı parçayı 30 sn'ye
        // çıkarıyor (asgari süre) ama 30 sn'lik parça ≈ 30/75 — sınırı aşıyor.
        let aac = try UzunKayitSes.aacBoyutu(kayit, dizin: dizin)
        let sinir = aac * 20 / 75

        do {
            _ = try await AudioUploadPreparer().prepare(audioURL: kayit, limitBytes: sinir)
            Issue.record("Boyut hatası beklenirdi")
        } catch let error as AuraError {
            if case .audioTooLargeForCloud = error {} else {
                Issue.record("audioTooLargeForCloud beklenirdi, gelen: \(error)")
            }
        }
        #expect(FileManager.default.fileExists(atPath: kayit.path))
    }

    @Test("İstemci parçaları sırayla, tek iş kimliğiyle yüklüyor ve zamanları kaydırıyor",
          .enabled(if: UzunKayitSes.aacKodlamaCalisiyor(), UzunKayitSes.aacYokGerekcesi))
    func clientUploadsRealPartsInOrder() async throws {
        let (dizin, kayit) = try kayitHazirla()
        defer { try? FileManager.default.removeItem(at: dizin) }

        let aacBoyutu = try UzunKayitSes.aacBoyutu(kayit, dizin: dizin)
        let sinir = UzunKayitSes.parcalatanSinir(aacBoyutu: aacBoyutu)
        let dizinler = SozlesmeKutu<URL>()

        let yakalanan = SozlesmeKutu<SozlesmeIstek>()
        let ag = SozlesmeAg { request in
            let istek = SozlesmeIstek(request)
            yakalanan.append(istek)
            // Ortadaki parça sessiz: çok parçalı kayıtta bu bir hata değil.
            let govde: String
            switch istek.header("X-Aura-Part") {
            case "1/3":
                govde = #"{"text":"birinci bölüm","language":"turkish","segments":[{"start":0,"end":10,"text":"birinci bölüm"}]}"#
            case "2/3":
                govde = #"{"text":"","language":"turkish","segments":[]}"#
            default:
                govde = #"{"text":"üçüncü bölüm","language":"turkish","segments":[{"start":5,"end":9,"text":"üçüncü bölüm"}]}"#
            }
            return (sozlesmeYanit(200, request), Data(govde.utf8))
        }
        defer { ag.kapat() }

        let client = CloudASRClient(
            builder: CloudRequestBuilder(
                route: .proxy(baseURL: ag.baseURL),
                store: InMemoryCredentialStore(sessionToken: "oturum-jetonu")
            ),
            session: ag.session,
            preparer: KucukSinirliHazirlayici(sinir: sinir, dizinler: dizinler),
            retrySleep: { _ in }
        )

        let sonuc = try await client.transcribe(audioURL: kayit, languageHint: nil, jobID: "uzun-is")

        // Sessiz parça atlanıyor, kalanlar sırayla birleşiyor.
        #expect(sonuc.text == "birinci bölüm üçüncü bölüm")
        #expect(sonuc.language == "tr")
        // Üçüncü parça kayıtta 57. saniyede başlıyor: 5–9 → 62–66.
        #expect(sonuc.segments.map(\.startSeconds) == [0, 62])
        #expect(sonuc.segments.map(\.endSeconds) == [10, 66])

        let istekler = yakalanan.values
        #expect(istekler.map { $0.header("X-Aura-Part") ?? "" } == ["1/3", "2/3", "3/3"])
        #expect(istekler.map { $0.header("X-Aura-Job-Id") ?? "" } == ["uzun-is", "uzun-is", "uzun-is"])

        // Her istek gerçek AAC parçasını taşıyor.
        let dosyalar = istekler.compactMap { istek in
            istek.multipartAlanlari().first { $0.name == "file" }
        }
        #expect(dosyalar.map { $0.filename ?? "" } == ["aura-0.m4a", "aura-1.m4a", "aura-2.m4a"])
        #expect(dosyalar.map { $0.contentType ?? "" } == ["audio/mp4", "audio/mp4", "audio/mp4"])
        for dosya in dosyalar {
            #expect(!dosya.content.isEmpty)
            #expect(dosya.content.count <= sinir)
        }

        // Yükleme bitince geçici parçalar siliniyor; kaynak kayıt kalıyor.
        let geciciDizin = try #require(dizinler.values.first)
        #expect(!FileManager.default.fileExists(atPath: geciciDizin.path))
        #expect(FileManager.default.fileExists(atPath: kayit.path))
    }
}
