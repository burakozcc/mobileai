# Kota Test Vektörleri

Sunucuyu yazacak kişi için iki şey: imzalı dakika biletinin **çapraz dil test
vektörleri** ve `POST /v1/quota/sync` için **referans kurallar**, örnekleriyle.
Sözleşmenin kendisi `PROXY-SOZLESMESI.md` (§5.3, §6); bu belge onu
değiştirmiyor, sınanabilir hale getiriyor.

Neden şimdi: sunucu yok ve bilet ile senkron yolları üretimde kapalı. Kanonik
gövdede tek bir bayt farkı ya da senkronda toplama yapan bir sunucu, ancak
gerçek kullanıcıların dakikası kaybolunca fark edilirdi. Bu vektörler o hatayı
sunucunun ilk birim testinde yakalatmak için.

---

## 1. Bilet vektörleri

> **UYARI — TEST ANAHTARI.** Aşağıdaki anahtar çifti herkese açık bir metinden
> türetildi; gizliliği yok, olması da istenmiyor. Üretimde (`AuraTicketPublicKey`,
> sunucunun imza anahtarı) **asla** kullanılmamalı.

### Dosyalar

| Dosya | Ne |
|---|---|
| `Tools/ticket-vectors/vectors.json` | Vektörlerin kendisi. Sunucu testi bunu okumalı. |
| `Tools/ticket-vectors/generate.py` | Üretici. Saf Python RFC 8032 Ed25519, bağımlılık yok. `cryptography` kuruluysa her imzayı onunla da çapraz doğruluyor (bayt bayt). Kendi doğruluğunu RFC 8032 §7.1 TEST 1 ile sınıyor. |
| `Tools/ticket-vectors/check-embedded.py` | Swift testine gömülü kopyanın `vectors.json` ile **birebir** aynı olduğunu ve `vectors.json`un üreticinin çıktısı olduğunu denetliyor. |
| `AuraVoiceTests/KotaBiletVektorTests.swift` | Aynı JSON'u gömülü dizgi olarak okuyup `TicketVerifier` ile doğruluyor. |

