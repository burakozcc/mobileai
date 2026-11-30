# AuraVoice

Online (Bulut) / Offline (Zero-Cloud) çift motorlu toplantı ve ses kayıt
uygulaması. İki mod ayrı dakika kotasıyla ölçülüyor. iOS 17+, Swift 6 katı eşzamanlılık, SwiftUI + SwiftData.

**Durum:** Test paketi GitHub Actions'ta gerçek `xcodebuild` ile koşuyor; güncel
test/suite sayısı için son iş akışı çıktısına bakın (buraya elle yazılan sayı
her değişiklikte bayatlıyordu). Uygulama henüz bir cihazda veya simülatörde
**çalıştırılmadı** — geliştirme Windows'ta yapıldığı için doğrulama CI üzerinden
yürüyor ve derleyici yalnızca orada çalışıyor. İlk çalıştırma bir Mac
gerektiriyor (aşağıda).

Bilinen kusurların, kodla kapatılabilecek işlerin ve yalnızca bir Mac / sunucu /
ürün kararıyla çözülebileceklerin güncel listesi
**[DURUM-VE-PLAN.md](DURUM-VE-PLAN.md)** içinde. Bu README mimariyi ve kurulumu
anlatır; "şu an ne bozuk" sorusunun cevabı orada. İkisi çelişirse kod ve o belge
kazanır, burası düzeltilir.

---

## Projeyi açma

`.xcodeproj` depoda tutulmuyor (pbxproj birleştirme çatışmaları yüzünden).
`llama.xcframework` de tutulmuyor (ikili; 286 MB'lık release zip'inden
üretiliyor). Bir Mac'te:

```bash
brew install xcodegen && bash Tools/fetch-llama.sh && xcodegen generate && open AuraVoice.xcodeproj
```

`Tools/fetch-llama.sh` neden var: llama.cpp'nin **güncel** release
artifact'ında iOS simülatör dilimi yok (PR #27252, 2026-08-17 — release iş
akışı artık yalnızca `macos ios-device` deriyor). Testler simülatörde koştuğu
için betik PR öncesi son sürüme (`b10456`) pinlendi, gereksiz dilimleri ve
dSYM'leri atıyor.

İndirilen zip **sha256 ile doğrulanıyor** ve tutmazsa açılmıyor: içinden çıkan
`llama.framework` uygulamaya gömülüp imzalandığı için bayt sayısı tek başına
yeterli bir kanıt değildi. Pin, GitHub release API'sinin bildirdiği özetten
alındı (betiğin başında yazılı) ve **gerçek bir indirmede sınandı**: dalga-1'in
ilk CI koşusu (run 46525953588) önbelleği ıskaladı, zip'i indirdi ve
`sha256 dogrulandi` yazdı; iki dilim (`ios-arm64`, `ios-arm64_x86_64-simulator`)
korundu. CI önbelleğinin anahtarı etiketle birlikte betiğin özetini de
taşıyor: pin ya da etiket değiştiğinde önbellek ıskalıyor ve indirme + sha256
doğrulaması gerçekten koşuyor. Betik değişmediği sürece önbellek isabet ediyor
ve betik CI'da koşmuyor.

Testler:

```bash
xcodebuild test -project AuraVoice.xcodeproj -scheme AuraVoice -destination 'platform=iOS Simulator,name=iPhone 16' -testLanguage tr -testRegion TR
```

### CI işleri

| İş akışı / iş | Ne zaman | Ne yapıyor |
|---|---|---|
| `ios-build.yml` → **Build & Test (iOS Simulator)** | her push, PR | Katalog ve sembol denetimi, Debug + simülatör derlemesi, bütün birim testleri (`-testLanguage tr`), paketteki dil ve gizlilik manifesti denetimi |
| `ios-build.yml` → **Build (iOS device, Release)** | her push, PR (test işiyle paralel) | `generic/platform=iOS` için **Release** (wholemodule, `-O`) imzasız derleme; ürünün içinde uygulama ve `llama.framework` ikililerinin arm64 olduğu ve llama'nın gerçekten gömüldüğü denetleniyor |
| `duman-testleri.yml` → **Smoke (real models)** | elle (Actions → Run workflow) + haftalık (Pazartesi) | Gerçek modellerle duman testleri (`AuraVoiceTests/DumanTestleri.swift`), aşağıda |

**Cihaz derlemesi neden ayrı iş:** simülatör derlemesi Release
optimizasyonunu, `#if targetEnvironment(simulator)` / `#if DEBUG` arkasındaki
kodu ve llama'nın `ios-arm64` cihaz dilimine linklemeyi hiç görmüyor; bu
sınıfın hataları aksi halde ilk kez bir Mac'te "Archive" alınırken çıkardı.
Cihaz dilimi xcframework'te **var** (`fetch-llama.sh` onu korumazsa betik
duruyor; son koşuların günlüğünde iki dilim de listeleniyor), iş yine de
önbellekten dönen eski bir çerçeveye karşı ayrıca bakıyor. İş **imzasız**:
derlemeyi ve linklemeyi doğruluyor, imzalamayı, yetkileri
(`Support/*.entitlements`) ve cihazda açılmayı doğrulamıyor. Bu iş dalga-2'de
eklendi; bu satır yazılırken ilk koşusunun sonucu görülmemişti.

