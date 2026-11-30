# AuraVoice Proxy Sözleşmesi

Sunucuyu yazacak kişi için. Buradaki her uç nokta, başlık ve gövde biçimi
**uygulamanın bugün gönderdiği şeyden** çıkarıldı — tasarım önerisi değil,
mevcut istemcinin dayattığı sözleşme. Her maddenin yanında kaynağı yazılı;
şüphe duyduğunda koda bak, bu belgeye değil.

Belgenin sonunda **henüz iki tarafta da olmayan** iki akış var (oturum jetonu
ve bilet dağıtımı). Onlar öneri; gerisi zorunluluk.

---

## 1. Neden proxy var

Sağlayıcı API anahtarını uygulama ikilisine gömmek kırılmış bir tasarım. IPA
herkese açık; anahtar `strings` ile çıkarılıp senin hesabına fatura edilir.
Daha kötüsü: anahtar cihazdayken kullanıcı dakika kotasını tamamen atlayıp
doğrudan sağlayıcıya gidebilir, yani ürünün gelir modeli çöker.

Gerekçenin tamamı `AuraVoice/Core/EngineRouter/OnlineEngine/CloudCredentials.swift`
başında.

**Kurumsal/bireysel ayrımı bir arayüz ayrımıdır, arka planda bir ayrım
değildir.** Uygulama her iki durumda da yalnızca proxy ile konuşur. Kurumsal
müşterinin anahtarı sunucuda, kuruma bağlı saklanır; uygulama yalnızca giriş
yüzeyidir, anahtarın deposu değil.

---

## 2. Bağlanma ve temel kurallar

| | |
|---|---|
| Taban adres | `Info.plist` → `AuraCloudProxyBaseURL` |
| Şema | **Yalnızca `https`**. `http` başlayan adres reddediliyor, rota `.userProvidedKey`e (yalnız geliştirme rotası) düşüyor. |
| Kimlik | Her istekte `Authorization: Bearer <oturum-jetonu>` |
| Zaman aşımı | Sağlayıcı geçişinde **120 sn**, kurumsal uç noktalarda **30 sn**, `POST /v1/quota/sync` **30 sn** |

Taban adres tanımlı değilse `CloudRoute.makeDefault()` `.userProvidedKey`
döner ve uygulama proxy'ye hiç gitmez. **Bugünkü durum bu** — adres
`project.yml` içinde yok, dolayısıyla bulut modu uçtan uca çalışmıyor.
`.userProvidedKey` rotasında anahtarı girecek bir arayüz bilinçli olarak yok;
bu yüzden o rotada bulut modu kullanılamaz (`CloudRequestBuilder.isCloudReady`
`false`).

Kaynak: `CloudCredentialValidator.swift` → `CloudRoute.makeDefault`,
`CloudCredentials.swift` → `CloudRequestBuilder.makeRequest`,
`QuotaSyncService.swift` (senkron zaman aşımı).

### 2.1 Yeniden deneme — sunucunun bilmesi şart

İstemci (`CloudHTTP.perform`) bir isteği **ilk istek dahil en çok 3 kez**
gönderiyor, yani en çok **2 tekrar**. Tekrar iki durumda yapılıyor:

- **Durum kodları:**

  ```
  408, 409, 429, 500, 502, 503, 504, 529
  ```

- **Taşıma hataları:** zaman aşımı, bağlantı kopması ve diğer ağ hataları.
  İstisnalar: "internet yok" (`notConnectedToInternet`) tekrar edilmiyor;
  kullanıcının iptali hiç tekrar edilmiyor ve hata sayılmıyor. **Dikkat:**
  "mobil veri kapalı" (`dataNotAllowed`) kullanıcıya aynı "internet yok"
  metniyle gösteriliyor ama **tekrar ediliyor** (3 deneme).

Tekrarlar arasındaki bekleme: sunucu `retry-after` gönderdiyse o — en çok
**30 sn**; göndermediyse **1 sn**, sonra **2 sn**. `retry-after` yalnızca
**saniye** olarak okunuyor (ondalık olabilir: `1.5`). `0`, HTTP tarih biçimi
(`Wed, 21 Oct …`) ya da okunamayan bir değer yok sayılıyor ve varsayılan
bekleme uygulanıyor — sunucu tarih biçimi göndermemeli.

Kaynak: `CloudHTTP.swift` → `retryableStatusCodes`, `perform`, `backoffSeconds`.

Bunun iki sonucu var ve ikisi de sunucuyu bağlıyor:

1. **Her sağlayıcı geçişi idempotent olmalı.** Tekrar yalnızca hata
   kodlarında değil zaman aşımında da yapılıyor: 25 MB'lık bir yükleme
   sunucuda bitmiş ama yanıt istemciye ulaşmamış olabilir. Aynı ses iki kez
   ölçülürse kullanıcı bir kaydı iki kez ödemiş olur. Tekilleştirme anahtarı
   §2.2'de.
2. **Kota tükenmesi bu kodlardan biriyle bildirilmemeli.** Gerekçesi §7.1'de.

Kurumsal uç noktalarda yeniden deneme **yok** (`maxAttempts: 1`).
`POST /v1/quota/sync` varsayılanı kullanıyor (3 deneme); kümülatif sayaç
sayesinde tekrarı zararsız (§5.3).

### 2.2 İş kimliği başlıkları

Proxy rotasındaki her sağlayıcı geçişi isteği şu üç başlığı taşıyor.
Doğrudan-sağlayıcı (geliştirme) rotasında ve kurumsal uç noktalarda
**gönderilmiyor**.

