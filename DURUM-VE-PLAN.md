# AuraVoice — Durum ve Plan

Bu belge 1 Aralık 2026'da uygulamanın tamamı dokuz alt sisteme bölünüp okunarak üretildi. Her kusur iddiası iki bağımsız okuyucuya çürütülmeye verildi; aşağıdakiler ayakta kalanlar. Bulgular **kod okumasına** dayanıyor: uygulama hâlâ hiçbir cihazda çalıştırılmadı.

## Bugüne kadar yapılanlar

- Kayıt, cihaz içi deşifre ve özetleme, konuşmacı ayrıştırma, not detayı, takvim/arama tetikleyicileri, Siri, widget.
- Sekiz dilde yerelleştirme (tr, en, zh-Hans, hi, es, fr, ar, bn); karar/aksiyon ayrımı sekiz dilde.
- İki havuzlu kota (cihaz içi / bulut): ücretsiz 20/10, Pro 250/200 dakika.
- Çevrimdışı tüketimin kümülatif sayaçla sunucuya bildirilmesi (`QuotaSyncService`).
- Proxy sözleşmesi (`PROXY-SOZLESMESI.md`) ve derleyicinin bakmadığı hatalar için iki denetim betiği (`Tools/`).

## Çalışma sırası

1. **Dalga 1 — para, veri ve güven kaybettirenler:** çökme, veri kaybı ve güvenlik sınıfındaki kusurlar.
2. **Dalga 2 — kullanıcıya yanlış söz veren metinler ve ölü yollar.**
3. **Dalga 3 — sözleşme ile kodun ayrıştığı yerler ve istemcide eksik bulut parçaları** (oturum jetonu akışı, kota tükenmesi hatası).
4. **Dalga 4 — kalan yanlış davranışlar ve test boşlukları.**

Her dalga kendi dalında yapılır, push öncesi çok ajanlı incelemeden geçer ve CI yeşil olmadan `main`e girmez.

## Dalga 1 sonucu

`dalga-1` dalı üç commit'le `main`e girdi: `4bafaa1` (incelemenin doğruladığı kusurlar, 92 düzeltme, sekiz ayrık dosya grubu), `b58efea` (gruplar arası bağlantılar + CI'ın yakaladığı önbellek hatası), `3f6def8` (gerileme incelemesinin bulduğu dört hata). Dalın son CI koşusu (run 46529385236) yeşil: **717 test / 141 suite**, sekiz `.lproj` ve iki gizlilik manifesti pakette. Aynı dalın ilk koşusu kırmızıydı ve bunu CI yakaladı: model dosyası boyutu `URL.resourceValues` ile okunuyordu, sonuç URL nesnesinde önbelleğe alındığı için tamamlanmış dosya hâlâ yarım görünüyordu (`b58efea` ile düzeldi). Aşağıdaki özet commit mesajlarından ve CI günlüğünden; tek tek satırların durumu için "Doğrulanmış kusurlar" listesi dalga 1 ÖNCESİ anlık görüntü olarak bırakıldı.

### Kapanan kusur sınıfları