**Duman testleri:** `Tools/fetch-smoke-models.py` iki herkese açık modeli
commit'e sabitlenmiş adreslerden indirip her dosyanın özetini doğruluyor —
WhisperKit **tiny** (`argmaxinc/whisperkit-coreml`, ~77 MB) ve
**SmolLM2-135M-Instruct Q4_K_M** (`bartowski/SmolLM2-135M-Instruct-GGUF`,
~105 MB; ChatML şablonlu, üretimdeki Qwen'in yerine geçen küçük bir model).
Konuşma örneği runner'da macOS `say` ile üretilip 16 kHz mono WAV'a
çevriliyor. Testler yalnız `AURA_SMOKE_MODELS_DIR` varken koşuyor (iş akışı
`TEST_RUNNER_AURA_SMOKE_MODELS_DIR` veriyor; xcodebuild öneki atıp test
sürecine geçiriyor); normal test işinde "atlandı" görünürler. İş, iki duman
suite'inin gerçekten "passed" yazdığını ayrıca denetliyor — değişken test
sürecine ulaşmazsa yeşil değil kırmızı olsun diye. Sınırı: simülatörde Core ML
ve llama CPU'da koşuyor; cihazdaki hız, bellek ve ANE/Metal yolu bu işle
doğrulanmıyor. Zamanlanmış tetikleme GitHub'da yalnız varsayılan dalda
(`main`) çalışıyor. İlk koşunun sonucu bu satır yazılırken görülmemişti;
simülatörde WhisperKit/llama yüklemesi düşerse bu bir C sınırı hatası da
olabilir, yalnız simülatöre özgü bir kısıt da — ayırmak için günlükteki hata
metnine bakılmalı.

### Bağımlılık sabitleme

- **Xcode:** iş akışlarında `XCODE_VERSION: "26.3"` (17C529, Swift 6.2.4) —
  son yeşil koşunun günlüğünden okundu. Eskiden `latest-stable` idi; runner
  imajı yeni Xcode getirdiği gün kod değişmeden derleyici değişiyordu. İmaj
  bu sürümü kaldırırsa "Select Xcode" adımı açık hatayla düşer; o zaman iki
  iş akışındaki değer birlikte, bilinçli olarak yükseltilir.
- **argmax-oss-swift (WhisperKit + SpeakerKit):** `project.yml`'de
  `exactVersion: 0.18.0` — CI'ın son yeşil koşuda çözdüğü sürüm. **Sınır:**
  yalnız kök paket sabit. Geçişli bağımlılıklar (o koşuda: swift-transformers
  1.1.9, swift-jinja 2.5.2, swift-crypto 4.5.2, swift-collections 1.7.7,
  swift-asn1 1.7.5, swift-argument-parser 1.8.2, yyjson 0.12.0) kök paketin
  kendi aralıklarıyla çözülmeye devam ediyor, çünkü `Package.resolved` depoda
  değil (`.xcodeproj` XcodeGen ile üretildiği için onun içindeki dosya da
  tutulmuyor). Bunlardan birinin yeni bir minor sürümü hâlâ kod değişmeden
  CI'ı kırabilir; kırarsa ilk bakılacak yer Build adımındaki "Resolved source
  packages" listesi.
- **llama.cpp:** `b10456` etiketi + sha256 (yukarıda).
- **Duman test modelleri:** Hugging Face commit'i + dosya başına özet
  (`Tools/fetch-smoke-models.py` başında).

### İlk çalıştırmadan önce yapılması gerekenler

1. **Takım kimliği.** `project.yml` içinde iki hedefte de `DEVELOPMENT_TEAM: ""`
   duruyor. Kendi takım kimliğini gir ya da Xcode'da her iki hedef için
   "Automatically manage signing" işaretle.

2. **App Group.** Widget uzantısı ana uygulamayla `group.com.auravoice.shared`
   konteynerini paylaşıyor. Xcode'da **her iki hedefte** Signing & Capabilities
   → App Groups altında bu kimliği ekle. Eklemezsen uygulama yine çalışır
   (kod standart `UserDefaults`'a düşüyor), yalnızca widget düğmesi uygulamaya
   ulaşamaz.

3. **Time Sensitive Notifications.** Toplantı hatırlatmaları
   `interruptionLevel = .timeSensitive` kullanıyor. Bu yetki için Apple'dan
   onay beklenmiyor (başvuru isteyen Critical Alerts'tir); Signing &
   Capabilities → + Capability → "Time Sensitive Notifications" ile uygulama
   kimliğinde açılması yeterli. Açmak istemiyorsan
   `Support/AuraVoice.entitlements` içindeki ilgili anahtarı silip
   `NotificationManager` içinde `.timeSensitive` → `.active` yap; bildirim yine
   gider, yalnızca Odaklanma modunda susturulur. Anahtar dosyada durup yetki
   profilde yoksa imzalama başarısız olur.

Mikrofon, takvim ve arka plan ses ayarları `project.yml` içinden üretiliyor,
elle Info.plist düzenlemeye gerek yok. Konuşma tanıma izni
(`NSSpeechRecognitionUsageDescription`) bilerek **yok**: deşifre WhisperKit ile
yapılıyor, Apple'ın Speech çatısı hiç çağrılmıyor.

CI `CODE_SIGNING_ALLOWED=NO` ve `CODE_SIGN_ENTITLEMENTS=""` ile derliyor;
`Support/*.entitlements` dosyaları bugüne kadar hiçbir imzalamadan geçmedi.
Release yapılandırmasının cihaz (arm64) derlemesi dalga-2'de CI'a ayrı bir iş
olarak eklendi (yukarıda "CI işleri"), o da imzasız.

---

## Mimari

```
AuraVoice/
├── App/                     Giriş noktası, kök sekme çubuğu, AppDelegate
├── Core/
│   ├── Audio/               AVAudioEngine kaydı (16 kHz mono PCM, `.voiceChat` oturumu)
│   ├── EngineRouter/        Mod yönlendirme + iki motorun ortak sözleşmesi
│   │   ├── OfflineEngine/   WhisperKit ASR + çıkarımsal özetleme + isteğe bağlı
│   │   │                    nöral özetleyici (llama.cpp) ve model indirme
│   │   ├── OnlineEngine/    Groq Whisper + Anthropic özetleme, yükleme hazırlığı,
│   │   │                    proxy/kimlik bilgisi rotası, kurumsal anahtar iletimi
│   │   └── Diarization/     SpeakerKit (Pyannote v4) — her iki modda cihazda
│   ├── Intents/             Siri / Kısayol / widget niyetleri + App Group sözleşmesi
│   ├── Network/             Bağlantı izleyicisi (yedeğe düşme ve senkron tetikleyicisi)
│   ├── Quota/               İki havuzlu dakika bakiyesi, Ed25519 imzalı biletler,
│   │                        çevrimdışı tüketimin sunucuyla uzlaştırılması
│   ├── Storage/             SwiftData (@ModelActor), not ve segment varlıkları
│   └── Triggers/            Takvim taraması, bildirimler, CallKit gözlemcisi
├── Features/                Dashboard, Recording, Notes, NoteDetail, Settings,
│                            Onboarding, Paywall
├── UIComponents/            Tema jetonları ve paylaşılan bileşenler
└── Resources/               Asset katalogu, String Catalog'lar, gömülü tokenizer,
                             PrivacyInfo.xcprivacy

AuraVoiceWidget/             Kilit ekranı kotası + Kontrol Merkezi kaydı (iOS 18),
                             uzantının kendi PrivacyInfo.xcprivacy dosyası
```

### Bilinçli kararlar

**Sağlayıcı anahtarları uygulamada taşınmaz.** Üretim rotası `.proxy`:
anahtarlar ve kota doğrulaması sunucuda. `Info.plist` içindeki
`AuraCloudProxyBaseURL` rotayı seçiyor; tanımlı değilken kod
`.userProvidedKey` rotasına düşüyor. O rota kodda duruyor (geliştirme ve
kurumsal kurgu için) ama **bireysel kullanıcıya anahtar girdiren bir arayüz
bilerek yok** — kendi anahtarını getiren kullanıcı kotamızı atlayıp doğrudan
sağlayıcıya giderdi. Sonuç: proxy adresi girilene kadar bulut modu bireysel
kullanıcı için çalışmıyor.

**Dakika bileti sunucudan gelir.** Bakiye cihazda ve uygulama offline
çalışabildiği için Keychain tek başına yeterli değil. Ed25519 imzalı bilet
dakikanın sunucudan geldiğini kanıtlıyor; özel anahtar cihaza hiç inmiyor.
Tekrar kullanım defteri ve "en ileri görülen zaman" saat geri almaya karşı
koruyor. Kanonik imza gövdesi `MinuteTicket.swift` başında birebir belgelendi —
sunucu tarafını yazarken tahmine yer yok.

**Uzun kayıtlar için sıkıştırma + parçalama.** Ham PCM saniyede ~32 KB; 25 MB
yükleme sınırı bunu ~13 dakikaya çeviriyordu. Sınırı aşan kayıt AAC'ye
kodlanıyor (~100 dakika), o da yetmezse bindirmeli parçalara bölünüyor ve
transkriptler tek zaman eksenine dikiliyor.

**Kota iki ayrı havuz.** Cihaz içi işleme ile bulut işleme bize aynı şeye mal
olmuyor: birincisinin marjinal maliyeti sıfır (kullanıcının kendi işlemcisi),
ikincisi her dakika için sağlayıcıya ödenen para. Tek havuz bunu gizliyordu ve
iki yanlış sonuç doğuruyordu — bulut dakikasını bitiren kullanıcı Zero-Cloud
modunu da kaybediyordu, cihaz içinde çalışan kullanıcı ise bize hiçbir maliyeti
olmayan bir işlem için ücretli kotasını yakıyordu. `QuotaLane` bakiyeyi havuz
başına tutuyor; ortak olan tek şey DÖNEM (iki havuz aynı takvim sınırında
yenileniyor, kullanıcı iki yenileme tarihi ezberlemesin diye).

**Her havuzda iki kova var: plan ve ek.** Plan kovası aylık dakika; dönem
sınırında plan değerine eşitleniyor (birikmiyor), plan değişince farkı kadar
oynuyor, senkronda sunucunun dediği yazılıyor. Ek kova imzalı biletle gelen
dakika; yenileme, plan değişimi ve senkron ona dokunmuyor, yalnızca
harcandıkça azalıyor. Düşüm önce plan kovasından yapılıyor — o zaten dönem
sonunda yanacak. Eskiden ikisi tek alandaydı ve ayın 29'unda bozdurulan bilet
iki gün sonraki yenilemede siliniyordu. Kurallar `QuotaManager.swift`
başında ve testli; bilet yolu sunucu olmadığı için üretimde kapalı ve hiçbiri
cihazda doğrulanmadı.

Faturalanan havuz, isteğin modu değil işi GERÇEKTEN yapan motorunki: bulut
isteği cihaz içi motora düştüğünde dakika cihaz içi havuzdan iniyor. İmzalı
dakika biletinde de havuz alanı var ve kanonik gövdenin parçası — cihaz,
sunucunun verdiği bulut dakikasını cihaz içi havuza taşıyamıyor.

**Çevrimdışı tüketim delta değil sayaç olarak bildirilir.** Cihaz içi işleme
sunucuya hiç uğramıyor; uçaktaki kullanıcının dakikası yalnızca cihazda
düşüyor. Bağlantı geldiğinde `QuotaSyncService` her havuz için "bugüne kadar
toplam şu kadar saniye harcadım" diyen kümülatif sayacı `POST /v1/quota/sync`
ile bildiriyor, sunucu `verilen − bildirilen` hesabıyla gerçek bakiyeyi geri
yolluyor. Delta olsaydı yeniden denenen istek aynı dakikayı iki kez düşerdi;
sayaçta tekrar zararsız (sözleşme: [PROXY-SOZLESMESI.md](PROXY-SOZLESMESI.md)
§5.3). Bu servis kotayı infaz etmiyor, uzlaştırıyor: infaz cihazda kalmak
zorunda çünkü cihaz içi modun soracak kimsesi yok.

**Widget kotayı yeniden hesaplamaz.** Uygulama App Group'a anlık görüntü
yazıyor, uzantı okuyor. Kota kuralları iki yerde yaşasaydı iki farklı sayı
görürdük.

**Kayıt intent'in içinde başlamaz.** Siri / Action Button / widget yalnızca
niyeti kutuya bırakıp uygulamayı açıyor; kaydı Dashboard başlatıyor. Kayıt
ekranının açılması aynı zamanda kullanıcıya görsel onaydır.

---

## Cihazdan ne çıkıyor (gizlilik beyanı)

Ürünün tek vaadi bu olduğu için tek bir yerde, kodun **gönderebildiği** veriye
göre yazıldı — bugün açık olan rotaya göre değil. Bulut yollarının hepsi
`AuraCloudProxyBaseURL` tanımlanana kadar kapalı; ama beyan o güne bırakılsaydı
adres girildiği an yalan söylemeye başlardı.

- **Offline (Zero-Cloud) modda ses ve metin cihazdan çıkmaz.** Deşifre, özetleme
  ve konuşmacı ayrıştırma cihazda çalışır.
- "Hiçbir veri çıkmaz" **demiyoruz**: proxy rotası açıkken kota senkronu, cihaz
  içi havuzun da kullanım süresini (saniye sayacı) cihaz kimliğiyle birlikte
  sunucuya bildiriyor. İçerik gitmiyor, ölçüm gidiyor.
- Takvim etkinlikleri cihazda taranır, sunucuya gönderilmez.
- Model indirmeleri Hugging Face'ten yapılır (WhisperKit modelleri, nöral
  özetleyici); bu isteklerde kullanıcı içeriği yoktur.

`AuraVoice/Resources/PrivacyInfo.xcprivacy` ile App Store Connect'teki gizlilik
etiketi aşağıdaki tabloyla **aynı** olmalı. Amaç hepsinde "App Functionality",
izleme (tracking) hiçbirinde yok.

| App Store Connect veri türü | Manifest anahtarı | Ne gidiyor, ne zaman | Alıcı | Kimliğe bağlı |
|---|---|---|---|---|
| Audio Data | `…DataTypeAudioData` | Ses kaydı; yalnız Online modda, deşifre için | proxy → Groq | Evet |
| Other User Content | `…DataTypeOtherUserContent` | Deşifre metni; yalnız Online modda, özetleme için | proxy → Anthropic | Evet |
| Device ID | `…DataTypeDeviceID` | Keychain'de saklanan rastgele kurulum kimliği (`QuotaInstallationID`, yeniden kurulumda **kalıcı**); kota senkronunda, iki modda da | AuraVoice proxy | Evet |
| Other Usage Data | `…DataTypeOtherUsageData` | Havuz başına harcanan toplam saniye; kota senkronunda | AuraVoice proxy | Evet |

"Kimliğe bağlı" neden hepsinde Evet: proxy rotasında her istek kullanıcının
oturum jetonunu taşıyor, yani sunucu veriyi hesaba bağlayabiliyor. Sunucu henüz
yazılmadı; ne sakladığı belli olana kadar kapalı tarafa düşüyoruz. Sunucu veriyi
isteği karşılamaktan uzun tutmuyorsa Apple'ın tanımıyla bir kısmı "toplama"
sayılmayabilir — bu ancak sunucunun saklama politikası yazılınca daraltılır.

Bu listeye **eklenmesi gerekecekler** (bugün kodda karşılığı yok):
RevenueCat bağlandığında "Purchases" ve "User ID"; oturum jetonu akışı
(PROXY-SOZLESMESI.md §8.1) geldiğinde hesabı tanımlayan her alan.

Erişilen API gerekçeleri (ana uygulama): `UserDefaults` için `CA92.1` (kendi
alanı) + `1C8F.1` (widget ile paylaşılan App Group alanı); dosya zaman damgası
için `C617.1` (yalnızca uygulamanın kendi kapsayıcısındaki kayıt dosyaları:
yetim ses temizliği ve yarım kalan kaydın kurtarılması). Widget uzantısı ayrı
bir paket olduğu için kendi manifestini taşıyor
(`AuraVoiceWidget/PrivacyInfo.xcprivacy`, yalnız `UserDefaults`); eksik olsaydı
yükleme ITMS-91053 ile işaretlenirdi.

Bu liste elle tutuluyor ve **derleyici de CI da yakalamıyor**: koda boş disk
alanı (`volumeAvailableCapacity…`), sistem açılış süresi (`systemUptime`) ya da
kapsayıcı dışındaki bir dosyanın üst verisini okuyan bir çağrı eklenirse
gerekçesi aynı değişiklikte manifeste girmeli.

Uygulama içinde eksik olanlar (yayın engeli): gizlilik politikası / kullanım
koşulları bağlantısı, bulut modunda alıcıları (Groq, Anthropic) adıyla söyleyen
açık rıza adımı, üçüncü taraf lisans ekranı
([THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) yalnızca depoda).

---

## Derleyicinin yapmadığı denetimler

Geliştirme Windows'ta yürüdüğü için derleyici yalnızca CI'da çalışıyor. İki
hata sınıfı ise derleyicinin hiç bakmadığı yerde duruyor; `Tools/` altındaki
iki betik onları kapatıyor ve CI'da derlemeden **önce** koşuyor (iki saniye
sürüyorlar; sonda olsalardı bir katalog hatası için on dakika beklerdik).

```bash
python3 Tools/verify-localizations.py
python3 Tools/verify-new-symbols.py --base origin/main
```

**`verify-localizations.py` — KAPI.** Xcode `.xcstrings` dosyalarını derlemede
doğrulamıyor. En pahalısı biçim belirteci uyuşmazlığı: kaynakta `%lld`,
çeviride `%@` kalmışsa `String(format:)` tamsayıyı işaretçi sanır ve uygulama
**yalnızca o dilde** çöker — test ettiğimiz dilde hiç görünmez. Ayrıca eksik
dil, katalogda karşılığı olmayan anahtar ve birden çok sayısal belirteçli
anahtarda düz çoğul varyantı (`%lld/%lld` — çoğul biçimin hangi sayıya göre
seçileceği belirsiz; Xcode yalnız uyarı veriyor) denetleniyor.

Betik iki API'nin gerçek farkını taşıyor ve bu fark tahmin değil, kataloğun
kendisinden okundu: `String(localized:)` literal `%` işaretini olduğu gibi
bırakıyor (`%.1f dk`), SwiftUI'nin `Text("...")` çağrısı ise `%%` olarak
kaçırıyor (`%%%lld`).

**`verify-new-symbols.py` — UYARI.** "Kullanılan ama bildirilmeyen sembol"
tek bir dosyada bile olsa hedefin tamamı derlenmiyor; CI'da tek test koşmuyor
ve hata mesajı çoğu zaman değişikliğin konusuyla ilgisiz bir satırı gösteriyor.
Betik diff'in eklediği `.üye` erişimlerini depodaki bildirimlerle karşılaştırıyor.

Kapı değil uyarı, çünkü değişiklik yeni bir SwiftUI değiştiricisi kullandığında
o da "bildirimsiz" görünüyor; her yeni Apple çağrısında kırmızıya dönen bir kapı
hiç kapı olmamasından kötü olurdu. Sınırı da açık: sembolün depoda **bir yerde**
bildirilmiş olmasına bakıyor, **doğru tipte** bildirilmiş olmasına değil — o
derleyicinin işi.

---

## Yazılanlar ve kanıt düzeyi

Bu tablo eskiden her satıra "Tam" yazıyordu. O kelime "kod yazıldı ve
derleniyor" demekti, "çalıştığı görüldü" değil — ve okuyanı yanıltıyordu.
Sütun artık kanıtın ne olduğunu söylüyor:

- **Testli** — mantığı CI'da birim testiyle koşuyor (simülatör; model, ağ,
  mikrofon yok).