| Başlık | Değer |
|---|---|
| `X-Aura-Job-Id` | Bir kaydın bir işleme denemesi için üretilen UUID. Aynı kaydın bütün ses parçaları ve özet isteği **aynı** kimliği taşır. Kullanıcı "Tekrar dene" derse yeni kimlik üretilir. |
| `X-Aura-Part` | Ses parçası için `i/n` — 1'den başlar, ör. `2/5`; tek parçalı kayıtta `1/1`. Özet isteği için `summary`. |
| `X-Aura-Attempt` | Aynı isteğin kaçıncı gönderimi: `1`, `2`, `3`. |

Kurallar:

- **Tekilleştirme anahtarı `X-Aura-Job-Id` + `X-Aura-Part`.** Aynı anahtarla
  ikinci kez gelen istek yeniden ölçülmez; mümkünse ilk yanıt yeniden
  döndürülür. `X-Aura-Attempt` yalnızca günlük ve teşhis içindir, anahtarın
  parçası değildir.
- Bu başlıklar sağlayıcıya **iletilmemeli**.
- Ölçüm de bu kimlik üzerinden yapılır (§5.2).

Kaynak: `CloudCredentials.swift` → `CloudJobTag`,
`CloudRequestBuilder.makeRequest`; `OnlineProcessingEngine.process`.

---

## 3. Sağlayıcı geçişi

Sunucunun asıl işi: isteği al, oturum jetonunu doğrula, kimlik başlığını
gerçek sağlayıcı anahtarıyla değiştir (sağlayıcıya göre farklı, aşağıda),
`X-Aura-*` başlıklarını sil, ilet, yanıtı **olduğu gibi** geri ver.

| Sağlayıcı | İstemciden gelen | Sunucunun sağlayıcıya ileteceği |
|---|---|---|
| Groq | `Authorization: Bearer <oturum-jetonu>` | `Authorization: Bearer <Groq anahtarı>` |
| Anthropic | `Authorization: Bearer <oturum-jetonu>`, `anthropic-version: 2023-06-01` | `Authorization` **silinir**, `x-api-key: <Anthropic anahtarı>` eklenir; `anthropic-version` **olduğu gibi** geçer |

Anthropic anahtarı `Authorization`da değil `x-api-key` başlığında bekliyor ve
`anthropic-version` zorunlu. Sürümü istemci gönderiyor çünkü gövdeyi o sürüme
göre kuran istemci; sunucu sürüm başlığını ezmemeli ya da kendisi
uydurmamalı, yoksa gövde ile sürüm iki ayrı yerde yaşayıp sessizce ayrışır.
Kaynak: `CloudRequestBuilder.makeRequest`, `CloudRequestBuilder.anthropicVersion`.

Yol şöyle kuruluyor: `taban + sağlayıcı öneki + istemci yolu`, parçalar
**tek eğik çizgiyle** birleştirilerek. Taban adresin sonundaki `/` ya da kendi
alt yolu sonucu bozmuyor: `https://api.ornek.com/aura/` tabanı
`https://api.ornek.com/aura/v1/proxy/groq/v1/audio/transcriptions` üretir.
Kaynak: `CloudRequestBuilder.url(base:appending:)`.

### 3.1 Deşifre — Groq

```
POST {taban}/v1/proxy/groq/v1/audio/transcriptions
Authorization: Bearer <oturum-jetonu>
Content-Type: multipart/form-data; boundary=AuraVoice-<UUID>
X-Aura-Job-Id: <UUID>
X-Aura-Part: 1/1
X-Aura-Attempt: 1
```

Uzun kayıt 25 MB sınırına sığmazsa istemci önce AAC'ye sıkıştırıyor, o da
yetmezse 1,5 sn bindirmeli parçalara bölüp parçaları **sırayla** gönderiyor
(`AudioUploadPreparer`, `AudioUploadPlanner`). Her parça ayrı bir istek;
ortak `X-Aura-Job-Id` ile bağlı.

Multipart alanları:

| Alan | Değer |
|---|---|
| `model` | `whisper-large-v3` veya `whisper-large-v3-turbo` |
| `response_format` | `verbose_json` (sabit) |
| `language` | ISO dil ipucu — **isteğe bağlı**, yoksa hiç gönderilmiyor |
| `file` | Ses dosyası: sıkıştırılmış ya da parçalanmış kayıt `audio/mp4` (AAC), olduğu gibi sığan kayıt `audio/wav` |

Yanıt, Groq'un `verbose_json` biçimi olduğu gibi bekleniyor:

```json
{ "text": "...", "language": "tr",
  "segments": [ { "start": 0.0, "end": 3.2, "text": "..." } ] }
```

İstemci `segments` alanını zaman eksenli transkript için kullanıyor; düşürme.
`language` alanı Whisper'ın tam dil adı ("turkish") ya da kod ("tr") olabilir;
istemci ikisini de çözüyor. Kaynak: `CloudASRClient.transcribe`, `parse`,
`normalizeLanguage`.

### 3.2 Özetleme — Anthropic

```
POST {taban}/v1/proxy/anthropic/v1/messages
Authorization: Bearer <oturum-jetonu>
anthropic-version: 2023-06-01
Content-Type: application/json
X-Aura-Job-Id: <deşifre parçalarıyla AYNI UUID>
X-Aura-Part: summary
X-Aura-Attempt: 1
```

```json
{ "model": "claude-sonnet-5",
  "max_tokens": 16000,
  "system": "...",
  "messages": [ { "role": "user", "content": "..." } ],
  "thinking": { "type": "adaptive" },
  "output_config": { "effort": "medium" } }
```