**Neden iki kopya:** simülatörde koşan test paketi depo dizinini göremiyor ve
JSON'u pakete kaynak olarak eklemek proje yapılandırmasını değiştirmek demekti.
JSON bu yüzden test dosyasına ham dizgi olarak da gömüldü. İki kopyanın
ayrışmasını `check-embedded.py` yakalıyor (CI'a bağlanması gerekiyor; bkz. §4).

**Vektör eklemek:** `generate.py`'yi düzenle → `python3 Tools/ticket-vectors/generate.py`
→ çıkan `vectors.json`u test dosyasının sonundaki `#"""` … `"""#` arasına olduğu
gibi yapıştır → testteki elle yazılı ad listesini ve beklentileri güncelle →
`python3 Tools/ticket-vectors/check-embedded.py`.

### Test anahtarı

| Alan | Değer |
|---|---|
| Tohum metni | `AuraVoice aura.ticket.v2 TEST VECTOR KEY - NOT FOR PRODUCTION` |
| Tohum | `SHA-256(UTF-8(tohum metni))` = 32 baytlık Ed25519 gizli anahtarı (RFC 8032) |
| Tohum (base64) | `4BmmmJy4hyJrIesL91uQWD8F5BijISuFwvUmbRlYs0Q=` |
| Açık anahtar (base64) | `c0rVIglaKv/5hgTfdgccIVQai6fIeLgn+Cuq1Gd/QOI=` |

Swift tarafında aynı tohum `Curve25519.Signing.PrivateKey(rawRepresentation:)`
ile `TicketSigner`a veriliyor ve aynı açık anahtarı ürettiği test ediliyor.

### Kanonik gövde (hatırlatma)

```
aura.ticket.v2|<id>|<subject>|<plan>|<lane>|<milliminutes>|<issuedAtMs>|<expiresAtMs>
```

`milliminutes = Int64((dakika × 1000).rounded())` — Swift'in `rounded()`ı .5'i
**sıfırdan uzağa** yuvarlıyor. Python'un `round()`u bankacı yuvarlaması
yapıyor (2,5 → 2); sunucu bunu kullanmamalı. Üretici `floor(|x| + 0,5)`
kullanıyor.

### Vektörler

Hepsinde: `issuedAtMs = 1767225600000` (2026-01-01T00:00:00Z), doğrulayan cihaz
`test-device-A`, doğrulama anı `1768435200000` (2026-01-15T00:00:00Z).

| Ad | Bilet | Kanonik gövde | Beklenen |
|---|---|---|---|
| `gecerli` | test-device-A, offline, 45 dk, bitiş 2026-02-01 | `aura.ticket.v2\|vec-0001\|test-device-A\|pro\|offline\|45000\|1767225600000\|1769904000000` | **geçerli** (45 dk → cihaz içi ek kova) |
| `gecerli-joker-kesirli` | `*`, online, 12,5 dk, plan `dev` | `aura.ticket.v2\|vec-0002\|*\|dev\|online\|12500\|1767225600000\|1769904000000` | **geçerli** — `*` yalnızca geliştirme |
| `suresi-dolmus` | test-device-A, offline, 30 dk, bitiş 2026-01-08 | `aura.ticket.v2\|vec-0003\|test-device-A\|pro\|offline\|30000\|1767225600000\|1767830400000` | **süresi dolmuş** (`expired(at: 2026-01-08)`) |
| `yanlis-cihaz` | **test-device-B**, offline, 45 dk | `aura.ticket.v2\|vec-0004\|test-device-B\|pro\|offline\|45000\|1767225600000\|1769904000000` | **yanlış cihaz** |
| `kurcalanmis-lane` | imzalanan: `online`; metindeki: `offline` | metindeki: `…\|pro\|offline\|30000\|…`, imzalanan: `…\|pro\|online\|30000\|…` | **imza geçersiz** |

Son vektör `lane` alanının imzalı gövdenin parçası olmasının nedenini
gösteriyor: cihaz, sunucunun verdiği bulut dakikasını cihaz içi havuza
taşıyamaz.

### Doğrulama sırası (`TicketVerifier.verify`)

Sonucun hangi hataya düştüğü bu sıraya bağlı; sunucu tarafında bir doğrulayıcı
yazılırsa aynı sırayı izlemeli ki vektörler aynı sonucu versin.

1. İmza base64 ve tam 64 bayt değilse → `malformed`
2. İmza kanonik gövdeyi doğrulamıyorsa → `invalidSignature`
3. Dakika sonlu ve > 0 değilse → `nonPositiveMinutes`
4. `subject` ne doğrulayan cihaz ne `*` ise → `wrongDevice`
5. `expiresAt <= issuedAt` → `malformed`
6. `expiresAt <= now` → `expired(at: expiresAt)`

İçerik denetimleri imzadan **sonra**: imzasız veriye bakıp karar vermek
doğrulamanın anlamını ortadan kaldırırdı.

### Sunucu testi ne yapmalı

- Tohumdan anahtarı kurup her vektörün `ticket` alanından **kanonik gövdeyi
  kendisi üretmeli** ve `canonicalPayload` ile bayt bayt karşılaştırmalı.
- Geçerli vektörlerde **imzayı kendisi üretip** `signature` ile karşılaştırmalı.
  RFC 8032 Ed25519 belirlenimci: aynı anahtar ve aynı gövde her dilde aynı 64
  baytı verir. (Apple CryptoKit kendi imzalarına rastgelelik katabiliyor; onun
  imzası farklı baytlar olabilir ama bu açık anahtarla doğrulanır — Swift testi
  `cryptoKitSignatureVerifiesWithFileKey` tam bunu sınıyor.)
- Aktarım biçimi (`{"ticket": {...}, "signature": "..."}`) JSON'daki
  `signedTicket` ile aynı; uygulama onu `SignedTicket.decode` ile okuyor.

---

## 2. `POST /v1/quota/sync` referans kuralları

İstek ve yanıt biçimi `PROXY-SOZLESMESI.md` §5.3'te. İstemci tarafı
`QuotaSyncService` + `QuotaManager.apply`. Aşağıdaki kurallar sunucunun
**her havuz için ayrı ayrı** uygulaması gerekenler.

### Tutulacak durum

`(hesap, deviceId, havuz)` başına:

| Alan | Anlam |
|---|---|
| `hw` | Bu cihazdan bu havuz için görülen **en yüksek** `consumedSeconds` (yüksek su seviyesi) |
| `donemBasi` | Yürürlükteki dönem başladığında bu cihazın `hw` değeri. Dönem sınırında `hw`'den kopyalanır. Dönem ortasında ilk kez görülen cihaz için `0`. |

Hesap başına: plan dakikaları, yürürlükteki dönem başı, bulut havuzu için
sunucunun **kendi ölçtüğü** dönem içi süre (§5.2).

### Kurallar

**K1 — Kümülatif, toplama yok.** `consumedSeconds` "bugüne kadar toplam".
Sunucu `hw = max(hw, gelen)` yapar; asla `hw += gelen` yapmaz. Aynı istek üç
kez gelebilir (`CloudHTTP` 408/409/429/5xx ve zaman aşımında tekrar ediyor).

**K2 — Yüksek su seviyesi geri gitmez.** `gelen < hw` ise `hw` değişmez. Bu bir
alacak affı değil: sıra dışı gelen eski bir istek (zaman aşımına uğrayıp yeni
istekten sonra varan tekrar) en olası sebep.

**K3 — `acceptedConsumedSeconds ≤ gönderilen`.** Normalde gönderilen değerin
kendisi. Sunucu daha azını kabul edebilir (kısmi kabul); istemci aradaki farkı
"bildirilmemiş" sayıp bir sonraki senkronda tekrar gönderir. Gönderilenden
**büyük** değer dönmemeli — istemci zaten kırpıyor (`QuotaManager.apply`),
ama kırpılmasaydı hiç bildirilmemiş tüketim "bildirildi" sayılıp kaybolurdu.

**K4 — Önce kalıcı yaz, sonra onayla.** `hw` kalıcı depoya yazılmadan
`acceptedConsumedSeconds` dönmemeli. İstemci onaylanan değeri "bildirildi"
diye işaretleyip bir daha göndermiyor; yazılmamış bir onay, o tüketimin
sonsuza kadar kaybı demek. Aynı cihazdan eşzamanlı iki istek için güncelleme
atomik olmalı (ör. `UPDATE … SET hw = GREATEST(hw, :gelen)`).

**K5 — Bulut havuzunda `max(kendi ölçümü, bildirilen)`.** Bulut işinin her
parçası sunucudan geçiyor; sunucunun ölçümü birincil kaynak. Cihaz içi havuzda
başka kaynak yok, yalnızca bildirilen (K1–K2 ile).

**K6 — Bakiye yalnızca PLAN kovası, borç taşınmaz, bilet dakikası katılmaz.**

```
digerleri   = Σ (hw_d − donemBasi_d)                    d ≠ istek atan cihaz
buCihaz     = max(0, accepted − donemBasi_bu)
dönemİçi    = digerleri + buCihaz                       (cihaz içi havuz)
dönemİçi    = max(sunucununÖlçümü, digerleri + buCihaz) (bulut havuzu)
balance     = max(0, planDakikası × 60 − dönemİçi)
```

**K7 — Bakiye `accepted` ile TUTARLI hesaplanmalı.** Yanıttaki `balanceSeconds`,
istek atan cihazın tüketimi **tam olarak `acceptedConsumedSeconds` kadarmış**
gibi hesaplanmalı (K6'daki `buCihaz` bu yüzden `hw` değil `accepted` ile).
İstemci `yeniBakiye = balance − (şimdikiSayaç − accepted)` uyguluyor; bakiye
`hw` ile hesaplanıp `accepted` daha küçük dönerse fark iki kez düşülür. `hw`
yine de saklanır ve diğer cihazların yanıtında kullanılır.

**K8 — `periodStartMs` yürürlükteki dönemin başı**, abonelik çıpası değil.
İstemci bugüne en yakın sınıra normalleştiriyor ama bu cihaz saatine dayanıyor.

**K9 — Yeni `deviceId` sıfırdan başlayan bir sayaç.** Cihaz sıfırlama ya da
yedekten başka cihaza dönüş yeni kimlikle ve küçük sayaçla gelir. Eski
satır kalır; yeni satırın `donemBasi`'ı `0`. Uygulamayı silip yeniden kurmak
kimliği **değiştirmez** (Keychain'de, `QuotaInstallationID`).

**K10 — Geçersiz girdi.** Negatif, `NaN`, sonsuz ya da sayı olmayan
`consumedSeconds` → 400. Bu kod tekrar edilmiyor (§2.1), istemci sayacı
bekletiyor.

### Örnekler

Hepsinde cihaz içi plan 20 dk (1200 sn), bulut planı 10 dk (600 sn). Cihaz
`D1`'in dönem başındaki sayacı cihaz içi 3000, bulut 0.

**Ö1 — Tekrar edilen istek (K1).** D1 `offline.consumedSeconds = 3600`
gönderiyor, yanıt zaman aşımına uğruyor, istemci aynı isteği iki kez daha
gönderiyor.

| Gelen | `hw` | dönem içi | `balanceSeconds` | `accepted` |
|---|---|---|---|---|
| 3600 | 3600 | 600 | 600 | 3600 |
| 3600 (tekrar) | 3600 | 600 | 600 | 3600 |
| 3600 (tekrar) | 3600 | 600 | 600 | 3600 |

Yanlış uygulama (her isteğin artışını toplamak): dönem içi 3 × 600 = 1800 sn
sayılır, bakiye `max(0, 1200 − 1800)` = 0 olur ve kullanıcı kalan 600 sn'sini
hiç harcamadan kaybeder.

**Ö2 — Geri giden sayaç (K2, K7).** Ö1'den sonra, önceden zaman aşımına uğramış
eski bir istek (`3400`) sunucuya şimdi varıyor. Cihazın şimdiki sayacı 3600.

| | Değer |
|---|---|
| `hw` | 3600 (değişmez) |
| `accepted` | 3400 (gönderilen; K3) |
| `balanceSeconds` | `max(0, 1200 − (3400 − 3000))` = **800** (K7: `accepted` ile) |
| İstemcinin yazdığı | `800 − (3600 − 3400)` = **600** — Ö1 ile aynı, doğru |

`balanceSeconds` `hw` ile (600) hesaplansaydı istemci `600 − 200 = 400`
yazardı: 200 sn iki kez düşülmüş olurdu. Bir sonraki senkronda düzelir ama
kullanıcı arada eksik bakiye görür.

**Ö3 — Yanıt yoldayken harcama.** D1 3600 gönderiyor; yanıt beklenirken 60 sn'lik
bir kayıt daha işleniyor, sayaç 3660.

| | Değer |
|---|---|
| Sunucu yanıtı | `balance` 600, `accepted` 3600 |
| İstemcinin yazdığı | `600 − (3660 − 3600)` = **540** |
| Sonraki senkron | 3660 gider → `balance` 540, `accepted` 3660 → istemci 540 yazar |

Sunucunun bu konuda yapacağı bir şey yok; K7'ye uyması yeterli.

**Ö4 — Bulut havuzunda `max` (K5).** Dönemde iki bulut işi var: 120 sn ve
210 sn. Kullanıcı ikinci işte bütün parçalar yüklendikten **sonra** "VAZGEÇ"
diyor; sunucu ikisini de ölçtü (330), istemci yalnızca birincisini faturaladı
ve `online.consumedSeconds = 120` bildiriyor.

| | Değer |
|---|---|
| Sunucunun ölçümü | 330 |
| Bildirilen (dönem içi) | 120 |
| dönem içi | `max(330, 120)` = 330 |
| `balanceSeconds` | `600 − 330` = **270** |
| `accepted` | 120 (gönderilen) |

Tersi: sunucu ölçüm kaydını kaybetti (120), istemci 180 bildiriyor → dönem içi
180, bakiye 420. `max`, eksik bildiren ya da eksik ölçen tarafa karşı savunma.

**Ö5 — Borç taşınmaz, bilet katılmaz (K6).** D1 bu dönemde 45 dk'lık bir bilet
bozdurdu (cihazın ek kovasına gitti, sunucu bunu senkrondan öğrenemez) ve dönem
içinde 3000 sn harcadı: sayaç 3000 → 6000. Cihaz 1200'ünü plan kovasından,
1800'ünü ek kovadan düştü.

| | Değer |
|---|---|
| dönem içi | `6000 − 3000` = 3000 |
| `balanceSeconds` | `max(0, 1200 − 3000)` = **0** (−1800 değil) |
| Sonraki dönem | Plan kovası yine 1200 ile başlar; −1800 borç olarak taşınmaz |

Sunucu bilet dakikasını "verilen"e katsaydı (1200 + 2700) bakiye 900 dönerdi
ve bilet dakikası iki kez sayılırdı: bir kez cihazın ek kovasında, bir kez
plan bakiyesinin içinde.

**Ö6 — İki cihaz (K6).** Aynı hesapta D2 de var; D2'nin cihaz içi dönem başı 500,
`hw` 800 (dönem içi 300). D1 3600 gönderiyor.

| | Değer |
|---|---|
| `digerleri` | `800 − 500` = 300 |
| `buCihaz` | `3600 − 3000` = 600 |
| `balanceSeconds` (D1'e) | `max(0, 1200 − 900)` = **300** |

**Ö7 — Sıfırlanmış cihaz (K9).** Hesapta yalnızca D1 var (D2 yok). D1'in
sahibi telefonu sıfırladı; uygulama yeni `deviceId` D3 ile ve
`offline.consumedSeconds = 120` ile geliyor. D1'in satırı (`hw` 3600,
`donemBasi` 3000) kalıyor. D3 dönem ortasında ilk kez görüldüğü için
`donemBasi` 0.

| | Değer |
|---|---|
| `digerleri` | D1: `3600 − 3000` = 600 |
| `buCihaz` | `120 − 0` = 120 |
| `balanceSeconds` | `max(0, 1200 − 720)` = **480** |

Bu bir alacak affı değil: D1'in tüketimi hesapta duruyor.

**Ö8 — Dönem sınırı.** Yeni dönem başladığında her cihazın `donemBasi`'ı o anki
`hw`'ye eşitlenir (D1: 3600). Dönemin ilk senkronunda D1 3700 gönderirse dönem
içi 100, bakiye 1100.

Bilinen belirsizlik (`PROXY-SOZLESMESI.md` §5.3): sayaç zaman damgası taşımıyor.
Sınırdan **önce** çevrimdışı harcanıp sınırdan **sonra** bildirilen tüketim yeni
dönemin tüketimi gibi görünür.

### Referans uygulama (sözde kod)

Üretim kodu değil; kuralların tek yerde okunabilir hâli.

```python
def sync(account, device_id, body):
    for lane in ("offline", "online"):
        sent = body[lane]["consumedSeconds"]
        if not is_finite_number(sent) or sent < 0:
            return http_400()

    with transaction():
        response = {}
        for lane in ("offline", "online"):
            sent = body[lane]["consumedSeconds"]
            row = rows.get_or_create(account, device_id, lane,
                                     default=dict(hw=0, donem_basi=0))
            row.hw = max(row.hw, sent)                       # K1, K2
            accepted = sent                                  # K3 (kısmi kabul ise daha az)

            others = sum(r.hw - r.donem_basi
                         for r in rows.for_account(account, lane)
                         if r.device_id != device_id)
            this_device = max(0, accepted - row.donem_basi)  # K7
            in_period = others + this_device
            if lane == "online":
                in_period = max(measured_online_in_period(account), in_period)  # K5

            plan_seconds = plan_minutes(account, lane) * 60
            response[lane] = dict(
                balanceSeconds=max(0, plan_seconds - in_period),  # K6
                acceptedConsumedSeconds=accepted,
                planMinutes=plan_minutes(account, lane),
            )
        commit()                                             # K4: onaydan ÖNCE
    response["periodStartMs"] = current_period_start_ms(account)  # K8
    return response
```

---

## 3. İstemcide faturalama tekilleştirmesi — sunucuyu ilgilendiren kısım

`ProcessingRouter` artık aynı kaydı (aynı ses dosyası) **en fazla bir kez**
faturalıyor (`QuotaManager.deductUsageOnce`, Keychain'de sınırlı defter:
`BilledNoteLedger.swift`). Kural: yalnızca aynı kaydın **ikinci başarılı**
faturalanması engelleniyor; başarısız bir deneme hiç faturalanmadığı için
ondan sonraki ilk başarılı tekrar normal faturalanıyor.

Sunucu için sonucu:

- **Cihaz içi havuz:** yeniden işlenen bir kayıt sayacı bir daha ilerletmiyor.
  Sunucunun yapacağı bir şey yok.
- **Bulut havuzu — bilinen ayrışma:** önceden faturalanmış bir kayıt bulutta
  yeniden işlenirse istemci düşmüyor, ama yeni denemenin `X-Aura-Job-Id`'si
  farklı olduğu için sunucu o işi **ölçüyor**. K5 (`max`) gereği sunucunun
  sayısı kazanıyor ve bir sonraki senkronda kullanıcının bulut bakiyesi o kadar
  azalıyor. Kapatmak için istemcinin kayıt kimliğini de göndermesi ve sunucunun
  aynı kayıt kimliğiyle gelen ikinci tamamlanmış işi ölçmemesi gerekir; bu bir
  sözleşme ve ürün kararı, bugün yapılmadı. Pencere dar: kayıt sonuç üretip not
  kalıcılaşmadan uygulamanın ölmesi gerekiyor.

---

## 4. Bakım

- `python3 Tools/ticket-vectors/check-embedded.py` — gömülü kopya ile dosya
  aynı mı, dosya üreticinin çıktısı mı. CI'da derlemeden önce koşması
  gerekiyor; bugün iş akışına **bağlı değil** (`.github/workflows/ios-build.yml`
  bu grubun dosyası değil).
- `python3 Tools/ticket-vectors/generate.py --check` — yalnızca dosya ile
  üretici.
- Kanonik gövde değişirse (`MinuteTicket.canonicalPayload`) sürüm dizgesi de
  değişmeli (`aura.ticket.v3`); vektörler yeniden üretilmeli ve bu belgedeki
  tablo güncellenmeli.