- **Yalnız derleniyor** — CI derliyor ama o kod bugüne kadar bir kez bile
  çalışmadı (sistem servisi, gerçek model ya da cihaz istiyor).
- **Kapalı** — kod ve testi var, ama sunucu / hesap olmadığı için üretimde
  çalışan bir yolu yok.

Hiçbir satır "cihazda görüldü" demiyor, çünkü hiçbiri görülmedi. Satır
başına bilinen kusurlar [DURUM-VE-PLAN.md](DURUM-VE-PLAN.md) içinde.

| Alan | Kanıt |
|---|---|
| Kayıt (AVAudioEngine, 16 kHz mono, `.voiceChat` oturumu, kesinti gözlemcisi) | Yalnız derleniyor; donanım AEC'nin devreye girdiği doğrulanmadı |
| Kesinti kurtarma: sistem kesintisi, rota/format değişimi (kulaklık, Bluetooth), medya servisleri sıfırlanması, disk yazma hatası — motor yeni girişle yeniden kuruluyor, kurulamazsa kayıt nedeni gösterilerek duraklatılıyor | Yalnız derleniyor; bu senaryoların hiçbiri cihazda üretilmedi (simülatör üretmiyor) |
| Kayıt kurtarma: kayıt SIRASINDA ölen oturumun (çökme, jetsam) sesi açılışta WAV başlığı onarılıp `.failed` not olarak kurtarılıyor | Başlık onarımı ve nota bağlama testli; yarım kapanan WAV'ın gerçekte hangi hâlde kaldığı cihazda görülmedi |
| Başarısız notun not detayından yeniden işlenmesi (bulut notunu cihaz içinde deneme seçeneğiyle) | Testli (sahte motor); görünüm yalnız derleniyor, cihazda görülmedi |
| Arama: bütün arşivde başlık + özet + transkript, aksan ve İ/ı duyarsız, depoda dilim dilim | Testli (SwiftData bellek içi + bellek içi depo); büyük arşivde hız ölçülmedi |
| Dalga formu | Dönüşümler testli; canlı görünüm yalnız derleniyor |
| Offline motor: çıkarımsal özetleme (sekiz dilde ipucu tabloları) | Testli |
| Offline motor: WhisperKit ASR, paketlenmiş tokenizer, Türkçe için large-v3-turbo | Yalnız derleniyor; tiny model + paketli tokenizer ile simülatörde gerçek deşifre yapan duman testi yazıldı (elle/haftalık iş), ilk koşusu henüz görülmedi; large-v3-turbo hiç koşmadı |
| Nöral cihaz içi özetleyici (llama.cpp + Qwen3.5-2B Q4_K_M, map-reduce, GBNF) | Boru hattı sahte üreticiyle testli; llama adaptörü için küçük bir GGUF (SmolLM2-135M) ile 512+ jetonluk istem ve üretim gramerini koşturan duman testi yazıldı, ilk koşusu henüz görülmedi; Qwen3.5-2B hiç koşmadı |
| Nöral model indirme akışı (arka plan `URLSession`, 1,28 GB, yalnız Wi-Fi) | Yalnız derleniyor |
| Konuşmacı ayrıştırma (SpeakerKit / Pyannote v4), iki modda da; model kurulumda gerçekten indiriliyor, işleme sırasında ağa çıkılmıyor | Konuşmacı–segment eşleştirme ve kurulum/işleme model kaynağı ayrımı testli; SpeakerKit adaptörü yalnız derleniyor, indirme cihazda hiç koşmadı |
| Online motor (Groq Whisper + Anthropic özetleme, cihaz içi yedek) | Testli (sahte ağ); Kapalı — proxy ve oturum jetonu yok |
| Uzun kayıt yüklemesi (AAC sıkıştırma + bindirmeli parçalama) | Parça planlama ve dikme testli; AAC kodlama ve çok parçalı yükleme hiç koşmadı |
| İki havuzlu kota (cihaz içi / bulut), her havuzda plan + ek (bilet) kovası, aylık yenileme | Testli; Keychain deposu imzasız CI'da koşmuyor; cihazda doğrulanmadı |
| Çevrimdışı tüketimin sunucuyla uzlaştırılması (`QuotaSyncService`) | Testli; Kapalı — proxy ve oturum jetonu yok |
| Ed25519 imzalı dakika biletleri + tekrar kullanım defteri | Testli; Kapalı — `AuraTicketPublicKey` boş |
| Kurumsal anahtar iletimi (sunucuya, cihazda saklanmadan) | Testli; Kapalı — sunucu yok |
| SwiftData depolama, işleme öncesi kalıcılaştırma, yetim ses temizliği | Testli (bellek içi konteyner); diskteki store ile hiç koşmadı |
| Takvim tetikleyicisi + eylemli bildirimler | Anahtar kelime eşleştirici testli; EventKit ve bildirim yolu yalnız derleniyor |
| CallKit görüşme algılama | Yalnız derleniyor |
| Siri / Kısayollar / Action Button (App Intents) | İstek kutusu ve App Group sözleşmesi testli; intent'ler yalnız derleniyor |
| Widget: kilit ekranı kotası + Kontrol Merkezi kaydı | Yalnız derleniyor |
| Paywall ekranı + satın alma sınırı | Katalog ve akış testli; Kapalı — RevenueCat bağlı değil, gerçek satın alma yok |
| Not detayı: bölümler, işaretlenebilir görevler, transkript akordeonu | Özet belgesi ayrıştırma testli; görünüm yalnız derleniyor |
| Model indirme ekranı, ayarlar, onboarding | Yalnız derleniyor |
| Sekiz dilde yerelleştirme (tr, en, zh-Hans, hi, es, fr, ar, bn) | Katalog denetimi CI kapısı; sekiz `.lproj`un pakete girdiği CI'da ölçülüyor |
| Gizlilik manifestleri (uygulama + widget), ikon, asset katalogu | CI iki manifestin `.app` / `.appex` içinde varlığını ve `plutil -lint`ini denetliyor; dalga-1'in son yeşil koşusunda ikisi de pakette ve geçerliydi, eksikliği artık HATA |
| GitHub Actions CI (gerçek `xcodebuild` + test) | Debug + simülatörde derleme ve test (son yeşil: 717 test / 141 suite); Release + gerçek cihaz (arm64) imzasız derleme işi dalga-2'de eklendi, ilk sonucu henüz görülmedi; Xcode 26.3 ve argmax-oss-swift 0.18.0 sabit |