`max_tokens` varsayılanı **16000**. `effort`: `low` | `medium` | `high`.
Kullanılan model kimlikleri: `claude-sonnet-5`, `claude-opus-5`,
`claude-haiku-4-5`. Sunucu bir izin listesi tutacaksa bu üçü olmalı.

İstemci `stop_reason == "max_tokens"` durumunu ayrıca ele alıyor; sunucu
yanıtı kırpmamalı.

**Anthropic'in reddi HTTP 200 ile geliyor** — gövde 200 ama `content` boş.
İstemci bunu ayrıca yakalıyor (`cloudRefused`). Sunucu 200'ü olduğu gibi
geçirmeli, kendi hatasına çevirmemeli. Kaynak: `CloudLLMClient.summarize`.

### 3.3 Geçişte sunucunun sorumluluğu

- Gerçek sağlayıcı anahtarını **yalnızca sunucu** bilir.
- İş **bulut havuzundan** ölçülür (§5.2) — istek başına değil, iş başına.
- Yanıt gövdesi değiştirilmez; istemci sağlayıcının biçimini çözüyor.
- Sağlayıcının durum kodu olduğu gibi aktarılır (§7 haritası buna dayanıyor).
  Tek istisna sunucunun kendi kota reddi: 402 (§7.1).

### 3.4 `v1/models` — karşılanması gerekmiyor

`GET {taban}/v1/proxy/{sağlayıcı}/v1/models` istemcide **kurulabilen** bir yol
(`CloudCredentialValidator`), ama uygulamada onu çağıran hiçbir akış yok:
doğrulayıcı yalnızca doğrudan-sağlayıcı geliştirme rotası için duruyor.
Sunucunun bu yolu karşılaması gerekmiyor; karşılamazsa hiçbir şey bozulmaz.

---

## 4. Kurumsal anahtar yönetimi

Bu dört uç nokta **istemcide yazılı ve test edilmiş**; sunucu tarafı eksik.
Kaynak: `EnterpriseCredentials.swift`.

### `GET /v1/org/access`

```json
{ "canManageProviderKeys": true, "organizationName": "Acme A.Ş." }
```

Yetki kaynağı **sunucu**. İstemcide bir bayrakla karar verilseydi ekranı
açmak için uygulamayı kurcalamak yeterdi. Ulaşılamadığında istemci
`unauthorized` varsayıyor — **kapalı tarafa düşüyor**, yani yanıt
veremiyorsan yüzey hiç açılmıyor.

### `POST /v1/org/credentials`

```json
→ { "provider": "anthropic", "key": "sk-ant-..." }
← { "masked": "…4f2a" }
```

- Anahtar **gövdede**, URL'de değil. Günlüğe yazma.
- Yanıtta yalnızca maskeli kuyruk dönüyor; tam anahtar asla geri verilmiyor.
- **Hata metinleri anahtarı yankılamamalı.** İstemci sunucunun hata metnini
  doğrudan kullanıcıya gösteriyor (biçimi §7.2).
- **Geçersiz anahtarı 400 ya da 422 ile bildir, 401/403 ile değil.** İstemci
  401/403'te sunucunun metnini göstermiyor, kendi sabit metnini ("oturumun
  düşmüş olabilir") gösteriyor; "anahtar biçimi geçersiz" gibi bir gerekçe
  ancak 400/422 gövdesinde kullanıcıya ulaşır. 401/403 yalnızca oturum
  jetonu ya da hesap yetkisi sorunları için.
- `provider`: `anthropic` | `groq`.

### `GET /v1/org/credentials`

```json
{ "anthropic": "…4f2a", "groq": "…9b1c" }
```

Kurulu anahtarların maskeli kuyrukları. Kurulu değilse anahtar hiç olmamalı.

### `DELETE /v1/org/credentials/{provider}`

Gövdesiz. 2xx = silindi.

---

## 5. Kota: iki havuz

Kota **iki ayrı havuz** (`QuotaLane`): cihaz içi ve bulut. Gerekçesi
`QuotaManager.swift` başında. Sunucu tarafını bağlayan kısım:

### 5.1 Yetki dağılımı

| | Nerede | Neden orada olmak zorunda |
|---|---|---|
| **İnfaz** | Cihaz (Keychain) | Cihaz içi mod ağsız çalışıyor; sunucuya soracak kimse yok. |
| **Verme** | Sunucu | Cihaz kendine dakika veremez. Bugünkü açık tam olarak bu. |

Bugün uygulama aylık yenilemeyi **cihaz saatinden** yapıyor
(`QuotaManager.renewIfNeeded`). Saati ileri alan kullanıcı erken yenileme
alıyor. Cihazda güvenilir saat kaynağı yok; gerçek savunma imzalı bilet (§6).

### 5.2 Bulut havuzu — sunucu yetkili

Her sağlayıcı geçişi sunucudan geçtiği için bulut dakikasının **tek doğru
sayacı sunucu**. Sunucu her **işte** (`X-Aura-Job-Id`, §2.2):

1. Kullanıcının bulut bakiyesini **işin ilk parçasında** kontrol eder;
   yetmiyorsa 402 döner (§7.1). Kabul edilmiş bir işin sonraki parçaları ve
   özet isteği kota gerekçesiyle **reddedilmemeli** — aksi halde kullanıcı
   yarım kalan bir iş için öder.
2. İşi yapar.
3. **Gerçekleşen** süreyi düşer (istemcinin beyanını değil).

#### Ölçüm birimi iş, istek değil

İstemci bir kaydı **tek seferde** faturalıyor: kaydın süresi, 6 saniyeye
yukarı yuvarlanmış (`ProcessingRouter.billingIncrementSeconds`,
`billableSeconds`). Sunucu aynı sonuca varmak için:

- **İş başına bir kez yuvarlar**, parça başına değil. Parça başına
  yuvarlansaydı n parçalı bir kayıt n kez yukarı yuvarlanır ve iki sayaç her
  uzun kayıtta ayrışırdı.
- **Bindirmeyi saymaz.** Komşu parçalar **1,5 sn** üst üste biniyor
  (`AudioUploadPlanner.overlapSeconds`). Net süre:
  `parça sürelerinin toplamı − (n − 1) × 1,5 sn`.
- **Özet isteğini (`X-Aura-Part: summary`) ölçmez.** Süre bilgisi taşımıyor;
  istemci de onu ayrıca faturalamıyor.
- **Tamamlanmayan işi ölçmez.** Bir iş, `n/n` dahil bütün ses parçaları 2xx
  aldığında tamamlanmış sayılır. Bir parça kalıcı olarak başarısız olursa
  istemci kaydı cihaz içi motorda işleyip **cihaz içi havuzdan** faturalıyor
  (§7). Sunucu aynı işin önceki parçalarını bulut havuzundan da düşerse
  kullanıcı tek kayıt için **iki havuzdan** öder. Sağlayıcıya ödenen o
  parçaların maliyeti sunucuda kalır. Bu bir ürün kararı; değiştirilecekse
  istemcinin yedek faturalaması da birlikte değişmeli
  (`ProcessingRouter.run`).

Bilinen küçük ayrışma: bütün parçalar bittikten **sonra** kullanıcı
"VAZGEÇ" derse sunucu işi ölçer, istemci düşmez. Senkronda bulut havuzu için
geçerli `max(kendi ölçümü, bildirilen)` kuralı (§5.3) bu durumda sunucunun
ölçümünü geçerli kılar.

### 5.3 Cihaz içi havuz — sunucu yalnızca verir

Cihaz içi işleme sunucuya hiç uğramıyor. Sunucu bu havuzu **ölçemez**,
yalnızca verir. Cihaz harcar ve bağlantı geldiğinde raporlar.

İstemci tarafı **yazıldı**: `QuotaSyncService`. Ağ geri geldiği an ve ön plana
her dönüşte tetikleniyor.

#### `POST /v1/quota/sync`

```json
→ { "deviceId": "3F2A9C1E-…",
    "offline": { "consumedSeconds": 4320.0 },
    "online":  { "consumedSeconds": 1800.0 },
    "periodStartMs": 1760000000000 }
```

```json
← { "offline": { "balanceSeconds": 900.0,
                 "acceptedConsumedSeconds": 4320.0,
                 "planMinutes": 20 },
    "online":  { "balanceSeconds": 600.0,
                 "acceptedConsumedSeconds": 1800.0,
                 "planMinutes": 10 },
    "periodStartMs": 1760000000000 }
```

İstekteki `periodStartMs` **isteğe bağlı**: kota cihazda hiç kurulmamışsa ve
dönem başı okunamıyorsa anahtar gövdeden tamamen düşüyor. Sunucu bu alanı
yalnızca çelişki teşhisi için kullanmalı, yokluğunu hata saymamalı.

Sunucu tarafı için referans kurallar (yüksek su seviyesi, `max(kendi,
bildirilen)`, geri giden sayaç) örnekleriyle: [KOTA-TEST-VEKTORLERI.md](KOTA-TEST-VEKTORLERI.md) §2.

**Aynı kaydın ikinci kez faturalanması.** İstemci aynı ses dosyasını en çok
BİR kez faturalıyor (`QuotaManager.deductUsageOnce`, anahtar dosya adı):
başarıyla işlenmiş bir kaydın yeniden işlenmesi kotayı tekrar düşürmüyor.
Bulutta yeniden işlenen böyle bir kayıtta sunucu yeni bir iş kimliği (§2.2)
ölçecek ve `max(kendi, bildirilen)` kuralı yüzünden bulut bakiyesini yine de
düşürecek. Sunucu bunu önlemek isterse ölçümü iş kimliğine değil kayda
bağlamalı; bugün istemci kayıt kimliğini göndermiyor (açık iş).

**Yanıttaki `periodStartMs` YÜRÜRLÜKTEKİ dönemin başı olmalı** — abonelik
çıpası (ilk satın alma tarihi) değil. İstemci gelen değeri yine de bugüne en
yakın ay sınırına normalleştiriyor (`QuotaManager.apply`), çünkü bir aydan eski
bir tarih olduğu gibi yazılsaydı yerel aylık yenileme hemen tetiklenip
sunucunun bakiyesini tam plana çevirirdi. Normalleştirme cihaz saatine
dayandığı için kesin değil; doğru değeri göndermek sunucunun işi.

**`consumedSeconds` KÜMÜLATİF, delta değil.** Cihaz "bugüne kadar toplam şu
kadar harcadım" diyor. Sunucu bakiyeyi `verilen − bildirilen` olarak hesaplıyor
— "verilen" yalnızca PLAN dakikası, bilet dakikası değil; kesin formül
aşağıda ("`balanceSeconds` yalnızca PLAN kovası").

Bu, sözleşmenin en önemli maddesi ve §2.1'in doğrudan sonucu: istemci
408/409/429/5xx kodlarında ve zaman aşımında aynı isteği toplam üç kez
gönderebiliyor. Delta gönderilseydi
aynı harcama birkaç kez düşerdi ya da yanıt kaybolunca hiç düşmezdi. Kümülatif
sayaçta tekrar zararsız — **sunucu gördüğü en yüksek değeri saklamalı**, asla
toplama yapmamalı.

Sayacın geri gitmesi **alacak affı sayılmamalı**: sunucu kendi yüksek su
seviyesini koruyup düşük geleni yok saymalı.

