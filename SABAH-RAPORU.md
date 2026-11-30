# Gece raporu — 1–2 Aralık 2026

Sen uyurken yapılanların kısa hâli. Ayrıntılı kusur listesi ve plan: [DURUM-VE-PLAN.md](DURUM-VE-PLAN.md).

## Sonuç

`main` yeşil. Son CI koşusu:

- **856 test / 162 paket** geçti (dün akşam 468'di).
- **Gerçek cihaz hedefli Release derlemesi** de geçti. Bu iş CI'a yeni eklendi ve ilk denemede yeşil döndü.

Uygulama hâlâ hiçbir cihazda çalıştırılmadı. Aşağıdakilerin tamamı kod okuması, simülatör testi ve derleme düzeyinde doğrulandı.

## Ne yapıldı

**1. Tam inceleme.** Uygulama dokuz alt sisteme bölünüp okundu. Her kusur iddiası iki bağımsız okuyucuya çürütülmeye verildi ve 85 kusur ayakta kaldı. Ham çıktı `.inceleme/` altında.

**2. Dalga 1 — kusurların düzeltilmesi.** 92 düzeltme. Önemli olanlar:

- Kayıt sırasında ölen uygulamanın sesi artık kaybolmuyor; açılışta nota çevriliyor.
- Kota dolunca otomatik durdurma, işleme sürerken ekranı kapatabiliyordu. Kapatıldı.
- Kayıt kapanırken son ses tamponları atılıyordu.
- Kulaklık takılıp çıkarılınca kayıt sessizce duruyordu.
- Bozdurulmuş bir dakika bileti ikinci kez bozdurulabiliyordu.
- Bozuk bilet metni uygulamayı çökertiyordu.
- 512 jetonu aşan istem, cihaz içi dil modelini çökertiyordu.
- Bulut kota tükenmesi (HTTP 402) ayrı bir hata oldu ve artık yanlış havuzdan faturalanmıyor.
- Paywall'da olmayan bir özellik (PDF/SRT dışa aktarma) satılıyordu. Vaat kaldırıldı.
- Başarısız notlar artık not detayından yeniden işlenebiliyor.

**3. Dalga 2 — açık öneriler.**

- **SwiftData şeması sürümlendi:** V1 ve göç planı. İlk yayından önce yapılması gerekiyordu.
- **Aynı kayıt en çok bir kez faturalanıyor.**
- **Sunucuyu yazacak kişi için hazırlık:** sabit bir TEST anahtarıyla bilet test vektörleri ve senkron kuralları ([KOTA-TEST-VEKTORLERI.md](KOTA-TEST-VEKTORLERI.md)).
- **Proxy sözleşmesi testlerle koda sabitlendi.** Belge ile kod ayrışırsa CI kırmızı olur.
- **CI'a eklenenler:** gerçek cihaz derlemesi ve haftalık gerçek model duman testi (elle de tetiklenebilir).

**4. İki gerileme incelemesi.** Düzeltmelerin kendisi 10 yeni hata getirmişti; hepsi `main`'e girmeden yakalanıp düzeltildi. İkisi para kaybettiriyordu:

- Ücretsiz dakikasını bitirmiş kullanıcı Pro alınca 250/200 yerine 230/190 dakika alıyordu.
- Saat dilimi değişince bir aylık dolum atlanabiliyordu.

## Kararını bekleyenler

Bunlara bilerek dokunmadım; senin kararın gerekiyor:

1. **Dışa aktarma (PDF/SRT/TXT).** Pro'da vaat ediliyordu ama kodda yoktu, vaadi kaldırdım. Yazalım mı?
2. **Bulut modu için açık rıza ekranı.** Ses Groq ve Anthropic'e gidiyor; ilk kullanımda bunu adıyla söyleyen bir ekran App Store için de iyi olur.
3. **Görüşme kaydı yasal uyumu.** Bazı ülkelerde iki tarafın da rızası gerekiyor.
4. **Çevrimdışı kullanım tavanı.** Hiç bağlanmayan cihaz cihaz içi dakikasını sonsuza kadar harcayabilir. Eşik istiyor musun?
5. **"Bu ay toplam X dk işledin" satırı.** İki havuzun toplamını gösteriyor ama bulut maddesinin altında duruyor.

## Yalnızca senin yapabileceklerin

- Uygulamayı bir Mac'te **bir kez çalıştırmak**.
- Arka uç proxy sunucusu. Sözleşme ve test vektörleri hazır; en acil eksik oturum jetonu akışı (sözleşme §8.1).
- RevenueCat hesabı, Apple geliştirici takımı, imzalama.

Tam liste: DURUM-VE-PLAN.md, "Yalnızca senin çözebileceklerin" bölümü.

## Sıradaki aday dalga

Kod yazarak, karar gerektirmeden yapılabilecekler:

- Bildirim merkezini protokol arkasına alıp test etmek.
- Bulutta yeniden işlenen kaydın sunucuda da tek faturalanması için kayıt kimliği başlığı.
- Uygulama içi açık kaynak lisansları ekranı.
- Panelin hâlâ sınanmayan yarısı için testler.