## Kalanlar

Kodla kapatılabilecek kusurların sıralı listesi DURUM-VE-PLAN.md'de
("Çalışma sırası" ve "Doğrulanmış kusurlar"). Aşağıdakiler ise kodla
kapatılamayanlar: bir Mac'e, bir sunucuya, bir hesaba ya da bir ürün kararına
bağlılar.

1. **Uygulamayı bir kez çalıştırmak.** Mac gerekiyor; ekran görüntüsü ve
   cihazda doğrulama henüz yok. CI derlemeyi ve testleri doğruluyor, ama
   gerçek bir modelle tek bir çıkarım yapılmadı (duman iş akışı yazıldı, ilk
   koşusu elle tetiklenmeyi bekliyor; o da simülatörde ve küçük modellerle).
   Bugüne kadarki her yeşil CI koşusu, hiç çalıştırılmamış bir uygulamanın
   yeşili.
2. **Backend proxy.** Bulut modunun tamamı buna bağlı: `AuraCloudProxyBaseURL`
   tanımlı olmadığı için rota `.userProvidedKey`e düşüyor ve bireysel
   kullanıcıda o rotayı besleyen bir yüzey yok — yani bulut işleme, kurumsal
   anahtar yüzeyi, kota senkronu ve dakika bileti dördü birden kapalı. Uç
   noktaların, gövdelerin ve hata sözleşmesinin tamamı koddan çıkarılıp
   [PROXY-SOZLESMESI.md](PROXY-SOZLESMESI.md) içine yazıldı.

   En acil eksik orada §8.1: her proxy isteği bir oturum jetonu istiyor ama
   jetonu alacak akış **iki tarafta da yok**.