#### `deviceId`: kalıcı kurulum kimliği

`deviceId` **Keychain'de saklanan rastgele bir kurulum kimliği** (UUID). İlk
senkronda üretilip saklanıyor, sonra hep aynısı gidiyor. Donanıma ya da
kullanıcıya bağlı bir bilgi taşımıyor. Kaynak: `QuotaInstallationID.swift`,
`QuotaSyncService.makeDefault`.

Kimlik **sayaçla aynı yerde** duruyor: aynı Keychain servisi
(`com.auravoice.quota`), aynı erişim sınıfı
(`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`). İkisinin ömrü bu yüzden
aynı:

| Olay | Sayaç | `deviceId` |
|---|---|---|
| Uygulama güncellemesi | aynı | aynı |
| Uygulamayı silip yeniden kurma | **aynı** — Keychain öğeleri uygulama silinince kalıyor | **aynı** |
| Cihazı sıfırlama / yedekten **başka** cihaza dönme | sıfırdan başlar — öğeler `…ThisDeviceOnly`, yedekle taşınmıyor | **yeni** |

Bu belgenin önceki sürümü yeniden kurulumun sayacı geri götürdüğünü yazıyordu;
**yanlıştı**. Yeniden kurulum sayaca dokunmuyor. Asıl sorun tersiydi: eskiden
`deviceId` yeniden kurulumda değişebilen `identifierForVendor` idi, yani aynı
ömür boyu sayaç yeni bir `deviceId` altında gelebiliyordu. Kimlik artık sayaçla
birlikte yaşayıp birlikte silindiği için bu durum kalktı.

Sunucu için sonuçları:

- **Yüksek su seviyesini `(hesap, deviceId)` başına tut**, hesabın tüketimini
  cihazların toplamı olarak hesapla. Normal işleyişte aynı sayaç iki
  `deviceId` altında gelmiyor; toplam çift saymıyor.
- **Aynı `deviceId` altında sayacın düşmesi** normal işleyişte olmuyor.
  Gelirse yukarıdaki kural geçerli: yok say, yüksek su seviyesini koru.
- **Yeni `deviceId` sıfırdan başlayan sayaç demek.** Sıfırlanan ya da başka
  cihaza taşınan kurulum yeni kimlikle ve küçük bir sayaçla gelir; bu bir
  alacak affı değil, yeni bir cihazdır.
- Kimlik okunamıyorsa (cihaz ilk kilit açılışından önce, Keychain arızası) ya
  da saklanamıyorsa istemci **isteği hiç göndermiyor**; geçici bir kimlikle
  gitmiyor. Sayaç kümülatif olduğu için bir sonraki denemede kayıpsız gidiyor.
  `"unknown-device"` gibi bir yer tutucu senkronda artık **gönderilmiyor**.
- **Geçiş yok.** İstemci bugüne kadar hiçbir senkron göndermedi (proxy adresi
  tanımlı değil, §2), dolayısıyla `identifierForVendor` ile kaydedilmiş bir
  sunucu durumu yok.
- `deviceId` **bilet `subject`'i değil** (§6). Bilet konusu bugün hâlâ
  `identifierForVendor` (`DeviceSubject.current()`); sunucu ikisinin eşit
  olduğunu varsaymamalı.

**`acceptedConsumedSeconds`** sunucunun aldığını onayladığı değer. Cihaz bunu
"bildirildi" işareti olarak saklıyor; aradaki fark bir sonraki senkronda
tekrar gidiyor. Sunucu **gönderilenden büyük bir değer dönmemeli** — istemci
büyük geleni kırpıyor (`QuotaManager.apply`), çünkü onaylanmamış tüketimin
kaydımızdan silinmesi alacağı kaybetmek olurdu.

#### `balanceSeconds` yalnızca PLAN kovası — bilet dakikası ayrı

Cihazda her havuzun **iki kovası** var (`QuotaManager.swift` başı):

| Kova | Ne | Kim değiştiriyor |
|---|---|---|
| **Plan** | Aylık plan dakikası | Dönem sınırında plan değerine **eşitleniyor** (birikmiyor, `renewIfNeeded`); plan değişince iki plan arasındaki fark kadar oynuyor (`setPlan`); senkronda sunucunun `balanceSeconds` değeri yazılıyor (`apply`); harcandıkça azalıyor |
| **Ek** | İmzalı biletle gelen dakika (§6, `addMinutes`) | **Yalnızca harcandıkça azalıyor.** Senkron, yenileme ve plan değişimi ona dokunmuyor |

Bundan sunucuyu bağlayan üç kural çıkıyor:

1. **Yanıttaki `balanceSeconds` yalnızca plan kovasının bakiyesi.** İstemci
   onu plan kovasına yazıyor; ek kovayı olduğu gibi bırakıyor. Kullanıcının
   gördüğü toplam `plan + ek`.
2. **Senkron isteğinde bilet yok** — ne bilet kimlikleri ne bilet dakikası
   toplamı. Sunucu, düzenlediği biletlerin dakikasını `balanceSeconds`'ı
   hesaplarken **"verilen" toplamına katmamalı.** Katarsa bilet dakikası iki
   kez sayılır: bir kez cihazın ek kovasında, bir kez de plan kovasına yazılan
   bakiyenin içinde. Bilet bozdurulmuş mu, sunucu bunu senkrondan öğrenemez
   (bozdurma tamamen cihazda, §6).