- **Çökme:** 512 jetonu aşan istemde llama.cpp'nin süreci düşürmesi (istem `n_batch` dilimleriyle veriliyor); bozuk bilet metninin imza doğrulamasından önce çökertmesi.
- **Veri kaybı — kayıt:** durdurmanın yeniden girişe açık olması; kapanışta kuyruktaki tamponların atılması; disk yazma hatasının yutulması; rota/format değişimi ve medya servisleri sıfırlanmasının dinlenmemesi; kayıt SIRASINDA ölen oturumun sesinin kaybolması (açılışta WAV başlığı onarılıp `.failed` not olarak kurtarılıyor); açılış kurtarmasının yeni başlamış canlı kaydı yarım sanıp silmesi; disk dolduğunda not yazılamayan sesin yetim diye silinmesi.
- **Veri kaybı — not ve kota:** görev işaretlerinin bayat kopyayla ezilmesi; bilet dakikasının yenileme/plan/senkronda silinmesi (plan ve ek kovası ayrıldı).
- **Güvenlik / para:** bozdurulmuş biletin ikinci kez bozdurulması; yarım yazılmış dönem başının "ay doldu" sayılıp bedava aylık dolum vermesi; uygulamaya gömülen ikili çerçevenin yalnız bayt sayısıyla doğrulanması (sha256 pini eklendi ve **CI'da gerçek indirmede sınandı**, run 46525953588).
- **Ölü yollar:** başarısız notun yeniden işlenememesi (not detayından yeniden işleme); konuşmacı ayrıştırma modelinin hiç indirilmemesi; arka plan indirme oturumunun açılışta sahiplenilmemesi; desteklemeyen cihazda nöral modelin indirilebilmesi.
- **Bulut:** kota tükenmesinin (HTTP 402) ayrı ve yedeklenemez hata olması; yanıltıcı "ses cihazdan çıkmadı" notu; iptalin yutulması.
- **Yanıltıcı metin / yerelleştirme:** olmayan özellik vaatleri kaldırıldı; sekme başlıkları ve büyük harf dönüşümü yerelleştirildi; metin jetonları sabit punto yerine metin stiline bağlandı; Ayarlar'daki gizlilik satırı gerçeğe çekildi.
- **Yayın:** gizlilik manifesti kodun gerçek davranışıyla hizalandı (Device ID, transkript metni, App Group gerekçesi); widget uzantısının kendi manifesti eklendi; kullanılmayan konuşma tanıma izni kaldırıldı; senkron Keychain'de kalıcı kurulum kimliği gönderiyor; CI manifestleri ve çoğul belirteç kuralını denetliyor.

### Cihazda doğrulanMAyanlar

Yukarıdakilerin hepsi CI'da **simülatörde, modelsiz, ağsız ve imzasız** sınandı. Şunlar düzeltildi ama düzeltmenin gerçekte çalıştığı görülmedi:

- Kayıt kurtarma ve kesinti yolları: rota değişimi, medya servisleri sıfırlanması, kayıt sırasında öldürülen uygulamanın WAV'ı — simülatör bu olayları üretmiyor.
- llama dilimli decode ve konuşmacı ayrıştırma indirmesi gerçek modelle hiç koşmadı (dalga-2'de duman iş akışı yazıldı, aşağıda).
- Arka plan indirme oturumunun uygulama öldükten sonra dosyayı teslim etmesi — yalnız gerçek cihaz.
- Keychain'deki kalıcı kurulum kimliği ve kota depoları — imzasız CI Keychain'e yazamıyor.
- Dynamic Type, RTL ve VoiceOver düzeltmelerinin ekrandaki görünüşü — hiçbir ekran görülmedi.
- Gizlilik manifestleri yalnız `plutil -lint` ile denetleniyor; App Store'un kabulü yüklemede görülür.

### Dalga 2'de CI ve yayın hazırlığına eklenenler

- **Release + gerçek cihaz (arm64) derleme işi** (`ios-build.yml` → "Build (iOS device, Release)"): imzasız, test işiyle paralel; ürünün içinde uygulama ve `llama.framework` ikililerinin arm64 olduğunu ve llama'nın gömüldüğünü denetliyor. llama'nın `ios-arm64` dilimi xcframework'te var (betik zorunlu kılıyor, günlükte görünüyor). İlk koşunun sonucu bu belge yazılırken görülmedi.
- **Sabitlemeler:** Xcode `latest-stable` → `26.3`; argmax-oss-swift `from: 0.9.0` → `exactVersion: 0.18.0` (ikisi de son yeşil koşunun günlüğünden). Geçişli SPM bağımlılıkları hâlâ sabit değil (README "Bağımlılık sabitleme").
- **Duman testleri** (`duman-testleri.yml`, elle + haftalık): WhisperKit tiny ve SmolLM2-135M GGUF commit'e sabitli adreslerden, özetleri doğrulanarak indiriliyor; `AuraVoiceTests/DumanTestleri.swift` gerçek deşifre ve 512+ jetonluk gramerli üretim yapıyor. Ortam değişkeni yoksa atlanıyor; iş, suite'lerin gerçekten koştuğunu ayrıca denetliyor. İlk koşu elle tetiklenmeyi bekliyor.
- Widget uzantısı / manifesti eksikliği CI'da uyarıdan **hataya** yükseltildi (ilk yeşil koşuda ikisi de pakette ölçüldü).

## Doğrulanmış kusurlar

> Bu liste dalga 1 ÖNCESİ incelemenin anlık görüntüsü; kapananlar için yukarıdaki "Dalga 1 sonucu"na bakın.

### Ses kaydı

Kayıt alt sistemi dört dosyadan ibaret: AudioRecorderService.swift (AVAudioEngine + kilitli RecordingSink, 16 kHz Int16 WAV, kesinti gözlemcisi), AudioWaveformProcessor.swift (saf dönüşümler), RecordingView.swift (faz makinesi, kota otomatik durdurma, işleme/tekrar deneme) ve LiveWaveformView.swift. Kullanıcı duraklatması ile sistem kesintisi ayrımı, .shouldResume okuması, resumeDidFail şeridi ve işleme öncesi notu kalıcılaştırma yazılmış; arka plan kaydı için project.yml'de UIBackgroundModes: audio var. Ancak hiçbiri cihazda çalıştırılmadı ve testlerde yalnızca AudioWaveformProcessor kapsanıyor: AudioRecorderService ve RecordingView'ün faz mantığı için tek test yok (RecordingGateTests yalnızca Dashboard kapısını sınıyor). Kodu okuyarak bulduğum gerçek açıklar: kota otomatik durdurma yolunda stopAndProcess yeniden giriş yarışı, kayıt SIRASINDA ölen uygulamanın sesinin kurtarılmaması (kurtarma yalnızca durdurmadan sonrasını kapsıyor), rota/format değişimi ve medya servisleri sıfırlanmasının hiç dinlenmemesi, sink'in kapanışta kuyruktaki tamponları atması ve yazma hatalarını yutması. README'deki "kesinti kurtarma: Tam" ve "kayıt kurtarma: Tam" satırları bu yüzden olduğundan iyimser. Bulguların hepsi kod okumasına dayanıyor; hiçbirini çalıştırarak doğrulayamadım.

- **veri kaybı** — Kayıt sırasında ölen uygulamanın sesi kurtarılmıyor; dosya önce görünmez yetim kalıyor, sonra siliniyor (`AudioRecorderService.swift:137`)
- **veri kaybı** — Rota/format değişimi ve medya servisleri sıfırlanması hiç dinlenmiyor; kayıt sessizce duruyor (`AudioRecorderService.swift:254`)
- **veri kaybı** — close() kuyruktaki son tamponları yazmak yerine atıyor; yorum tersini söylüyor (`AudioRecorderService.swift:434`)
- **yanlış davranış** — Kota dolunca otomatik durdurma: stopAndProcess yeniden girişe açık, ekran işleme sürerken kapanabiliyor (`RecordingView.swift:607`)
- **yanlış davranış** — Disk yazma hatası yutuluyor; süre ve kota yazılmamış ses için işlemeye devam ediyor (`AudioRecorderService.swift:437`)
- **yanlış davranış** — Silme onayı açıkken kota otomatik durdurması gelirse 'Kaydı sil ve çık' süren işlemeyi iptal etmiyor (`RecordingView.swift:186`)
- **yanlış davranış** — Not kartındaki dalga formu önizlemesi kaydın tamamını değil yalnızca son ~2 saniyesini gösteriyor (`RecordingView.swift:633`)
- **yanıltıcı metin** — Kayıt hiç başlamadığında ekran 'Kayıt notlarına kaydedildi, sesi duruyor' diyor (`RecordingView.swift:460`)

### Cihaz içi motor

Cihaz içi motorun saf mantık katmanı (çıkarımsal özetleyici, sekiz dilde ipucu tabloları, parçalayıcı, K/D/A ayrıştırma, konuşmacı–segment eşleştirme) olgun ve testli. Gerçek modele dokunan üç adaptör (WhisperKitEngine, SpeakerKitDiarizer, LlamaTextGenerator) ise CI'da yalnızca derleniyor, hiç çalıştırılmadı; en ağır kusurlar orada. Nöral özetleyici, kurulu olduğunda kısa kayıtlar dışında büyük olasılıkla süreci abort ettiriyor (istem tek llama_decode çağrısıyla veriliyor, n_batch 512). Konuşmacı ayrıştırma kurulumu, SpeakerKit'in main dalındaki kaynağına göre hiçbir şey indirmiyor ve her denemede hata veriyor. Model sicili mutlak yol saklıyor, arka plan indirme oturumu yeniden başlatmada bağlanmıyor. Nöral model dosyası Hugging Face'te gerçekten var ve boyutu koddaki değerle (1.280.835.840 bayt) birebir tutuyor; README ise hâlâ eski modeli (Qwen3-1.7B, 1,11 GB) anlatıyor. Dış kaynak doğrulamaları llama.cpp master ve argmax-oss-swift main üzerinde yapıldı; pinlenen b10456 ve CI'ın çözdüğü paket sürümü ayrıca kontrol edilmedi.

- **çökme** — İstem tek llama_decode çağrısıyla veriliyor; 512 jetonu aşan istem süreci abort ettirir (`LlamaTextGenerator.swift:178`)
- **yanlış davranış** — Kurulum sicili mutlak yol saklıyor; kapsayıcı yolu değişince tüm ASR modelleri 'kurulu değil' olur (`OfflineModelManager.swift:144`)
- **yanlış davranış** — Delegate geri çağrıları görev kimliğine bakmıyor; iptal edilen görevin hatası yeni indirmeyi düşürebilir (`NeuralModelInstaller.swift:151`)
- **yanlış davranış** — Reduce hiyerarşik değil; uzun kayıtta tüm map emeği atılıp sessizce çıkarımsala düşülüyor (`NeuralSummarizer.swift:310`)
- **yanlış davranış** — maxTokens sınırında kesilen son satır yarım cümle olarak özete giriyor (`NeuralSummarizer.swift:69`)
- **yanlış davranış** — diskUsageBytes yarım indirmeleri saymıyor; kendi yorumunun tersini yapıyor (`OfflineModelManager.swift:304`)
- **yanlış davranış** — Transkripsiyon sırasındaki iptal engineFailure'a sarılıyor (`WhisperKitEngine.swift:152`)
- **ölü yol** — Konuşmacı ayrıştırma kurulumu hiçbir şey indirmiyor, her denemede hata veriyor (`SpeakerKitDiarizer.swift:125`)
- **ölü yol** — Arka plan indirme oturumu yeniden başlatmada hiç kurulmuyor; 'uygulama ölse de dosya teslim edilir' yolu çalışmaz (`NeuralModelInstaller.swift:70`)
- **ölü yol** — 6 GB altı cihazda nöral model indirilebiliyor ama hiç kullanılmıyor (`NeuralSummarizer.swift:366`)
- **yanıltıcı metin** — README ve dosya başlıkları eski modeli anlatıyor (Qwen3-1.7B, 1,11 GB) (`README.md:173`)

### Bulut motoru

Bulut motoru kod olarak eksiksiz ama uçtan uca hiç çalışmadı. İstek kurma (proxy/BYOK), 3 denemeli yeniden deneme, hata eşleme, AAC sıkıştırma + bindirmeli parçalama, Anthropic özetleme, özetleme hatasında cihaz içi özete ve ASR hatasında cihaz içi motora düşme yazılı; birim testleri URLProtocol sahtesiyle koşuyor. Bugün `AuraCloudProxyBaseURL` tanımsız olduğu için rota `.userProvidedKey`, anahtar girecek yüzey ve oturum jetonu akışı da yok; yani her bulut isteği `cloudCredentialsMissing` ile bitiyor. Buna rağmen Online mod Dashboard'da seçilebiliyor ve kayıt başlatılabiliyor. Testler ağırlıkla BYOK rotasını sınıyor: proxy URL'sinin tam biçimi, yeniden deneme döngüsü, iptal ve çok parçalı yükleme hata yolları testsiz. PROXY-SOZLESMESI.md kodla büyük ölçüde örtüşüyor, ama dört yerde çelişiyor ya da eksik: Anthropic başlıkları, tekilleştirme kimliği, parçalı kayıtta ölçüm ve hata gövdesi biçimi. Kullanıcıya dönük iki not (özet yedeği, jeton sınırı) ekranda hiç görünmüyor ve yedeğe düşme notu bazı durumlarda yanlış bir gizlilik beyanı yazıyor.

- **veri kaybı** — Parça sınırında segment düzeyinde ayıklama konuşmayı düşürebiliyor ya da çiftleyebiliyor (`AudioUploadPlanner.swift:149`)
- **yanlış davranış** — Özetleme sırasında 'VAZGEÇ' yutuluyor: not tamamlanıyor ve bulut dakikası düşülüyor (`OnlineProcessingEngine.swift:83`)
- **yanlış davranış** — Dil adı eşlemesi 10 dille sınırlı; 'chinese'→'ch', 'bengali'→'be' gibi yanlış kodlar üretiyor (`CloudASRClient.swift:182`)
- **yanlış davranış** — Sözleşme çelişkisi: proxy rotasında `anthropic-version` gönderilmiyor, sözleşme sunucuya yalnız 'Authorization'ı değiştir' diyor (`CloudCredentials.swift:204`)
- **yanlış davranış** — Sözleşme 'istek kimliğine göre tekilleştir' diyor ama istemci hiçbir istek kimliği göndermiyor (`PROXY-SOZLESMESI.md:58`)
- **yanlış davranış** — Sözleşme §5.2 parçalı kayıtta ve kısmi başarısızlıkta neyin ölçüleceğini tanımlamıyor; iki sayaç ayrışır, iki havuzdan düşüm olabilir (`PROXY-SOZLESMESI.md:199`)
- **yanlış davranış** — Kurumsal uç noktaların hata gövdesi biçimi çelişkili: yorum `{"error":"..."}` diyor, çözücü bunu okuyamıyor (`EnterpriseCredentials.swift:80`)
- **ölü yol** — Online mod yapılandırılmamışken seçilebiliyor; kayıt sonunda kurtarılamaz hata ve var olmayan bir 'oturum aç' yönergesi (`OnlineProcessingEngine.swift:43`)
- **ölü yol** — Bulut motoru hiç ilerleme bildirmiyor; `.uploading` aşaması ölü (`OnlineProcessingEngine.swift:60`)
- **yanıltıcı metin** — Yedeğe düşme notu ses buluta gitmişken 'Ses ve metin cihazdan çıkmadı' diyor (`ProcessingRouter.swift:187`)
- **yanıltıcı metin** — 'Bulut özetleme başarısız oldu' ve 'jeton sınırına takıldı' notları ekranda hiç görünmüyor (`OnlineProcessingEngine.swift:102`)
- **yanıltıcı metin** — Sözleşmenin hata tablosu ve deneme sayısı kodla küçük ama yanıltıcı biçimde ayrışıyor (`PROXY-SOZLESMESI.md:363`)
- **yanıltıcı metin** — Ayarlar 'Bulut Erişimi · Kendi API anahtarın' yazıyor; bireysel kullanıcıda anahtar girme yüzeyi bilinçli olarak yok (`SettingsView.swift:316`)

### Kota ve bilet

Kota alt sistemi (AuraVoice/Core/Quota, 5 dosya) kod olarak tamam ve testli: iki havuz (QuotaLane) Keychain'de ayrı anahtarlarla tutuluyor, aylık yenileme cihaz saatinden yapılıyor, her düşümde geri gitmeyen kümülatif tüketim sayacı ilerliyor, QuotaSyncService bu sayacı POST /v1/quota/sync ile bildirip sunucu bakiyesini uzlaştırarak yazıyor. Pratikte bugün yalnızca yerel infaz çalışıyor: AuraCloudProxyBaseURL tanımsız olduğu için QuotaSyncService.makeDefault nil, AuraTicketPublicKey boş olduğu için SecureTicketStore.makeDefault nil, LocalSubscriptionProvider da satın almayı .unavailable döndürüyor; yani senkron, bilet ve setPlan yollarının hiçbiri üretimde çalışmıyor, yalnızca testlerde. Yerel infazın kendisi (kapı, 6 sn'lik faturalama, bakiyeye kırpma, işi yapan motorun havuzundan düşme) tutarlı; bilinen ve belgelenmiş açık saatini ileri alanın erken yenileme alması. Okurken bulduğum gerçek kusurların çoğu bu "bugün kapalı" yollarda ve sunucu/anahtar geldiği gün canlı olacak: bilet defteri budamasında tekrar kullanım açığı, bozuk bilet metninde imza doğrulamasından önce çökme, yenilemenin/senkronun bilet dakikalarını silmesi, "geri yükle"nin her basışta tam dolum yapması. Widget anlık görüntüsü yalnızca uygulama açıldığında yazılıyor, dönem bilgisi taşımıyor.

- **çökme** — Bozuk bilet metni imza doğrulamasından ÖNCE uygulamayı çökertiyor (`MinuteTicket.swift:74`)
- **veri kaybı** — Aylık yenileme, senkron ve setPlan biletle eklenen dakikaları siliyor (`QuotaManager.swift:620`)
- **güvenlik** — Defter budaması cihaz saatiyle yapılıyor: bozdurulmuş bilet ikinci kez bozdurulabiliyor (`SecureTicketStore.swift:231`)
- **yanlış davranış** — 'Geri yükle' ve tekrarlanan satın alma her seferinde tam dolum + yeni dönem veriyor (`SubscriptionPaywallView.swift:83`)
- **yanlış davranış** — apply, onaylanan sayacı GÖNDERİLEN değere değil ŞİMDİKİ sayaca kırpıyor (`QuotaManager.swift:582`)
- **yanlış davranış** — Ay sınırı yinelemeli hesaplandığı için yenileme günü kalıcı olarak geri kayıyor (`QuotaManager.swift:632`)
- **yanlış davranış** — Widget dönem yenilemesini görmüyor: kota yenilense de 'Kota bitti' deyip Kaydet düğmesini kapalı tutuyor (`QuotaWidget.swift:167`)
- **yanıltıcı metin** — Sözleşme 'yeniden kurulumda sayaç geri gider' diyor; Keychain silinmediği için gitmiyor, yalnız cihaz kimliği değişiyor (`PROXY-SOZLESMESI.md:253`)

### Depolama

Depolama katmanı dört dosyadan oluşuyor: AuraVoice/Core/Storage/DatabaseManager.swift (@ModelActor aktör + AuraModelContainer), NoteSummary.swift (Sendable DTO, NoteProcessingState, InMemoryNoteRepository), Entities/NoteEntity.swift ve Entities/TranscriptSegmentEntity.swift. Upsert, cascade silme, .processing -> .failed açılış kurtarması, yetim ses temizliği (bellek içi store ve aktif kayıt korumalı) ve işlenmiş ses silme yazılmış; AuraVoiceTests/StorageTests.swift ve NotePersistenceTests.swift bunları bellek içi konteynerle sınıyor. Açılış sırası AppDelegate.swift:24-40'ta: eski JSON göçü -> kurtarma -> yetim temizliği. Şema sürümlenmemiş (VersionedSchema / SchemaMigrationPlan yok), yalnızca varsayılan değerli alanla hafif göçe güveniliyor. README'nin "arama" dediği şey depolamada değil: NotesListView.swift:29-47, all() ile gelen en fazla 500 notu bellekte süzüyor. En büyük boşluk: .failed notlar ve sesleri kalıcı ama RecordingView kapandıktan sonra onları yeniden işleyecek ya da sesi dinletecek hiçbir kod yok (depoda AVAudioPlayer/AVPlayer geçmiyor). Hiçbir şey çalıştırılmadı; bulgular yalnızca kod okumasına dayanıyor.

- **veri kaybı** — Kayıt sırasında çöken/öldürülen oturumun sesi kurtarılmıyor, sonraki kayıttan sonra yetim diye siliniyor (`DatabaseManager.swift:299`)
- **veri kaybı** — Yetim temizliği, diskte açılmış ama boş bir store'da bütün ses dosyalarını siler (`DatabaseManager.swift:281`)
- **veri kaybı** — Detayda işaretlenen görevler, bayat liste kopyası yüzünden sonraki düzenlemede geri alınıyor (`NotesListView.swift:121`)
- **yanlış davranış** — all() 500 notla sınırlı; arama ve Ayarlar'daki not sayısı bunun ötesini görmüyor (`DatabaseManager.swift:124`)
- **yanlış davranış** — delete() ses dosyasını save()'den önce siliyor (`DatabaseManager.swift:166`)
- **ölü yol** — migrateLegacyNotesIfNeeded hiçbir zaman var olmamış bir dosyayı taşıyor (`DatabaseManager.swift:189`)
- **yanıltıcı metin** — "Tekrar deneyebilirsin" deniyor ama kayıt ekranı kapandıktan sonra tekrar deneme yolu yok (`DatabaseManager.swift:319`)
- **yanıltıcı metin** — minutesUsedThisMonth işlenmemiş notları da sayıyor, paywall'da "işledin" diye gösteriliyor (`DatabaseManager.swift:132`)
- **yanıltıcı metin** — groupContainer yorumu kendisiyle çelişiyor; ölü oynatma düğmesi yorumları olmayan bir özelliği anlatıyor (`DatabaseManager.swift:45`)

### Tetikleyiciler ve giriş noktaları

Tetikleyici katmanı kod olarak yerinde: takvim taraması (EventKit aktörü, 8 dilde anahtar kelime), eylemli yerel bildirimler, CallKit gözlemcisi, üç App Intent + AppShortcuts (8 dilde ifade kataloğu tam), kilit ekranı/ana ekran kota widget'ı ve iOS 18 Kontrol Merkezi düğmesi, hepsi App Group üzerindeki SharedLaunchContract ile bağlı. Kayıt intent içinde başlamıyor; istek RecordingLaunchInbox'a (5 dk tazelik penceresi) düşüyor ve DashboardViewModel.refresh() sonunda tüketiliyor. Test kapsamı dengesiz: kutu, paylaşılan sözleşme ve anahtar kelime eşleştirici testli; NotificationManager (senkron, erteleme, eylem yönlendirme), CallObserverService ve widget görünüm mantığı için tek test yok. Bu katmanın tamamı sistem servislerine (UNUserNotificationCenter, CXCallObserver, WidgetKit, Siri) dayanıyor ve hiçbiri cihazda bir kez bile çalıştırılmadı; README'deki "Tam" işaretleri yalnızca "derleniyor" anlamına geliyor. Okumada cihaz gerektirmeden kanıtlanabilen 8 kusur buldum; en ağırları erteleme bildiriminin kendi senkronumuz tarafından silinmesi ve süren kaydın bildirim eylemiyle yeniden başlatılması.

- **veri kaybı** — Bildirimdeki "Kaydı Başlat" süren kaydın üzerine yazıyor (`DashboardViewModel.swift:552`)
- **yanlış davranış** — Görüşme bitince teslim edilmiş "Görüşme kaydı hazır" bildirimi kaldırılmıyor; beklet/devam her seferinde yeni bildirim üretiyor (`NotificationManager.swift:272`)
- **yanlış davranış** — Sekme çubuğu etiketleri sekiz dilde de Türkçe kalıyor (`RootTabView.swift:118`)
- **yanlış davranış** — Kısa İngilizce anahtar kelimeler alt dize olarak eşleşip alakasız etkinliklere kayıt hatırlatması planlıyor (`CalendarTriggerService.swift:139`)
- **yanlış davranış** — Saat dilimi değişince toplantı hatırlatması yanlış anda çalıyor; yorum tersini iddia ediyor (`NotificationManager.swift:227`)
- **yanlış davranış** — Kayıt sürerken gelen başlatma isteği kutuda kalıyor ve kayıt bitince kendiliğinden yeni kayıt açıyor (`DashboardViewModel.swift:298`)
- **ölü yol** — "5 dk Ertele" bildirimi bir sonraki senkronda siliniyor (`NotificationManager.swift:294`)
- **ölü yol** — `offlineAvailable` alanı yazılıyor ama uzantıda hiç okunmuyor; yorumun söylediği model kapısı yok (`QuotaWidget.swift:78`)
- **yanıltıcı metin** — Anlık görüntü yokken widget "Kota bitti / dakika kalmadı" diyor ve düğmeyi kilitliyor (`QuotaWidget.swift:68`)

### Arayüz

Arayüz katmanı (Dashboard, NoteDetail, Settings, ModelDownload, Ticket, EnterpriseKey, Paywall, Onboarding, UIComponents) kod olarak tam ve tutarlı bir tasarım sistemiyle yazılmış; boş/yükleniyor/hata durumlarının çoğu ele alınmış, RTL için içerik yönü (ContentTextDirection), harf aralığı sıfırlama ve bilet alanında LTR sabitleme gibi bilinçli işler var. Ancak hiçbir ekran bugüne kadar çalıştırılmadı ve görünüm katmanının testi yok denecek kadar az (yalnızca PaywallTests, RecordingGateTests, SummaryDocumentTests dolaylı dokunuyor). Bugünkü yapılandırmada (proxy yok, BYOK arayüzü yok) Bulut modu arayüzde "Hazır" görünüyor ve kayda izin veriyor ama işleme kesin olarak `cloudCredentialsMissing` ile düşüyor; başarısız notlar için vaat edilen "tekrar dene" yolu kayıt ekranı kapandıktan sonra hiçbir yerde yok. Ayrıca not detayında bayat kopya üzerine yazma (işaretlenen görevin kaybı), bildirimden gelen "Kaydı Başlat"ın süren kaydı ezmesi ve model indirme ekranında yaşam döngüsü/yeniden giriş hataları var. Erişilebilirlikte en büyük eksik: tüm AuraFont jetonları sabit punto, yani Dynamic Type uygulamanın tamamında çalışmıyor; sekme başlıkları da sekiz dilde Türkçe kalıyor. Paywall dürüst biçimde "altyapı bağlanmadı" diyor ama Pro kartı kodda hiç olmayan bir özelliği (PDF/SRT/TXT dışa aktarma) satıyor.

- **veri kaybı** — Bildirimden gelen "Kaydı Başlat" süren kaydı eziyor (`DashboardViewModel.swift:549`)
- **veri kaybı** — Görev işaretleme bayat not kopyasının üzerine yazıyor; önceki işaretler kayboluyor (`NoteDetailView.swift:79`)
- **yanlış davranış** — İndirme sürerken ekrandan çıkılınca indirme görünmez sürüyor; geri gelince paralel ikinci indirme başlatılabiliyor (`ModelDownloadView.swift:179`)
- **yanlış davranış** — İptal sonrası yeniden giriş kapısı, yorumun önlediğini söylediği yarışa açık (`ModelDownloadView.swift:218`)
- **yanlış davranış** — Dynamic Type uygulamanın tamamında çalışmıyor (`AuraTheme.swift:140`)
- **yanlış davranış** — Sekme çubuğu başlıkları sekiz dilde de Türkçe kalıyor (`RootTabView.swift:22`)
- **yanlış davranış** — Takvim izni varken bildirim izni yoksa toplantılar yükleniyor ama hiç gösterilmiyor; izin kartı çıkmaza götürüyor (`DashboardView.swift:397`)
- **yanlış davranış** — Ayarlar alt ekrandan dönüşte tazelenmiyor (model kurulu olduğu hâlde "EKSİK") (`SettingsView.swift:238`)
- **yanlış davranış** — VoiceOver etiketleri görsel durumu düşürüyor (başarısız not, mod hazırlığı, plana dahil olmayan özellik) (`AuraNoteCard.swift:105`)
- **ölü yol** — Bulut modu "Hazır" görünüyor ve kayda izin veriyor, ama işleme bugün kesin başarısız (`DashboardView.swift:268`)
- **ölü yol** — Başarısız/yarım notlar için vaat edilen "tekrar dene" yolu kayıt ekranı dışında yok (`NoteDetailView.swift:198`)
- **ölü yol** — "N hatırlatma" düğmesi hiçbir şey yapmıyor (`DashboardView.swift:391`)
- **yanıltıcı metin** — Ayarlar ve hata metni var olmayan anahtar/oturum yüzeylerine işaret ediyor (`SettingsView.swift:316`)
- **yanıltıcı metin** — Pro planı kodda hiç olmayan dışa aktarmayı (PDF, SRT, TXT) satıyor (`SubscriptionCatalog.swift:195`)
- **yanıltıcı metin** — "ÖNERİLEN" rozeti Base modelde, metin ise large-v3-turbo'yu öneriyor (`ModelDownloadView.swift:103`)
- **yanıltıcı metin** — Yerel ayarsız `uppercased()` Türkçe başlıkları bozuyor (SISTEM, İZINLER, CIHAZDAN) (`AuraNoteCard.swift:126`)
- **yanıltıcı metin** — Onboarding son düğmesinde yazım hatası: "Kuruluma Bitir" (`OnboardingView.swift:53`)

### Yayın hazırlığı

Yayın hazırlığı iskeleti sağlam ama mağazaya gönderilebilir durumda değil. project.yml üç izin metnini (mikrofon, takvim, konuşma tanıma) üretiyor; hepsi InfoPlist.xcstrings içinde 8 dile çevrili ve son yeşil CI koşusunda (main, Xcode 26.3, 468 test / 84 suite) sekiz .lproj'un pakete girdiği ölçülmüş. Tools/verify-localizations.py yerelde temiz geçiyor (3586 çeviri, 0 hata, 1 zararsız uyarı); dört katalogda boş ya da çevrilmemiş giriş yok. Buna karşılık PrivacyInfo.xcprivacy kodun gerçek davranışının gerisinde: App Group UserDefaults gerekçesi yok, widget uzantısının kendi manifesti yok, proxy açıldığında gidecek veri türleri (deşifre metni, identifierForVendor) beyan edilmemiş. CI yalnız Debug + simülatör derliyor; Release yapılandırması ve llama'nın ios-arm64 cihaz dilimi hiç derlenip linklenmedi, SPM bağımlılığı sabit değil (spec `from: 0.9.0`, CI 0.18.0 çözüyor, Package.resolved gitignore'da). Uygulama içinde gizlilik politikası / kullanım koşulları bağlantısı, üçüncü taraf lisans ekranı ve bulut sağlayıcısını adlandıran açık rıza adımı yok; README birkaç yerde koddan geride. Not: cevrimdisi-senkron dalındaki son CI koşusu inceleme sırasında hâlâ sürüyordu, sonucu görülmedi.

- **güvenlik** — Toplanan veri beyanı kodun gönderdiği verinin gerisinde: deşifre metni ve cihaz kimliği yok, "Linked=false" proxy rotasıyla çelişiyor (`PrivacyInfo.xcprivacy:21`)
- **güvenlik** — Uygulamaya gömülen ikili çerçeve yalnız bayt sayısıyla doğrulanıyor; sha256 pini hiç sabitlenmedi (`fetch-llama.sh:50`)
- **yanlış davranış** — App Group UserDefaults için gerekli gerekçe (1C8F.1) beyan edilmemiş; widget uzantısının manifesti hiç yok (`PrivacyInfo.xcprivacy:47`)
- **yanlış davranış** — Görüşme bitince "Görüşme kaydı hazır" bildirimi hiç kaldırılmıyor (`NotificationManager.swift:277`)
- **yanlış davranış** — "%lld/%lld aksiyon tamamlandı" çoğul varyantı hangi sayıya göre çekileceği belirsiz (derleyici uyarısı, 6 dil) (`Localizable.xcstrings:1960`)
- **ölü yol** — NSSpeechRecognitionUsageDescription beyan edilmiş ama Speech çatısı hiç kullanılmıyor (`project.yml:131`)
- **yanıltıcı metin** — Buluta yüklenmiş kayıt için özete kalıcı olarak "Ses ve metin cihazdan çıkmadı" yazılıyor (`ProcessingRouter.swift:187`)
- **yanıltıcı metin** — Paywall var olmayan bir özelliği satıyor: "Gelişmiş dışa aktarma (PDF, SRT, TXT)" (`SubscriptionCatalog.swift:201`)
- **yanıltıcı metin** — Ayarlar "Bulut Erişimi — Kendi API anahtarın — KAPALI" diyor ama anahtar girilecek yüzey yok (`SettingsView.swift:317`)
- **yanıltıcı metin** — README koddan geride: nöral model, indirme akışı ve çevrimdışı uzlaştırma maddeleri bayat (`README.md:173`)

### Test paketi

AuraVoiceTests 23 dosya / ~7.300 satır, tamamı Swift Testing; saf mantık katmanları (kota + yenileme + senkron uzlaştırma, router yedeği ve faturalama, bilet imzası/defteri, çıkarımsal özetleyici, SummaryDocument, parça planlama/dikme, kurumsal anahtar VM'i, SwiftData deposu) sahte depo ve URLProtocol ile iyi kapsanmış, çoğu test gerçek bir geçmiş hatayı sabitliyor. Buna karşılık kullanıcının paraya ve veriye dokunan asıl akışı — kayıt durdur → notu yaz → işle → kota düş → kaydet/tekrar dene — tamamen RecordingView (SwiftUI struct) içinde yaşıyor ve tek satırı sınanmıyor; DashboardViewModel.recordingFinished/select(mode:)/refresh/handle(event) de öyle. Hiç koşmayan üretim yolları: CloudHTTP.perform yeniden deneme döngüsü (doğrudan test yok), AudioUploadPreparer'ın AAC sıkıştırma+parçalama yolu, CloudASRClient çok parçalı yükleme, OfflineModelManager'ın 'model kurulu' pozitif yolu (testler CI'da model olmamasına yaslanıyor), migrateLegacyNotesIfNeeded, NotificationManager/CalendarTriggerService/NetworkMonitor/QuotaSnapshotPublisher, üç Keychain deposu. Birkaç test vakum ya da yalnızca sabiti tekrar ediyor (aşağıda satırlarıyla), ve dosya sistemi/ortak UserDefaults kullanan paketler arası yalıtım eksik olduğu için CI'da paralel koşuda kırılganlık riski var. Okuma sırasında test kapsamı dışında kalan yollarda gerçek üretim kusurları da bulundu (çift durdurma, ölü 'tekrar dene' yolu, iptalin yutulması, arka plan indirme oturumu). Not: bu dalın CI koşusu inceleme sırasında hâlâ sürüyordu; hiçbir bulgu çalıştırılarak doğrulanmadı, hepsi kod izleme.

## Kod yazarak yapılabilecek işler (Mac, sunucu, hesap gerekmeden)

### Ses kaydı

- **Kayıt ekranının faz mantığını saf bir durum makinesine çıkar ve test et** (M) — Bu alt sistemin en riskli mantığı (durdurma tek seferlik mi, kota dolunca ne olur, kesinti/duraklatma/devam geçişleri, silme onayı ile işleme çakışması) bugün bir View struct'ının içinde ve sıfır testle duruyor; yeniden giriş yarışı tam buradan çıkıyor. Saf bi
- **Kayıt sırasında ölen oturumun sesini açılışta nota çevir (yetim aktif kayıt kurtarma)** (M) — Bir kayıt uygulamasında en pahalı kayıp: uzun bir toplantının ortasında jetsam/çökme. Bugün ses diskte kalıyor ama kullanıcıya hiç gösterilmiyor ve bir sonraki kayıttan sonra siliniyor. Açılışta aktif anahtarı okuyup `.failed` not üretmek, mevcut 'tekrar dene'
- **RecordingSink düzeltmeleri: kapanışta kuyruğu boşalt, yazma hatasını yüzeye çıkar, çerçeveyi yazdıktan sonra say** (S) — Üç küçük ve bağımsız düzeltme; ikisi sessiz veri kaybını, biri yazılmamış ses için kota düşülmesini kapatıyor. Süre kotanın temel girdisi olduğu için dosyadaki gerçek sesle eşleşmesi gerekiyor.
- **Motor yapılandırma değişikliği ve medya servisleri sıfırlanmasını ele al** (M) — Toplantı kaydında kulaklık takıp çıkarmak olağan bir hareket ve bugünkü kodda kaydı uyarısız öldürüyor. En azından 'kayıt durdu' durumunun yayınlanması, mevcut resumeDidFail şeridini kullanarak kullanıcının konuşmaya boşuna devam etmesini engeller.
- **Başlatma hatası ile işleme hatasını ayır; mikrofon izni için Ayarlar yolu ekle** (S) — İlk çalıştırmada mikrofon iznini reddeden her kullanıcı bugün 'kayıt notlarına kaydedildi' yalanını görüyor ve çıkış yolu bulamıyor. Bu, uygulamanın ilk izlenimindeki en olası hata ekranı.
- **Kota tavanını SwiftUI onChange'den servise taşı** (S) — Otomatik durdurma bugün görünümün `onChange(of: currentDuration)` gözlemcisine bağlı; ekran kilitliyken/arka planda görünüm güncellemelerinin işlendiği doğrulanmadı ve 'ödenmemiş dakika kaydedilmesin' kuralı tam arka plan kaydında gerekiyor. `startRecording(ma
- **Kaydın tamamını temsil eden dalga formu özeti** (S) — Not kartlarındaki önizleme bugün son iki saniyeyi gösterdiği için bütün kartlar birbirine benziyor; özelliğin var olma sebebi (kayıtları şeklinden ayırt etmek) çalışmıyor. Biriktirme mantığı saf ve AudioWaveformProcessor'a eklenip test edilebilir.
- **README'deki kayıt satırlarını gerçek duruma çek** (S) — 'Kesinti kurtarma: Tam' ve 'Kayıt kurtarma: Tam' satırları rota değişimini ve kayıt-içi çökmeyi kapsamıyor; yukarıdaki işler bitene kadar tablo okuyanı yanıltıyor.

### Cihaz içi motor

- **llama istemini n_batch dilimleriyle decode et ve CI'da küçük GGUF ile uçtan uca duman testi koş** (M) — En ağır kusuru kapatır. LlamaTextGenerator bugüne kadar hiç çalıştırılmadı; birkaç MB'lık bir GGUF (ör. ggml-org/models içindeki stories260K) simülatörde yükleme, GBNF gramer, 512 jetonu aşan istem ve UTF-8 birleştirmeyi gerçekten çalıştırır.
- **Nöral boru hattını sağlamlaştır: gruplu reduce, kesik satırı at, hata durumunda map sonucunu koru, iş bitince unload** (M) — Uzun kayıtlarda dakikalarca süren map emeğinin atılmasını, yarım cümleli maddeleri ve 1,28 GB'ın bellekte kalmasını giderir. Tamamı sahte üreticiyle test edilebilir.
- **Model sicilini göreli yola çevir (eski kayıtlar için göç ile)** (S) — Uygulama güncellemesinden sonra kurulu modellerin kaybolması, çevrimdışı vaadi en görünür şekilde bozan senaryo. Düzeltme küçük ve geçici dizinle tümüyle test edilebilir.
- **Konuşmacı ayrıştırma kurulumunu gerçek indirme yoluna bağla** (M) — Bugünkü kurulum, SpeakerKit'in main dalına göre her seferinde başarısız; özellik fiilen ölü. downloadBase + download:true ile indirip bulunan model klasörünü göreli yolla kaydetmek özelliği açar.
- **Arka plan indirme oturumunu yeniden bağla ve görev kimliğini denetle** (M) — 1,28 GB indirmenin uygulama arka plandayken ya da öldürülmüşken tamamlanması bu sınıfın var olma nedeni; bugün o yol çalışmıyor ve çift indirmeye yol açabiliyor.
- **İndirme ön kontrolleri: boş disk alanı, bellek kapısı ve diskUsage düzeltmesi** (S) — Yetersiz diskte 627 MB / 1,28 GB indirmenin sonda patlamasını, 6 GB altı cihazda boşuna indirmeyi ve Ayarlar'da görünmeyen yarım dosyaları önler.
- **WhisperKit için ayrı (elle ya da gecelik tetiklenen) CI duman işi: tiny model + paketli tokenizer ile kısa bir WAV deşifresi** (M) — WhisperKitEngine'in config'i (modelFolder, tokenizerFolder, download:false) ve paketlenmiş tokenizer yerleşimi hiç çalıştırılmadı; 'uçak modunda çalışır' vaadi buna dayanıyor. Mac olmadan gerçek bir çıkarım görmenin tek yolu.
- **README ve yorumları koda eşitle; iptali sarmalamayı düzelt** (S) — README, sıradaki işi planlayan kişiye yanlış model, yanlış boyut ve bitmiş bir işi 'kalan' olarak gösteriyor. WhisperKitEngine'deki iptal sarmalaması tek satırlık düzeltme.

### Bulut motoru

- **Bulut hazır-olma kapısı ve dürüst 'bulut henüz yok' durumu** (M) — Bugün en görünür kullanıcı hatası: Online mod seçilebiliyor, 10 ücretsiz bulut dakikasıyla kayıt alınıyor ve her kayıt kurtarılamaz `cloudCredentialsMissing` ile bitiyor. Ölü `isConfigured` kayıt başındaki kapıya bağlanırsa kullanıcı bunu kayıttan önce öğrenir
- **İptal yolunu düzelt ve testle sabitle** (S) — 'VAZGEÇ' özetleme aşamasında notu tamamlayıp bulut dakikasını düşüyor. Düzeltme küçük, etkisi doğrudan faturalama ve güven.
- **Yedek notlarını doğru ve görünür yap** (S) — Yanlış gizlilik beyanı ('ses cihazdan çıkmadı') ürünün tek vaadini zedeliyor; görünmeyen 'kısaltıldı' ve 'cihaz içi özet kullanıldı' notları kullanıcıyı eksik özetle baş başa bırakıyor.
- **Whisper dil adı tablosunu tamamla** (S) — Uygulamanın desteklediği Çince ve Bengalce bulut modunda yanlış dil koduna düşüyor; hazırlanmış sözlükler boşa gidiyor. Saf veri işi, tam test edilebilir.
- **İş kimliği başlıkları, proxy'de `anthropic-version` ve sözleşme düzeltmeleri** (M) — Sözleşme sunucudan istemcinin göndermediği bir kimlikle tekilleştirme istiyor ve Anthropic başlıklarını eksik anlatıyor. Sunucuyu yazacak kişi bu belgeye güvenecek; şimdi düzeltmek sunucu yazılırken hata ayıklamaktan çok daha ucuz. Parçalı kayıtta ölçüm kuralı
- **Proxy URL'sini ve yeniden deneme döngüsünü tam test et** (M) — Sözleşmenin en merkezi satırı (`{taban}/v1/proxy/groq/v1/audio/transcriptions`) testsiz; mevcut test yalnızca `hasPrefix` bakıyor. `proxyPathPrefix` baştaki '/' ile `appendingPathComponent`e veriliyor; taban adres '/' ile bitiyorsa çift eğik çizgi üretip üretm
- **`cloudQuotaExhausted` (HTTP 402) hatasını şimdi ekle** (M) — Sözleşme §7.1 ve §10 bunu 'sunucu gelince' diye erteliyor ama tümüyle istemci işi. Eklenmezse sunucu geldiği gün bulut kotası biten kullanıcı sessizce cihaz içi havuzdan faturalanır. `isRecoverableCloudFailure`deki tüketici switch yeni case'i derleme hatasıyla
- **Bulut motoruna ilerleme bildirimi** (S) — Uzun kayıtta kodlama + çok parçalı yükleme dakikalar sürebilir ve ekran hiç güncellenmiyor; ProcessingStage'in kendi yorumu kullanıcının donuk ekranda uygulamayı öldürdüğünü anlatıyor.
- **Parça birleştirmede sınır kaybını gider ve çok parçalı yükleme testleri ekle** (M) — 100 dakikayı aşan her bulut kaydında her parça sınırında cümle düşebiliyor ya da çiftlenebiliyor. `merge` saf fonksiyon, gerçek ses olmadan test edilebilir. `transcribe`in çok parçalı yolu (sessiz parça, 2. parçada hata, geçici dosya temizliği) için hiç test y

### Kota ve bilet

- **Bilet defteri budamasını imzalı zamana bağla + tekrar kullanım regresyon testi** (S) — Tek satırlık değişiklik gerçek bir bedava-dakika açığını kapatıyor; anahtar girilmeden önce düzeltmek en ucuzu. Örtüşen iki biletle 'saat ileri -> boz -> saat geri -> tekrar boz' senaryosu testte birebir kurulabiliyor (deviceNow enjekte edilebilir).
- **MinuteTicket çözümlemesini sınır denetimli yap (çökme yerine .malformed)** (S) — Yapıştırılan metin güvenilmeyen girdi ve bugün imza denetlenmeden Int64 dönüşümünde çökebiliyor. Derleyici olmadan da güvenle yazılabilecek kadar küçük ve yerel.
- **QuotaManager oku-değiştir-yaz işlemlerini kilitle** (S) — QuotaManager `Sendable` ama deductUsage/addMinutes/apply/renewIfNeeded bakiyeyi kilitsiz okuyup yazıyor. deductUsage router'ın arka plan bağlamında, reloadQuota (-> renewIfNeeded) ana aktörde, apply QuotaSyncService aktöründe koşuyor. Yarış olursa: dönem sınır
- **Ek dakika (bilet) kovasını plan bakiyesinden ayır** (M) — Bugün yenileme, setPlan ve senkron bilet dakikalarını siliyor; kullanıcının parayla/sunucudan aldığı dakikanın kaybolduğu tek yol bu. Ayrı kova 'plan birikmez, ek dakika yanmaz' kuralını açık hale getirir ve sözleşmeye yazılacak net bir model verir.
- **Senkron için Keychain'de kalıcı kurulum kimliği + sözleşme düzeltmesi** (S) — Sayaç Keychain'de yeniden kurulumdan sağ çıkıyor, IDFV çıkmıyor; kimlikle sayacın ömrünü eşitlemek çift düşüm riskini kaynağında kaldırır ve §5.3'teki yanlış varsayımı düzeltir. Sunucu yazılmadan önce sözleşmenin doğru olması şart.
- **setPlan'i idempotent yap; restore dolum yapmasın; ücretsize iniş yolu ekle** (S) — RevenueCat bağlandığı gün 'geri yükle = sınırsız dolum' canlı olur. Sağlayıcı sınırı protokolle soyutlandığı için StubProvider ile tamamı bugün testlenebilir.
- **apply'a gönderilen sayaçları geçir; kırpmayı ona göre yap** (S) — Kod ile sözleşme metni arasındaki farkı kapatır ve uçuş sırasındaki tüketimin hatalı bir yanıtla ücretsiz kalmasını engeller.
- **Dönem sınırını çıpadan hesapla (31'inde başlayan dönem kaymasın)** (S) — Küçük ama kullanıcıya gösterilen yenileme tarihini etkileyen kalıcı bir sapma; saf fonksiyon, testle tam doğrulanabilir.
- **Anlık görüntüye yenileme tarihi ekle, widget bayat sıfırı göstermesin** (M) — Kotasını bitiren kullanıcının widget'ı bugün uygulama açılana kadar kilitli kalıyor. Tek tarih alanı ve widget'ta tek karşılaştırma, kota kuralını kopyalamadan düzeltir.
- **Sunucu için çapraz dil bilet test vektörleri ve /v1/quota/sync referans kuralları** (M) — Sunucu yokken en değerli hazırlık: sabit bir anahtar çifti, kanonik gövde ve imzadan oluşan vektör dosyası hem Swift testinde hem ileride sunucu testinde aynı baytları doğrular. Sync için 'en yüksek değeri sakla, toplama yapma, accepted <= gönderilen' kurallar
- **Aynı notun iki kez faturalanmasına karşı not kimliğiyle tekilleştirme** (M) — ProcessingRouter dakikayı sonuç üretilince düşüyor, not ise sonra DashboardViewModel.recordingFinished içinde kalıcılaşıyor. Arada uygulama öldürülürse not `.processing` kalır ve tekrar işlendiğinde dakika bir kez daha düşer. Pencere dar ve uçtan uca doğrulama
- **Çevrimdışı tavan mekanizmasını (§5.4) eşiği kapalı olarak yaz** (M) — Karar bekleyen şey sayı; mekanizma (son başarılı senkron zamanı + unreportedSeconds eşiği aşılınca yeni işlemeyi durdurup 'bir kez bağlan' demek) sayıdan bağımsız yazılıp testlenebilir. Bugün lastSuccess yalnızca bellekte; kalıcı değil.

### Depolama

- **Başarısız notu yeniden işleme: NoteReprocessor servisi ve not detayında "Tekrar dene"** (M) — Kayıt kurtarma zincirinin son halkası eksik: ses ve not korunuyor, kullanıcıya dört ayrı metinle söz veriliyor, ama kayıt ekranı kapandıktan sonra hiçbir şey yapılamıyor. Bu olmadan .failed durumu kalıcı bir çıkmaz ve README'deki "çökme sonrası tekrar deneme" 
- **Yarım kalan kaydı açılışta nota bağla** (S) — Kayıt sırasındaki çökme/jetsam bugün sessiz ses kaybı: dosya bir sonraki kayıttan sonra yetim diye siliniyor. Aktif işaret zaten App Group defaults'ta duruyor; açılışta ona bakıp .failed bir not yaratmak kaydı görünür ve (yukarıdaki öneriyle) yeniden işlenebil
- **Yetim temizliğini yıkıcı olmaktan çıkar: boş veritabanı koruması, yaş eşiği, karantina** (S) — Temizlik bugün "veritabanı doğru" varsayımıyla kalıcı siliyor; bu varsayımın bozulduğu her durumda (store konumu değişti, store yeniden oluştu) kullanıcının bütün sesleri tek açılışta gidiyor. Üç ucuz önlem bunu geri alınabilir yapar.
- **Şemayı sürümle: VersionedSchema (V1) ve SchemaMigrationPlan** (S) — Bugün hiçbir kullanıcı store'u yok; sürümlemeyi eklemenin en ucuz anı bu. İlk yayından sonra hafif göçle çözülemeyen ilk şema değişikliğinde ModelContainer açılamaz, kod bellek içi moda düşer ve kullanıcı her açılışta "veritabanı açılamadı" görür; "yeniden baş
- **Depoya gerçek arama, sayım ve alan bazlı güncelleme ekle** (M) — README "arama"yı depolama özelliği sayıyor ama depoda arama yok. 500 sınırı aramayı ve sayımı sessizce kırpıyor; her yazma 500 notun tam transkriptini aktör sınırından geçiriyor. Tam DTO upsert'i görev işaretlerinin kaybına yol açıyor. count(), search(query:mo
- **minutesUsedThisMonth'u düzelt ya da kaldır** (S) — Paywall'da kullanıcıya gösterilen "bu ay işledin" sayısı işlenmemiş kayıtları sayıyor, silinenleri saymıyor ve iki havuzu karıştırıyor. Kota zaten ayrı ve doğru bir sayaçta tutuluyor; iki farklı kaynaktan iki farklı sayı göstermek README'nin kaçındığını söyled
- **Silme sırası ve hata yutan dosya işlemlerini düzelt, testlerini yaz** (S) — delete() ve discardProcessedAudio() dosya işlemini veritabanı işleminden önce ve sonucuna bakmadan yapıyor; küçük ama gerçek tutarsızlık kaynakları. Aynı işte ölü migrateLegacyNotesIfNeeded ve çelişkili yorumlar temizlenir.
- **Eksik depolama testleri** (S) — Kapsanmayan davranışlar: delete() ses dosyasını siliyor mu, işleme durumu NoteEntity dönüşümünde korunuyor mu (StorageTests.swift:41-68 processingState ve failureReason'ı denetlemiyor), tanınmayan processingStateRaw .ready'ye düşüyor mu (bu, sesi discardProces

### Tetikleyiciler ve giriş noktaları

- **Bildirim merkezini protokol arkasına al ve NotificationManager'a test yaz** (M) — Bu alt sistemin en riskli mantığı (senkron farkı, bayat temizliği, erteleme, eylem→olay eşlemesi, görüşme bildirimi iptali) UNUserNotificationCenter.current()'a sıkı bağlı olduğu için sıfır testli; yukarıdaki erteleme ve görüşme kusurlarının ikisi de tek bir s
- **Kayıt başlatma yollarını tek korumalı kapıda topla (kusur 2 ve 8'in düzeltmesi)** (S) — Beş ayrı giriş (elle, takvim kartı, görüşme afişi, bildirim eylemi, kutu) aynı `recordingIntent` alanına yazıyor ama yalnızca biri süren kaydı koruyor. Tek `beginRecording(...)` işlevi hem veri kaybını kapatır hem ileride eklenen girişin aynı hatayı tekrarlama
- **Erteleme ve görüşme bildirimi düzeltmeleri (kusur 1 ve 3)** (S) — "5 dk Ertele" bugün çalışmayan bir düğme; görüşme bildirimi görüşme bittikten sonra ekranda kalıyor ve bekletmede çoğalıyor. Üçü de birkaç satırlık, yan etkisi dar düzeltmeler.
- **Anahtar kelime eşleştiricide kelime sınırı + negatif testler (kusur 6)** (S) — Yanlış pozitif burada doğrudan zamana duyarlı bir bildirim demek ve İspanyolca pazarda "calle" yüzünden sistematik. Saf mantık, zaten testli dosya; derleyicisiz en güvenle değiştirilebilecek yerlerden biri.
- **Widget'a "veri yok" durumu ve bayatlık göstergesi (kusur 4)** (S) — Bugün veri yokluğu "kota bitti" olarak sunuluyor; App Group yanlış kurulursa (ilk Mac oturumunda en olası hata) bu kalıcı. Ayrıca ay dönümünden sonra uygulama açılmadıysa widget eski dönemin bakiyesini gösteriyor; `updatedAt` zaten taşınıyor ama kullanılmıyor.
- **Sekme başlıklarını yerelleştir ve verify-localizations'a `Text(değişken)` uyarısı ekle (kusur 5)** (S) — Uygulamanın her ekranında görünen üç etiket 7 dilde Türkçe kalıyor. Aynı kalıp (String dönen hesaplanmış özellik → Text) başka yerlerde de olabilir; betiğe `var title: String` + dizge sabiti dönen switch kalıbını uyarı olarak tanıtmak sınıfı kapatır.
- **Hatırlatma ufkunu genişlet (12 saat → birkaç gün, 64 bekleyen sınırına tavanlı)** (S) — Hatırlatmalar yalnızca Dashboard.refresh() koşunca planlanıyor ve pencere 12 saat (NotificationManager.swift:170). Kullanıcı uygulamayı o gün açmadıysa hiçbir toplantı için bildirim gelmiyor — özelliğin vaadiyle çelişen sessiz bir boşluk. Arka plan görevi olma
- **Widget/Kontrol intent'lerini iki hedefe de derlenen ortak dosyaya taşı** (S) — WidgetIntents.swift yalnız uzantı hedefinde (project.yml:141-145). Apple'ın Kontrol belgeleri uygulamayı açan intent'in hem uygulama hem uzantı hedefinde bulunmasını istiyor; yalnız uzantıda duran `openAppWhenRun` intent'inin uygulamayı öne getirmediği bilinen
- **Kutuyu anında tüket: intent uygulama sürecinde çalışınca bildirim gönder** (S) — Bugün istek ancak refresh()'in SONUNDA, veritabanı okuması ve takvim senkronu bittikten sonra tüketiliyor (DashboardViewModel.swift:288) ve yalnızca scenePhase .active olduğunda. Uygulama zaten ön plandayken çalışan Siri/Kısayol intent'inde scenePhase değişmey
- **README ve yorumları bu alt sistemin gerçek durumuna çek** (S) — README "Takvim tetikleyicisi", "CallKit görüşme algılama", "Widget", "Siri" satırlarını "Tam" gösteriyor; hiçbiri çalıştırılmadı ve en az ikisi (görüşme sırasında kayıt, arka planda görüşme algılama) iOS kısıtları yüzünden büyük olasılıkla vaat edildiği gibi ç

### Arayüz

- **Süren kaydı ezen bildirim yolunu kapat + bulut yapılandırma kapısı** (S) — İki gerçek kayıt kaybı/boşa kayıt senaryosunu en ucuz yerden kapatır: (1) `handle(.startRecording)` içinde `recordingIntent == nil` koruması, (2) `canStartRecording`'e 'bulut erişimi kurulu mu' denetimi ve mod kartında dürüst çip. İkisi de mevcut RecordingGate
- **Not detayında başarısız/yarım notlar için durum kartı ve yeniden işleme** (M) — Uygulama üç yerde 'tekrar deneyebilirsin' diyor ama yol yok; çökme kurtarma ve 'işlenmeyi bekleyen sese dokunma' mantığının tamamı bu ekran olmadan kullanıcı için ölü. Mod seçimiyle (bulut başarısızsa cihaz içinde dene) en sık hata senaryosunu da çözer.
- **Not detayını kimlikten taze oku, listeleri dönüşte tazele** (S) — Görev işaretlerinin sessizce kaybolmasını (bayat upsert) kökten çözer; toggle yalnızca markdown alanını güncellerse ileride yeniden işleme ile de çakışmaz.
- **Erişilebilirlik ve yerelleştirme düzeltme paketi** (M) — Dynamic Type'ın tamamen kapalı olması App Store incelemesinde ve gerçek kullanımda en görünür erişilebilirlik kusuru. Aynı pakette: yerel ayarlı büyük harf, sekme başlıklarının çevrilmesi, VoiceOver etiket/değerleri, 'Kurulumu Bitir' yazımı, önerilen model roz
- **Derleyicinin bakmadığı iki arayüz hata sınıfı için Tools betiği** (S) — Bu incelemede bulunan iki sınıf (String değişkeniyle `Text(...)`/`accessibilityLabel(...)` → çevrilmeyen metin; parametresiz `.uppercased()` → Türkçe bozulması) mevcut verify-localizations/verify-new-symbols kalıbına tam uyuyor ve tekrar etmeleri çok olası. CI
- **Model indirme durumunu uygulama ömürlü merkeze taşı ve iptal kapısını düzelt** (M) — Büyük indirme sırasında ekrandan çıkmak olağan; bugün indirme görünmez sürüyor, satır 'İndir'e dönüyor ve çift indirme birbirinin dosyasını silebiliyor. Merkez, Dashboard'un da 'indiriliyor' durumunu göstermesini sağlar.
- **Dışa aktarma: TXT / Markdown / SRT üreticileri ve paylaşım menüsü** (M) — Pro kartındaki vaadi (kısmen) gerçeğe çevirir ve başarılı notun tek çıktısı olan ham markdown paylaşımını iyileştirir. SRT zaman damgalı segmentlerden saf fonksiyonla üretilir, tamamen birim testlenebilir. PDF yazılana kadar paywall metninden çıkarılır.
- **Paywall ve Dashboard metin kararlarını görünümden saf tiplere çıkar ve testle** (S) — `bodyText`, `canFallBackToOffline`, `recordButtonState`, kota hapı metni gibi 'kullanıcıya ne söylenecek' kararları bugün private View üyeleri; hiçbiri testlenemiyor. Uygulama hiç çalıştırılmadığı için bu kararların tek doğrulama yolu birim testi (ör. plan 0 d
- **CI'da XCUITest ile ekran görüntüsü üretip artifact olarak yükle** (L) — Uygulama bugüne kadar hiç görülmedi. Simülatör CI'da zaten var; onboarding'i atlayan ve bellek içi depo + örnek notlarla açılan bir başlatma argümanı ile her ekranın tr/ar, normal/büyük yazı görüntüsü alınıp iş akışı çıktısı olarak indirilebilir. Mac olmadan i
- **Geri alınamaz işlemler ve izin çıkmazları için küçük UX düzeltmeleri** (S) — Not silme (ses dosyasıyla birlikte, onaysız, bağlam menüsünden) geri alınamaz; onboarding'de reddedilen mikrofon ve Dashboard'da reddedilen bildirim için Ayarlar'a götüren düğme yok; takvim izni varken toplantı listesi bildirim iznine rehin.

### Yayın hazırlığı

- **Gizlilik manifestini koda eşitle + widget manifesti + CI doğrulaması** (S) — Yüklemede otomatik ret/uyarı (ITMS-91053) üreten tek kesin madde bu; ayrıca App Store gizlilik etiketleri bu dosyadan türetilecek. Derleyici gerektirmiyor, plist düzenlemesi.
- **CI'a Release + gerçek cihaz (generic/platform=iOS) derleme işi ekle** (S) — Bugüne kadar yalnız Debug/simülatör derlendi. Release (wholemodule, -O) yapılandırması ve llama.xcframework'ün ios-arm64 dilimi hiç linklenmedi; arşivde ilk kez Mac'te patlaması muhtemel sınıf. `xcodebuild build -configuration Release -destination 'generic/pla
- **Bağımlılıkları sabitle: argmax-oss-swift exactVersion, Xcode sürümü, llama sha256** (S) — project.yml `from: 0.9.0` diyor, CI 0.18.0 çözüyor; Package.resolved .gitignore'da. 1.0 öncesi pakette her minor sürüm API kırabilir ve hiçbir kod değişmeden CI kırmızıya döner (derleyici yalnız orada). Xcode da `latest-stable` (şu an 26.3) ile yüzüyor.
- **Bulut dalından düşen kayıt için doğru gizlilik notu + test** (S) — Kalıcı saklanan özet gövdesinde yanlış gizlilik beyanı (kusur 1). Ürünün ana vaadi "cihazdan çıkmaz" olduğu için yanlış olduğu tek yer bile itibar ve inceleme riski.
- **Bulut modu için ilk kullanımda açık rıza ekranı (alıcıları adıyla söyleyen)** (M) — Arayüzde Groq ve Anthropic'in adı hiç geçmiyor; tek açıklama "Ses şifreli olarak işlenmek üzere buluta gönderilir" (ProcessingProtocol.swift:43). App Store 5.1.2(i) kişisel verinin üçüncü taraf yapay zekâya gönderilmesinden önce açık bildirim ve açık izin isti
- **Görüşme kaydı uyum paketi: ayar anahtarı, rıza hatırlatması, CN bölgesinde CallKit'i kapatma** (M) — CallObserverService.shared her açılışta koşulsuz CXCallObserver kuruyor (AppDelegate.swift:19) ve bağlanan HER görüşmede timeSensitive bildirim gönderiyor; kapatacak ayar ve "karşı tarafın rızası" metni yok (depoda rıza/consent araması boş). zh-Hans yerelleşti
- **Paywall'ı gönderilebilir hale getir: yerel sağlayıcıda satın alma kartını kapat, yasal bağlantı yuvaları, var olmayan özelliği kaldır** (M) — Bugünkü derlemede "PRO'YA GEÇ" düğmesi kullanıcıya "Abonelik altyapısı henüz bağlanmadı" diyor, fiyat sabit ₺149,99 ve PDF/SRT dışa aktarma vaadi karşılıksız (2.1 ve 2.3.1 riski). Ayrıca otomatik yenilenen abonelik ekranında zorunlu olan Kullanım Koşulları + G
- **Uygulama içi açık kaynak lisansları ekranı** (S) — Uygulama paketi MIT lisanslı Whisper tokenizer dosyalarını ve llama.framework'ü, derlemede Apache-2.0 swift-transformers'ı dağıtıyor; lisans metinleri yalnız depo kökündeki THIRD-PARTY-NOTICES.md'de ve pakete girmiyor (Ayarlar'da lisans araması boş). MIT/Apach
- **Kullanılmayan konuşma tanıma izni ve ölü Ayarlar satırının temizliği + README güncellemesi** (S) — Üç küçük ama yanıltıcı kalıntı (kusur 5, 6, 7) tek değişiklikte kapanır; yayın öncesi inceleme sorularını azaltır ve README'yi yeniden güvenilir tek kaynak yapar.
- **verify-localizations.py'yi genişlet: belirsiz çoğul, ölü katalog anahtarı, InfoPlist ↔ project.yml eşleşmesi** (S) — Betik bugün CI'ın gösterdiği çoğul uyarısını yakalamıyor; katalogda kaynakta karşılığı kalmamış anahtarları (406 anahtar / ~385 kaynak kullanımı) ve project.yml'deki izin anahtarlarıyla InfoPlist.xcstrings anahtarlarının birebir eşleşmesini de denetlemiyor. CI

### Test paketi

- **Kayıt→işleme akışını RecordingView'dan test edilebilir bir modele çıkar ve uçtan uca sına** (L) — Uygulamanın en riskli yolu (durdur → notu .processing yaz → router → kota düş → .ready/.failed yaz → tekrar dene/iptal/sil) bugün bir SwiftUI struct'ının içinde ve sıfır testi var; çift durdurma ve yanlış hata paneli kusurları tam burada. Sahte kaydedici + Stu
- **Başarısız notu sonradan yeniden işleme (ölü 'tekrar dene' sözünü gerçek yap)** (M) — Çökme kurtarma, ses koruma ve dört ayrı metin bu yola dayanıyor ama yol yok; uçakta işleme patlayan kullanıcı sheet'i kapatınca kaydı sonsuza kadar 'İşlenemedi' kalıyor. Yukarıdaki modelin `reprocess(note:)` girişi ile NoteDetail/kart üzerinden açılabilir ve t
- **CloudHTTP.perform için enjekte edilebilir bekleme + yeniden deneme döngüsü testleri** (S) — Kümülatif sayaç tasarımının ve PROXY-SOZLESMESI §2.1'in dayandığı döngü doğrudan hiç sınanmıyor: 429→200 başarı, tam 3 deneme tavanı, yeniden denenmeyen kodda tek istek, URLError yeniden denemesi, notConnectedToInternet'te anında çıkış, iptalde CancellationErr
- **Proxy sözleşmesi testleri: belgedeki her yol/başlık/gövdeyi koda sabitle** (M) — Sunucu yokken sözleşmenin tek koruyucusu testler; bugün proxy yolu yalnız hasPrefix ile, senkron isteği yalnız consumedSeconds ile sınanıyor. Sabitlenecekler: `{taban}/v1/proxy/{groq|anthropic}/...` tam URL (taban sonda / ve alt yol içerirken de), Bearer oturu
- **Uzun kayıt yolunu gerçekten koştur: sentezlenmiş WAV ile AAC sıkıştırma + parçalama + çok parçalı yükleme testi** (M) — README'de 'Tam' işaretli özellik (25 MB üstü kayıt) hiç çalıştırılmadı; encodeM4A/compressAndSplit ve CloudASRClient'ın çok parçalı döngüsü (allowEmpty, zaman kaydırma) sıfır kapsamda. Simülatörde AVAudioFile ile 16 kHz mono birkaç dakikalık sinüs/sessizlik WA
- **Test yalıtımını onar: dizin/aktif-kayıt/UserDefaults enjeksiyonu** (S) — Paralel paketlerin aynı Recordings dizinini budaması ve global anahtarları ezmesi rastgele kırmızı CI üretebilir; tek derleyicinin CI olduğu bir projede sahte kırmızı en pahalı gürültü. Aynı enjeksiyon migrateLegacyNotesIfNeeded (bugün sıfır test, eski JSON'u 
- **Model hazırlığı pozitif yolu + DashboardViewModel'in sınanmayan yarısı** (M) — Bütün kapı testleri 'CI'da model yok' varsayımına yaslanıyor; model KURULUYKEN offline kaydın başladığı, select(mode:)'un kabul ettiği, recordingFinished'in notu/segmentleri yazıp kotayı tazelediği, bildirim olayının kapıdan geçtiği hiç sınanmıyor. OfflineMode
- **Küçük ama gerçek düzeltmeler + her birine bir test** (M) — Okumada bulunan dar kusurlar tek tek küçük: bulut iptalinin yutulması, online motorun ilerleme bildirmemesi, bilet defterinin açık tarafa düşmesi, QuotaManager kilidi, arka plan oturumunun yeniden kurulması, işlenmemiş notların 'işledin' sayılması, PaywallView
- **README/yorumları kodla eşitle ve 'neyin sınanmadığını' belgeye yaz** (S) — README yanlış modeli anlatıyor ve 'Tam' sütunu hiç koşmamış yolları (uzun kayıt, arka plan indirme, tekrar deneme) kapsıyor; sabah okuyacak kişi için dürüst bir 'testle kanıtlı / yalnız derleniyor / hiç koşmadı' ayrımı karar vermeyi kolaylaştırır.

## Yalnızca senin çözebileceklerin

Aşağıdakiler bir Mac, bir sunucu, bir hesap ya da bir ürün kararı istiyor; kodla kapatılamaz.

- Mac + gerçek cihaz: AVAudioEngine kaydının uçtan uca tek bir kez çalıştırılması. Giriş formatı, 16 kHz dönüştürme, dosyanın oynatılabilirliği ve sink'in dealloc ile dosyayı düzgün kapatıp kapatmadığı hiç gözlenmedi.
- Gerçek cihaz: `.voiceChat` oturum modunun AVAudioEngine giriş düğümünde donanım AEC'yi gerçekten devreye alıp almadığı (kod `setVoiceProcessingEnabled` çağırmıyor; README 'donanım AEC' diyor). Yalnızca hoparlörde ses çalarken kayıt alınarak doğrulanabilir.
- Gerçek cihaz: ekran kilitliyken/arka planda kaydın sürmesi, SwiftUI gözlemcilerinin arka planda çalışıp kota otomatik durdurmasını tetiklemesi ve durdurma sonrası (ses oturumu kapandıktan sonra) işlemenin askıya alınıp alınmadığı.
- Gerçek cihaz: arama/Siri/alarm kesintisi, .shouldResume'suz kesinti, Bluetooth kulaklık takma-çıkarma ve medya servisleri sıfırlanması senaryoları. Simülatör bunları üretmiyor.
- Gerçek cihaz: kayıt sırasında öldürülen uygulamada WAV başlığının (RIFF/data boyutu) hangi durumda kaldığı; kurtarma önerisindeki başlık onarımının gerekip gerekmediğini bu belirler.
- Ürün kararı: kota kayıt ortasında dolduğunda kayıt kesilsin mi (bugünkü davranış) yoksa kayıt sürüp yalnızca işleme mi beklesin. PROXY-SOZLESMESI.md §5.4 çevrimdışı tüketim için 'kayıt yine alınır, yalnızca işleme bekler' yönünü öneriyor; bu ekran tersini yapıyor.
- Ürün kararı: kayıt ortasında ölen oturumdan kurtarılan yarım ses kullanıcıya otomatik mi işlensin, yoksa yalnızca 'tekrar dene' ile mi sunulsun (kota tüketimi açısından fark ediyor).
- Gerçek cihazda bellek ölçümü: Whisper large-v3-turbo + SpeakerKit + Qwen3.5-2B (1,28 GB + KV) sırasıyla jetsam sınırı; 6 GB eşiğinin ve n_ctx 4096 / Q8 KV ayarının doğrulanması (Mac + cihaz).
- Qwen3.5-2B ile Qwen3-1.7B'nin gerçek Türkçe deşifreyle yan yana kalite karşılaştırması ve mmproj'suz metin-only yüklemede M-RoPE doğruluğu (NeuralModelStore.swift'te 'DOĞRULANMAMIŞ' notu) — cihaz/Mac ve ürün kararı.
- Metal'de flash attention + kuantize KV (type_k/type_v Q8_0) bağlamının gerçekten kurulabildiği; kurulamazsa llama_init_from_model nil döner ve sessizce çıkarımsala düşülür — yalnız cihazda görülür.
- large-v3-turbo'nun ilk yüklemede ANE derleme süresi ve verifyInstallation'ın bu sürede kullanıcıya nasıl göründüğü — cihaz.
- Arka plan URLSession'ın uygulama öldürüldükten sonra yeniden başlatıp dosyayı teslim etmesi ve Wi-Fi yokken (allowsCellularAccess=false) görevin süresiz beklemesi — yalnız gerçek cihazda sınanır.
- Uygulama güncellemesinde veri kapsayıcısı yolunun değişip değişmediğinin fiilen gözlenmesi (TestFlight/cihaz; geliştirici hesabı gerekir).
- Ürün kararı: 1,28 GB model hücresel veriyle indirilebilsin mi (koddaki yorum 'sistem ayarına bırakıyoruz' diyor, kod hücreseli kapatıyor).
- Ürün kararı: cihaz içi deşifrede dil ipucu kullanıcıya sorulsun mu (bugün her zaman otomatik tespit; OfflineProcessingEngine languageHint: nil geçiyor).
- Oturum jetonu akışı (sözleşme §8.1): `setSessionToken` için çağrı yeri yok; sunucu, RevenueCat kimliği ve jeton ömrü/yenileme kararı gerekiyor. Bu olmadan proxy rotası hiçbir istek gönderemez.
- `AuraCloudProxyBaseURL` ve gerçek proxy sunucusu: bulut modunun uçtan uca tek bir isteği bile bugüne kadar çalışmadı.
- Gerçek sağlayıcı doğrulaması (anahtar/hesap gerekir): Groq'un `language` alanını hangi biçimde döndürdüğü, `claude-sonnet-5` / `claude-opus-5` / `claude-haiku-4-5` kimliklerinin ve `thinking: adaptive` + `output_config.effort` gövdesinin kabul edilip edilmediği, 25 MB sınırının güncelliği.
- AAC kodlama yolunun (`AudioUploadPreparer.encodeM4A`) gerçek kayıtla doğrulanması: 32 kbps mono 16 kHz çıktının boyutu, kodlayıcının bit hızını reddettiği durum, 2 saatlik kayıtta süre ve bellek. Testler `PassthroughUploadPreparer` kullandığı için bu kod CI'da hiç çalışmıyor; Mac ya da cihaz gerekir.
- Ürün kararı: kısmen başarısız bulut işinde (ASR sunucuda ölçüldü, sonra cihaz içine düşüldü) hangi havuzdan ne kadar düşüleceği ve sunucunun parçalı kayıtta bindirmeyi sayıp saymayacağı.
- Ürün kararı: kota tükenmesi için kesin durum kodu (402 mi) ve bulut kotası bitince cihaz içine otomatik düşülüp düşülmeyeceği.
- Ürün kararı: bulut özetleme reddedildiğinde (`cloudRefused`) ya da 401 aldığında bugün sessizce cihaz içi özete düşülüp bulut dakikası faturalanıyor; bunun istenen davranış olup olmadığı.
- Kurumsal anahtar uç noktaları (§4): istemci hazır, sunucu ve kurum/hesap modeli yok.
- Saatini ileri alan kullanıcının erken yenileme alması (QuotaManager.renewIfNeeded cihaz saatine bakıyor): cihazda güvenilir saat yok, gerçek savunma sunucu senkronu/imzalı bilet — proxy sunucusu gerekiyor.
- QuotaSyncService'in gerçekten çalışması: AuraCloudProxyBaseURL, oturum jetonu akışı (§8.1, setSessionToken'ın üretimde çağrı yeri yok) ve /v1/quota/sync sunucu uygulaması gerekiyor.
- Bilet özelliğinin açılması: AuraTicketPublicKey boş (project.yml:121); özel anahtarı tutacak ve bilet imzalayacak sunucu gerekiyor.
- Bilet dakikası ile senkron bakiyesinin ilişkisi (sunucu bileti 'verilen'e ne zaman katar, ek dakika dönem sonunda yanar mı): ürün + sunucu sözleşmesi kararı.
- §5.4 çevrimdışı tavan sayısı (kaç gün / kaç dakika bildirilmemiş kullanım): ürün kararı.
- Abonelik bitişinde planın ücretsize inmesi ve satın alma/geri yükleme sonuçlarının gerçek kaynağı: RevenueCat hesabı ve App Store Connect gerekiyor.
- Keychain davranışının gerçek cihazda doğrulanması (yeniden kurulumda sayaç/bootstrap bayrağı/defterin kalması, ilk kilit açılmadan önce okuma hataları) ve widget'ın App Group üzerinden anlık görüntüyü okuması: Mac + cihaz + geliştirici takımı gerekiyor.
- groupContainer: .automatic ile store'un gerçekte hangi konteynere açıldığı ve App Group yetkisi eklenip kaldırıldığında ne olduğu ancak imzalı bir derlemeyle cihazda/simülatörde görülebilir (Mac ve geliştirici takımı gerekir).
- Kayıt sırasında öldürülen oturumdan kalan WAV'ın (AVAudioFile kapatılmadan) okunabilir olup olmadığı ve gerekiyorsa başlık onarımı Mac'te gerçek kayıtla doğrulanmalı.
- Hafif göçün (varsayılan değerli processingStateRaw alanı) eski bir store üzerinde gerçekten çalıştığı ancak diskte store bulunan gerçek bir kurulumla sınanabilir; CI yalnızca bellek içi konteyner kullanıyor.
- Ürün kararı: işlenmiş notların sesi ne olacak? Bugün dinleme, dışa aktarma ya da yeniden işleme yok ama WAV süresiz saklanıyor (README'ye göre saniyede yaklaşık 32 KB). Oynatma mı eklenecek, işleme sonrası otomatik silme/saklama süresi mi gelecek?
- Ürün kararı: başarısız not yeniden işlenirken notun kaydedildiği mod/havuz mu, kullanıcının o anki seçimi mi kullanılacak ve kota hangi havuzdan düşecek?
- Ürün kararı: ses dosyaları ve store için dosya koruma sınıfı (kilitliyken erişim) ve iCloud/iTunes yedeğine dahil edilme; "veri cihazdan çıkmaz" vaadi açısından Documents/Recordings bugün varsayılan olarak yedeğe giriyor olabilir, kodda isExcludedFromBackup ayarı görmedim ama davranışı cihazda doğrulamak gerekir.
- Görüşme kaydı özelliğinin kendisi (Mac/cihaz + ürün kararı): iOS etkin bir hücresel görüşme sırasında üçüncü taraf uygulamanın ses oturumunu etkinleştirip mikrofondan kayıt başlatmasına bildiğim kadarıyla izin vermiyor; öyleyse "Hoparlörü açarak kaydı başlatabilirsiniz" bildirimi tutulamayan bir söz. Gerçek cihazda bir görüşme sırasında denenmeden bilinemez; doğrulanırsa özellik kaldırılmalı ya da "görüşme bitince not al" biçimine çevrilmeli.
- CXCallObserver geri çağrıları yalnız süreç çalışırken geliyor; uygulama askıdayken (UIBackgroundModes yalnız `audio`) görüşme algılanmaz. NotificationManager.swift:250'deki "uygulama arka plandayken ipucu verir" iddiası cihazda doğrulanmalı.
- CallKit kullanan uygulamaların Çin App Store'unda sorun yaşadığı biliniyor; uygulama zh-Hans yerelleştirmesiyle geliyor. Çin mağazasında yayın yapılacak mı, yapılacaksa CallKit o bölgede kapatılacak mı — ürün/hukuk kararı.
- Time Sensitive Notifications yetkisi (Apple geliştirici hesabı): Support/AuraVoice.entitlements içinde açık duruyor; hesapta capability açılmadan imzalama başarısız olur. Takım kimliği ve App Group kaydı da aynı hesaba bağlı.
- Widget düğmesi ve Kontrol Merkezi düğmesinin uygulamayı gerçekten öne getirip getirmediği, App Group köprüsünün iki süreç arasında çalıştığı, kilit ekranı ailelerinin yerleşimi — yalnız cihaz/simülatörde elle görülebilir (CI model/arayüz çalıştırmıyor).
- Siri ifadelerinin 8 dilde tanınması ve Action Button ataması — gerçek cihaz ve Siri gerekir; katalog tam ama ifadelerin doğallığı ana dili konuşan biri tarafından gözden geçirilmedi.
- Onboarding tam ekran kapağı açıkken ya da kullanıcı başka sekmedeyken Dashboard'un kayıt sayfasını sunup sunamadığı (istek o sırada tüketilip kaybolabilir) — SwiftUI sunum davranışı, simülatörde denenmeli.
- Uygulama açılmadan hatırlatma planlamak için arka plan yenilemesi (BGAppRefreshTask + EKEventStoreChanged): kod yazılabilir ama sistemin görevi gerçekten çalıştırdığı yalnız cihazda doğrulanır; ayrıca ek arka plan modu App Store incelemesinde gerekçe ister (ürün kararı).
- Kullanıcının takvim/görüşme tetikleyicilerini ayrı ayrı kapatabileceği ayar ve hatırlatma öncülük süresi (bugün sabit 2 dk) — ürün kararı.
- Mac/simülatör: hiçbir ekranın gerçek düzeni, RTL aynalaması, VoiceOver okuma sırası, Dynamic Type taşmaları ve animasyonları elle görülmedi; bu incelemedeki SwiftUI yaşam döngüsü bulguları (sheet(item:) değişimi, pop sonrası .task'ın yeniden çalışmaması) kod okumasına dayanıyor ve cihazda doğrulanmalı.
- Sunucu (proxy + oturum jetonu §8.1): Bulut modu, Ayarlar'daki 'Bulut Erişimi' satırının 'BAĞLI' durumu, Kurumsal Anahtar ekranı ve paywall'daki bulut dakikası vaatleri uçtan uca ancak sunucuyla çalışır.
- Sunucu (bilet açık anahtarı): 'Dakika Bileti Kullan' ekranı AuraTicketPublicKey boş olduğu için her zaman 'özellik kapalı' notunu gösteriyor.
- RevenueCat / App Store Connect hesabı: paywall'daki fiyat sabit '₺149,99' metni, 'PRO'YA GEÇ' ve 'Satın alımları geri yükle' düğmeleri bugün yalnızca 'altyapı bağlanmadı' diyebiliyor; gerçek yerelleştirilmiş fiyat mağazadan gelmeli.
- Ürün kararı: sunucu gelene kadar Bulut modu kartı ve Pro planı arayüzde gizlenecek mi yoksa 'yakında' olarak mı gösterilecek.
- Ürün kararı: dışa aktarma (PDF/SRT/TXT) gerçekten Pro'ya özel mi olacak, kapsamı ne; karar verilene kadar paywall metni ne diyecek.
- Ürün kararı: mikrofon izni reddedilince onboarding'in uygulamayı tamamen kilitlemesi (notlara bile girilememesi) korunacak mı.
- Ürün/hukuk: Ayarlar'daki 'Gizlilik' satırı eylemsiz; App Store için gizlilik politikası URL'si ve metni gerekiyor.
- Apple geliştirici takımı: DEVELOPMENT_TEAM iki hedefte de boş; App Group (group.com.auravoice.shared) ve Time Sensitive yetkisi imzalama profiline girmeden arşiv alınamaz. CI CODE_SIGN_ENTITLEMENTS="" ile derlediği için Support/*.entitlements dosyaları hiç doğrulanmadı.
- Mac: uygulama hiç çalıştırılmadı; iPad desteği (TARGETED_DEVICE_FAMILY 1,2) beyan edildiği için iPad ekran görüntüsü ve iPad incelemesi zorunlu olacak — düzenin iPad'de çalıştığı bilinmiyor. Ya Mac'te doğrulanmalı ya da ürün kararıyla yalnız iPhone'a ("1") indirilmeli.
- Gizlilik politikası ve kullanım koşulları URL'leri: App Store Connect'te zorunlu, abonelik ekranında da gösterilmeli; metnin yazılması ve barındırılması kullanıcıya/hukuka bağlı.
- RevenueCat + App Store Connect: gerçek fiyat, abonelik süresi ve geri yükleme ancak mağaza ürünü tanımlanınca gelir; o zamana kadar paywall'daki Pro kartı çalışmayan bir satın alma gösteriyor (kapatılması önerildi, açılması hesaba bağlı).
- Proxy sunucusu: bulut modu bugünkü derlemede bireysel kullanıcı için tamamen erişilemez (AuraCloudProxyBaseURL yok, BYOK yüzeyi bilinçli olarak yok). Mağazaya bu haliyle gönderim, seçilebilir ama çalışmayan bir mod içerir; ya sunucu gelmeli ya da ürün kararıyla ilk sürüm yalnız Zero-Cloud olarak konumlanmalı.
- Ürün kararı: görüşme kaydı istemi varsayılan açık mı kapalı mı olacak, Çin mağazasında dağıtım yapılacak mı (CallKit kısıtı), Siri ifadesindeki "gizli kayıt" adlandırması korunacak mı.
- Ürün kararı: PROXY-SOZLESMESI.md §5.4 — cihazın senkronsuz ne kadar çalışabileceği (gün ya da dakika eşiği).
- App Store Connect gizlilik etiketleri (nutrition label) ve inceleme notu (görüşme kaydının kendiliğinden başlamadığı açıklaması) ancak hesapla girilebilir; içerik depoda hazırlanabilir.
- ~~llama.xcframework sha256 değeri: son 40 CI koşusunun hepsi önbellekten döndüğü için günlükte yok; sabitlemek için bir önbellek ıskası (CI koşusu) ya da 286 MB'lık zip'in indirilmesi gerekiyor.~~ **KAPANDI (dalga 1):** pin GitHub release API'sinden alındı ve run 46525953588'deki önbellek ıskasında gerçek indirmeyle doğrulandı.
- Uygulamanın bir kez gerçekten çalıştırılması (Mac + simülatör/cihaz): AVAudioEngine kaydı, kesinti/Bluetooth rotaları, RecordingView'ın gerçek zamanlama davranışı (çift durdurma yarışının sahada doğrulanması dahil) yalnızca orada görülebilir.
- Üç Keychain deposu (KeychainQuotaStorage, KeychainCredentialStore, KeychainTicketLedgerStorage): CI imzasız derlemede Keychain yazmayı reddettiği için hiç test edilemiyor; imzalı derleme = Apple geliştirici takımı gerekir.
- Gerçek model çıkarımı: WhisperKit ASR, llama.cpp/Qwen3.5-2B (mimarisi kodda 'doğrulanmamış' işaretli), SpeakerKit ayrıştırma — CI model indirmiyor; kalite ve bellek ölçümü cihaz ister.
- Widget / Kontrol Merkezi / Siri-App Intents / CallKit / EventKit / bildirim eylemleri ve App Group paylaşımı: imzalı yetkiler ve gerçek sistem servisleri gerekir.
- Proxy sunucusuyla gerçek entegrasyon: oturum jetonu akışı (§8.1, iki tarafta da yok), /v1/quota/sync'in gerçek sunucu davranışı, kota tükenmesi durum kodu kararı.
- RevenueCat sağlayıcısı ve satın alma/geri yükleme akışının gerçek mağazayla sınanması (hesap gerekir).
- Ürün kararı: çevrimdışı kalma sınırı (§5.4) — sayı verilmeden istemci tarafı infaz ve testi yazılamaz.
- Ürün kararı: 31'inde başlayan dönemin Şubat'tan sonra kalıcı olarak 28'ine kayması (QuotaManager.currentPeriodStart ardışık ay ekliyor; QuotaRenewalTests.handlesShortMonths bunu bilerek gevşek bırakmış) istenen davranış mı?