3. **RevenueCat bağlantısı.** Paywall ekranı ve akış hazır; geriye
   `SubscriptionProvider` protokolünü uygulayan tek bir sınıf kaldı.
   App Store Connect hesabı ve RevenueCat API anahtarı gerekiyor.
4. **Nöral özetleyicinin cihazda doğrulanması.** Seçili model
   **Qwen3.5-2B, Q4_K_M** (`unsloth/Qwen3.5-2B-GGUF`, 1.280.835.840 bayt ≈
   1,28 GB; arayüz ikili birimle "~1,2 GB" gösteriyor). llama.cpp entegrasyonu,
   map-reduce boru hattı ve indirme akışı (`NeuralModelInstaller`: arka plan
   oturumu, yalnız Wi-Fi) **yazıldı**; hiçbiri gerçek modelle koşmadı. Model
   isteğe bağlı: kurulmazsa özet çıkarımsal özetleyiciden gelir, offline modun
   hazır sayılması bu modele bağlı değil. 6 GB altı bellekli cihazda
   kullanılmıyor. Cihazda cevaplanması gereken üç soru:
   - **Mimari doğrulanmadı.** `Qwen3_5ForConditionalGeneration` bir görsel-dil
     mimarisi; `mmproj` indirilmediği için metin-only çalışıyor ve M-RoPE'un
     bu yüklemede metin konumlarını doğru kurduğu koddan doğrulanmadı
     (`NeuralModelStore.swift` başındaki not). Uzun bağlamda tutarsızlık
     görülürse ilk şüpheli bu.
   - **Model seçimi kesin değil.** Qwen3.5-2B çok dilli testlerde önde, ama
     IFEval'de Qwen3-1.7B'nin gerisinde (61,2 vs 68,2) — katı `K:/D:/A:`
     biçimini tutturmakta en kritik yetenek talimat izleme. Qwen3-1.7B Q4_K_M
     (1,11 GB) alternatif olarak tek satırla dönülebilir durumda. İkisi gerçek
     Türkçe deşifreyle yan yana koşulmadan seçim kesinleşmemeli.
   - **Bellek.** large-v3-turbo + SpeakerKit + 1,28 GB model sırasıyla
     yüklenirken jetsam sınırı ölçülmedi.