3. **Sayaç bilet dakikasıyla ödenen tüketimi de içeriyor.** Düşüm önce plan
   kovasından, o bitince ek kovadan yapılıyor; `consumedSeconds` ise hangi
   kovadan ödendiğine bakmadan **toplam** süre kadar ilerliyor
   (`QuotaManager.deductUsage`). Bu yüzden plan bakiyesi dönem içi tüketimden
   **sıfırın altına inmeden** hesaplanmalı ve eksi kalan kısım **borç olarak
   taşınmamalı** — ne sonraki döneme ne de başka bir yere. Bir dönemde plan
   dakikasını aşan tüketimi zaten bilet ödedi.

   ```
   dönemİçiTüketim = bildirilenSayaç − dönemBaşındakiSayaç
   balanceSeconds  = max(0, planDakikası × 60 − dönemİçiTüketim)
   ```

   Örnek: plan 20 dk, bozdurulmuş bilet 45 dk. Kullanıcı dönemde 50 dk
   harcıyor; cihaz 20'sini plandan, 30'unu biletten düşüyor, sayaç 3000 sn
   ilerliyor. Sunucu `max(0, 1200 − 3000) = 0` dönmeli; cihazın ek kovasında
   15 dk kalıyor. Sunucu −1800 sn'yi borç olarak taşısaydı kullanıcının
   sonraki ayın plan dakikası, biletle zaten ödenmiş tüketim yüzünden
   eksilirdi.

   Bilinen belirsizlik: sayaç zaman damgası taşımıyor. Dönem sınırından
   **önce** çevrimdışı harcanıp sınırdan **sonra** bildirilen tüketim,
   sunucuda yeni dönemin tüketimi gibi görünür; cihaz ise onu eski dönemin
   plan kovasından düşmüştü. Kapatmak istemcide sınır anındaki sayacı da
   göndermeyi gerektirir; bugün yapılmıyor.

#### İki havuzun sayacı farklı güvenilirlikte

| Havuz | Sunucunun kaynağı | Kural |
|---|---|---|
| `online` | **Kendi ölçümü** — her istek sunucudan geçiyor | `max(kendi ölçümü, bildirilen)` |
| `offline` | **Yalnızca cihazın bildirimi** — başka kaynak yok | Bildirilen (kendi yüksek su seviyesiyle) |

Bulut havuzunda cihazın bildirimine güvenmek gereksiz ve riskli: sunucu zaten
her isteği görüyor. `max` alınması, eksik bildiren bir istemciye karşı savunma.

#### Yanıt yoldayken yapılan harcama

Cihaz sayacı istekten ÖNCE okuyor. Yanıt dönene kadar kullanıcı kayıt yapmış
olabilir ve o tüketim sunucunun hesabına dahil değil. İstemci bunu şöyle
uzlaştırıyor:

```
yeniBakiye = sunucununBakiyesi − (şimdikiSayaç − acceptedConsumedSeconds)
```

Sunucunun bu konuda yapması gereken bir şey yok; bilmesi yeterli.

### 5.4 Karar bekleyen tek şey

Bir cihaz ne kadar süre çevrimdışı kalabilir?

Hiç bağlanmayan bir cihaz cihaz içi bakiyesini sonsuza kadar kendi başına
harcar ve sunucu bunu hiç görmez. Tamamen kapatmak offline modun vaadini
("uçakta çalışır") yok eder; tamamen açık bırakmak kotayı isteğe bağlı kılar.

Yaygın orta yol: raporlanmamış kullanım bir eşiği geçerse ya da cihaz N gündür
senkron olmadıysa uygulama yeni **işlemeyi** durdurup "bir kez bağlan" der.
Kayıt yine alınır, yalnızca işleme bekler.

**Bu bir ürün kararı ve henüz verilmedi.** Sunucu sözleşmesine yazılmadan önce
bir sayı gerekiyor (örn. 7 gün ya da 60 dakika raporlanmamış kullanım).

---

## 6. İmzalı dakika bileti

Sunucunun dakikayı **kanıtlayarak** vermesinin yolu. Özel anahtar sunucuda
kalır, cihaza hiç inmez; uygulamada yalnızca doğrulayan açık anahtar var
(`Info.plist` → `AuraTicketPublicKey`, base64, 32 bayt Ed25519 açık anahtarı).

**Bugün boş.** Boş olduğu sürece `TicketVerifier.makeDefault()` `nil` dönüyor
ve bilet özelliği tamamen kapalı.

### Kanonik imza gövdesi

Sunucu imzalayıcısını sınamak için sabit bir TEST anahtarıyla üretilmiş
vektörler: [KOTA-TEST-VEKTORLERI.md](KOTA-TEST-VEKTORLERI.md) §1 ve
`Tools/ticket-vectors/vectors.json`. CI, Swift testine gömülü kopyanın bu
dosyayla aynı olduğunu her koşuda doğruluyor.

Alanlar `|` ile birleşir, UTF-8 kodlanır, Ed25519 ile imzalanır:

```
aura.ticket.v2|<id>|<subject>|<plan>|<lane>|<milliminutes>|<issuedAtMs>|<expiresAtMs>
```

| Alan | Anlam |
|---|---|
| `id` | Tekil kimlik (nonce). Tekrar kullanımı defter engelliyor. |
| `subject` | Biletin geçerli olduğu cihaz/hesap. `*` = her cihaz (**yalnızca geliştirme**). Cihaz tarafında bugün `identifierForVendor` (`DeviceSubject.current()`) — senkronun `deviceId`'siyle (§5.3) **aynı değer değil**. |
| `plan` | Plan etiketi — kayıt ve destek için, doğrulamada rol oynamaz. |
| `lane` | `offline` \| `online` — dakikanın yazılacağı havuz |
| `milliminutes` | `Int64((dakika * 1000).rounded())` |
| `issuedAtMs` / `expiresAtMs` | epoch'tan beri milisaniye, tamsayı |