5. **Çevrimdışı kalma sınırı (ürün kararı).** Uzlaştırmanın mekanizması yazıldı
   ve testli (`QuotaSyncService`, yukarıda "Bilinçli kararlar"); sunucu
   gelince çalışacak. Karar bekleyen tek şey bir sayı: hiç bağlanmayan bir
   cihaz cihaz içi bakiyesini ne kadar süre kendi başına harcayabilir? Tamamen
   kapatmak "uçakta çalışır" vaadini yok ediyor, tamamen açık bırakmak kotayı
   isteğe bağlı kılıyor (bkz. PROXY-SOZLESMESI.md §5.4). Sayı verilmeden
   istemci tarafı infaz yazılamıyor.
6. **Yayın hazırlığı.** Mağazaya gönderilebilir durumda değil:
   - Release yapılandırması ve llama'nın `ios-arm64` cihaz dilimi için CI'da
     imzasız cihaz derlemesi işi var (dalga-2); imzalı arşiv, yetkiler ve
     cihazda açılış hâlâ geliştirici takımı + Mac istiyor.
   - SPM: kök paket `exactVersion: 0.18.0` ile sabit; geçişli bağımlılıklar
     sabit değil (`Package.resolved` depoda değil — "Bağımlılık sabitleme").
   - Gizlilik politikası ve kullanım koşulları URL'leri, bulut için açık rıza
     adımı ve uygulama içi lisans ekranı yok ("Cihazdan ne çıkıyor" bölümü).
   - App Store Connect gizlilik etiketi ve inceleme notu hesapla girilecek;
     içeriği bu README'de hazır.
   - iPad beyan edilmiş (`TARGETED_DEVICE_FAMILY: "1,2"`) ama düzen iPad'de hiç
     görülmedi; ya doğrulanmalı ya da yalnız iPhone'a indirilmeli.

### App Store için dikkat

Görüşme kaydı özelliği inceleme riski taşıyor: bazı ülkelerde her iki tarafın
rızası zorunlu. `CallObserverService` kaydı kendiliğinden başlatmıyor, yalnızca
kullanıcıya "hoparlörü açarak kaydı başlatabilirsiniz" diyor — bu ayrım
inceleme notunda açıkça anlatılmalı. iOS'un etkin bir hücresel görüşme sırasında
üçüncü taraf uygulamanın kayıt başlatmasına izin verip vermediği ise cihazda
hiç denenmedi; izin vermiyorsa bu bildirim tutulamayan bir söz olur ve özellik
"görüşme bitince not al" biçimine çevrilmeli ya da kaldırılmalı.