Her sayısal alan tamsayıya indirgendi: ondalık ayraç ve tarih biçimi tartışması
olmasın, yerel ayarlar imzayı bozamasın.

`lane` **v2 ile geldi ve sürüm bilerek yükseltildi**: alanı sessizce eklemek,
eski bir sunucunun ürettiği biletin yeni bir anlamla doğrulanması demekti.
Sürüm dizgesi imzalanan gövdenin parçası olduğu için v1 bilet artık geçmez.

### Aktarım biçimi

```json
{ "ticket": { "id": "...", "subject": "...", "plan": "pro",
              "lane": "online", "minutes": 45,
              "issuedAtMs": 1760000000000, "expiresAtMs": 1760003600000 },
  "signature": "<base64, 64 bayt>" }
```

`lane` alanının **varsayılanı yok**: eksikse bilet bozuk sayılıyor. Sunucunun
söylemediği bir havuzu uydurmak, yarı zamanlı yanlış olurdu.

### Bilet dakikası nereye gidiyor

Bozdurulan biletin dakikası `lane` havuzunun **ek kovasına** yazılıyor
(`QuotaManager.addMinutes`), plan kovasına değil. Aylık yenileme, plan
değişimi ve senkron ek kovaya dokunmuyor; dakika yalnızca harcandıkça
azalıyor. Senkron isteği bilet bilgisi taşımıyor; sunucu bilet dakikasını
`balanceSeconds` hesabına katmamalı (§5.3).

### İstemci tarafındaki savunmalar

- **Tekrar kullanım**: bozdurulan bilet kimlikleri deftere yazılıyor.
- **Saat geri alma**: defterde "en ileri görülen zaman" tutuluyor ve bu değer
  **yalnızca imzalı `issuedAt`** ile ilerliyor. Cihaz saatiyle ilerleseydi,
  saatini 2030'a alan kullanıcı uygulamasını kalıcı olarak kilitlerdi.

Kaynak: `MinuteTicket.swift`, `SecureTicketStore.swift`.

---

## 7. Hata sözleşmesi

İstemcinin durum kodlarını nasıl yorumladığı (`CloudHTTP.mapError`) ve **her
yorumun sonucu**:

"Yeniden dener: evet" her satırda aynı anlama geliyor: **ilk istek dahil
toplam 3 deneme** (2 tekrar), bekleme §2.1'deki gibi.

| Kod / durum | İstemci hatası | Kullanıcının gördüğü metin | Yeniden dener | Cihaz içi motora düşer |
|---|---|---|---|---|
| 401, 403 | `cloudAuthenticationFailed` | istemcinin sabit metni | hayır | **hayır** |
| 402 | `cloudQuotaExhausted` | istemcinin sabit metni | **hayır** | **hayır** (§7.1) |
| 408, 409 | `engineFailure` | sunucunun metni (§7.2) | evet | evet |
| 413 | `engineFailure` ("istek çok büyük") | istemcinin sabit metni | hayır | evet |
| 429 | `cloudRateLimited` | istemcinin sabit metni | evet | evet |
| 5xx (529 dahil) | `engineFailure` | istemcinin sabit metni | evet (500, 502, 503, 504, 529) | evet |
| diğer 4xx | `engineFailure` | sunucunun metni (§7.2) | hayır | evet |
| zaman aşımı, bağlantı kopması | `engineFailure` / `networkUnavailable` | istemcinin sabit metni | evet | evet |
| internet yok (`notConnectedToInternet`) | `networkUnavailable` | istemcinin sabit metni | hayır | evet |
| mobil veri kapalı (`dataNotAllowed`) | `networkUnavailable` | istemcinin sabit metni ("internet yok") | **evet** | evet |

Kaynak: `CloudHTTP.mapError`, `CloudHTTP.perform`,
`ProcessingRouter.isRecoverableCloudFailure`.

"Cihaz içi motora düşer" sütunu kritik: düşen istek cihaz içi motorda
işleniyor ve **cihaz içi havuzdan** faturalanıyor. Düşmek için ayrıca cihaz
içi modelin kurulu ve cihaz içi bakiyenin yeterli olması gerekiyor; değilse
bulut hatası olduğu gibi kullanıcıya çıkıyor. Düşülen kaydın özetine kalıcı
bir not yazılıyor: "Bulut işleme tamamlanamadı, bu özet cihaz içinde
üretildi. Ses buluta gönderilmiş olabilir." — ses, hata gelmeden önce
sağlayıcıya ulaşmış olabileceği için.

**Özet aşaması ayrı.** Deşifre başarıyla alındıktan sonra özet isteği hata
verirse kayıt cihaz içi motora düşmüyor: deşifre korunuyor, özet cihaz içi
çıkarımsal özetleyiciyle üretiliyor, özete görünür bir not ekleniyor ve kayıt
**bulut havuzundan** faturalanıyor (pahalı iş, deşifre, bulutta yapıldı).
Kaynak: `OnlineProcessingEngine.process`.

### 7.1 Kota tükenmesi: 402

Sunucu "bulut dakikan bitti" demek için 429 ya da 5xx kullansaydı şu olurdu:

1. İstemci iki kez daha dener — sunucu iki kez daha reddeder.
2. Sonra sessizce cihaz içi motora düşer.
3. Ve kaydı **cihaz içi havuzdan** faturalar.

Kullanıcı bulut dakikasının bittiğini hiç öğrenmez, cihaz içi dakikası da
sebepsiz erirdi. Bu yüzden kota tükenmesi **402 Payment Required** ile
bildirilir; başka hiçbir durum 402 dönmemeli.

İstemci tarafı **yazıldı**: 402 → `AuraError.cloudQuotaExhausted`. Yeniden
denenmiyor (`retryableStatusCodes` dışında) ve `isRecoverableCloudFailure`
içinde **yedeklenemez** — `insufficientQuota` ile aynı gerekçe. Kullanıcı
"Bulut dakikan bitti. Offline mod bu kotadan bağımsız çalışır." görüyor.

402 yalnızca işin ilk parçasında beklenir (§5.2). Özet isteğinde gelirse
deşifre zaten alınmış olduğundan istemci yukarıdaki "özet aşaması" kuralını
uygular; sunucu bunu yapmamalı.

### 7.2 Hata gövdesi

Kanonik biçim — sağlayıcıların (Anthropic, Groq) biçimiyle aynı, böylece tek
çözücü hepsini okuyor:

```json
{ "error": { "message": "Anahtar biçimi geçersiz.", "code": "invalid_key" } }
```

İstemci (`CloudHTTP.extractMessage`) `{"error":"…"}` (düz dizge) ve
`{"message":"…"}` biçimlerini de okuyor, ama sunucunun üretmesi gereken
yukarıdaki. `code` makine içindir; istemci bugün onu okumuyor.

Sunucunun metni kullanıcıya **yalnızca** tablodaki "sunucunun metni"
satırlarında (408, 409 ve diğer 4xx) ulaşıyor. 401/403/402/413/429/5xx'te
istemci kendi sabit metnini gösteriyor; o kodlarda gerekçe yazmak işe yaramaz.

İki kural:

- Sağlayıcı anahtarını, oturum jetonunu ya da kurumsal anahtarı **yankılama**.
- Metin son kullanıcıya gösterilebilir olmalı; yığın izi gönderme.

---

## 8. Eksik iki akış

Bunlar **istemcide de yok**. Sunucuyla birlikte tasarlanmaları gerekiyor.

### 8.1 Oturum jetonu — en acil eksik

Her proxy isteği `Authorization: Bearer <oturum-jetonu>` istiyor, ama:

```
grep -rn "setSessionToken" AuraVoice/
```

yalnızca **tanımları** buluyor, tek bir **çağrı yeri** yok. Yani jetonu
depolayacak yüzey var, jetonu alacak akış yok. Proxy adresi bugün
tanımlansaydı bile her istek `cloudCredentialsMissing` ile düşerdi.

Önerilen en küçük akış:

```
POST /v1/session
→ { "appUserId": "<RevenueCat App User ID>", "deviceId": "<cihaz kimliği>" }
← { "token": "...", "expiresAtMs": 1760003600000 }
```

Karara bağlanması gerekenler: jeton ömrü, yenileme (401 alınca sessiz yenileme
mi, kullanıcıya mı sorulacak), ve cihaz kimliği. Senkron artık Keychain'de
saklanan kalıcı kurulum kimliğini gönderiyor (`QuotaInstallationID`, §5.3);
jeton akışı da `identifierForVendor` yerine **aynı** kimliği kullanmalı ki
sunucu jetonu ve sayacı aynı cihaza bağlayabilsin.

### 8.2 Bilet dağıtımı

Bugün bilet **elle yapıştırılıyor** (`TicketRedemptionView`, JSON metni).
Bu, geliştirme ve destek için yeterli ama ürün akışı değil.

```
GET /v1/minutes/tickets
← { "tickets": [ { "ticket": {...}, "signature": "..." } ] }
```

Sunucu, cihazın henüz bozdurmadığı biletleri döner; istemci `SecureTicketStore`
üzerinden bozdurur (defter tekrar kullanımı zaten engelliyor, sunucunun aynı
bileti tekrar döndürmesi zararsız).

---

## 9. Sırayla yapılacaklar

1. **Oturum jetonu** (§8.1) — bu olmadan hiçbir proxy isteği çalışmıyor.
2. **Sağlayıcı geçişi** (§3) — bulut modunu ayağa kaldıran asıl iş.
3. **Kota muhasebesi** (§5) — bulut havuzu sunucuda. `POST /v1/quota/sync`
   istemci tarafında hazır ve testli; sunucu tarafı eksik. §5.4'teki sayıya
   da karar verilmeli.
4. **Bilet imzalama** (§6) — `AuraTicketPublicKey`'i doldur, cihaz içi havuzu
   verebilir hale gel.
5. **Kurumsal uç noktalar** (§4) — istemci hazır, yalnız sunucu eksik.
6. **Bilet dağıtımı** (§8.2) — elle yapıştırmayı akışa çevir.

---

## 10. İstemci tarafında kalan işler

Sunucu geldiğinde uygulamada şunlar gerekiyor:

- `project.yml` → `Info.plist` içine `AuraCloudProxyBaseURL` eklenmesi.
- `AuraTicketPublicKey`'in doldurulması.
- Oturum jetonu akışının yazılması (§8.1) — **bugün hiç yok**.
- ~~Senkron için Keychain'de saklanan kalıcı kurulum kimliği (§5.3)~~ —
  **yazıldı** (`QuotaInstallationID`; sayaçla aynı Keychain servisi).
- ~~`cloudQuotaExhausted` hatasının eklenmesi ve yedeklenemez sayılması
  (§7.1)~~ — **yazıldı** (402).
- ~~İş kimliği başlıkları (§2.2)~~ — **yazıldı**.
- ~~Çevrimdışı kullanımın raporlanması (§5.3)~~ — **yazıldı** (`QuotaSyncService`).
  Proxy adresi tanımlanana kadar servis `nil` kalıyor ve tüketim sayacı
  birikiyor; sunucu geldiğinde tek senkronla geçmiş tüketim de bildiriliyor.
