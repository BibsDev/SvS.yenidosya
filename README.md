# SvS.yenidosya

Finder'ın sağ tık menüsüne, Windows'taki gibi **Yeni Dosya** ve **Terminal** kısayolları ekleyen bir macOS uygulaması (Finder Sync uzantısı). Gelişmiş bir **Markdown görüntüleyici** de içerir.

```
Yeni Dosya ▸   Metin Belgesi (.txt)
               Word 97-2004 Belgesi (.doc)
               Word Belgesi (.docx)
               Excel Çalışma Kitabı (.xlsx)
               Excel 97-2004 Kitabı (.xls)
─────────────
Terminal ▸     Terminalde Aç
               Yolu Kopyala
               ─────────────
               Yeni Terminal
Adrese Git…
Gizli Dosyaları Göster / Gizle
```

## Özellikler

- **Yeni Dosya** — Bulunulan klasörde boş bir `Yeni Belge.<uzantı>` oluşturur. Aynı adda dosya varsa `Yeni Belge 1`, `Yeni Belge 2` … diye numaralandırır ve yeni dosyayı Finder'da seçer.
- **Terminalde Aç** — Sağ tıklanan klasörde (ya da bulunulan klasörde) Terminal penceresi açar.
- **Yolu Kopyala** — Seçili dosya/klasörlerin yolunu, Terminal'e yapıştırılabilecek biçimde kopyalar (boşluk ve özel karakterler `\` ile kaçışlı, birden çok öğe boşlukla ayrılmış):
  `/Users/ben/Desktop/Yeni\ Belge\ \(1\).txt`
- **Yeni Terminal** — Klasörden bağımsız, ana klasörde boş bir Terminal penceresi açar.
- **Adrese Git…** — Bir yol sorar; dosyaysa varsayılan uygulamasıyla, klasörse Finder'da açar. `~/…`, tırnaklı, `\` kaçışlı yollar ve `file://` adresleri kabul edilir; göreli yollar ana klasöre göre çözülür.
- **Gizli Dosyaları Göster / Gizle** — `.` ile başlayan dosya ve klasörleri Finder'da gösterir ya da gizler (Finder kısa süreliğine yeniden başlar). Kısayolu: ⌘⇧.
- **Markdown ile Görüntüle** — Seçili `.md` dosyalarını görüntüleyicide açar (aşağıya bakın).
- Menü simgeleri temaya uyar (koyu temada beyaz).

## Markdown görüntüleyici ve düzenleyici

`.md` (ve `.mmd` / `.mermaid`) dosyaları sağ tık → *Markdown ile Görüntüle*, *Birlikte Aç › SvS.yenidosya* ya da uygulamanın *Dosya › Aç…* menüsüyle açılır. Uygulama penceresindeki düğmeyle `.md` için varsayılan uygulama yapılabilir.

- GitHub görünümü, açık / koyu / sistemle aynı tema
- Yan panelde **içindekiler** (okunan başlık vurgulanır), başlık bağlantıları
- Tablolar, görev listeleri, dipnotlar, tanım listeleri, emoji `:rocket:`, ==vurgu==, H~2~O, x^2^
- Kod renklendirme (highlight.js) ve tek tıkla kopyalama
- Matematik: `$…$`, `$$…$$` (KaTeX)
- Diyagramlar: ` ```mermaid ` blokları ve `.mmd` dosyaları; tam ekran yakınlaştırma/kaydırma (imlece göre), küçük harita, PNG / SVG olarak kaydetme, kodu kopyalama
- YAML ön bilgisi tablo olarak gösterilir
- Dosya kaydedilince **canlı yenileme** (kaydırma konumu korunur)
- Belgede arama (⌘F, ⌘G), yakınlaştırma (⌘+ / ⌘−, ⌘ + tekerlek, iki parmakla sıkıştırma — imlecin altındaki içerik yerinde kalır), yazdır / PDF (⌘P), HTML olarak kaydet, başka uygulamada aç (⌥⌘E)
- Satır sonlarını koru (⌥⌘L): boş satırsız alt alta yazılmış satırlar birleşmez
- Pencereye sürüklenen dosyalar yeni sekmede açılır
- Göreli resimler ve diğer `.md` dosyalarına bağlantılar çalışır; web bağlantıları tarayıcıda açılır
- **Düzenleme (⌘E):** solda kaynak, sağda canlı önizleme; kaydet ⌘S
  - Araç çubuğu: paragraf/başlık, kalın, italik, üstü çizili, biçimi temizle, listeler, bağlantı, alıntı, kod ve kod bloğu (dil seçimli), Mermaid şablonları, görsel, tablo (ekle, satır/sütun, hizala), özel karakterler, yatay çizgi, geri al/yinele, yazım denetimi ve harf dönüştürme
  - Önizlemede tıklanan yer düzenleyicide bulunur; kaydırma iki tarafta eşleşir
  - Listeler Enter ile sürer; dosya dışarıda değişirse haber verir
- Güvenlik: belgedeki HTML'in betik çalıştırması ve ağa veri göndermesi engellenir; tüm kütüphaneler uygulamanın içindedir (internet gerekmez)

## Güncellemeler

Uygulama açılışta ve 6 saatte bir bu depodaki `Resources/App-Info.plist` sürümüne bakar. Daha yeni bir sürüm varsa bir uyarı penceresi açılır ve Finder menüsünün en üstünde *Yeni sürüm … var — Güncelle…* görünür. **Şimdi Güncelle** kaynak kodu indirir, bu Mac'te derler ve kurar.

## Gereksinimler

- macOS 13 veya üstü
- Xcode Komut Satırı Araçları (`xcode-select --install`) — Xcode projesi gerekmez, `swiftc` ile derlenir.

## Kurulum

```bash
git clone https://github.com/BibsDev/SvS.yenidosya.git
cd SvS.yenidosya
Scripts/build.sh      # build/SvS.yenidosya.app
Scripts/install.sh    # /Applications'a kopyalar, uzantıyı kaydeder ve etkinleştirir, Finder'ı yeniden başlatır
```

`sudo` gerekmez. Menü görünmezse: SvS.yenidosya uygulamasını açıp penceredeki düğmeyle uzantı ayarlarına gidin ve *SvS.yenidosya* Finder uzantısını etkinleştirin.

## Kaldırma

```bash
Scripts/uninstall.sh
```

## Yapı

| Yol | İçerik |
|---|---|
| `Extension/FinderSync.swift` | Finder Sync uzantısı: menü, dosya oluşturma, Terminal, yol kopyalama |
| `App/App.swift` | Ana uygulama: durum penceresi, menüler, belge açma |
| `App/MarkdownWindow.swift` | Markdown görüntüleyici penceresi (WKWebView) |
| `App/Updater.swift` | GitHub'dan sürüm kontrolü ve güncelleme |
| `Resources/Viewer/` | Görüntüleyici sayfası ve kütüphaneler (`vendor/LICENSES.md`) |
| `Helper/AdreseGit.swift` | "Adrese Git…" penceresi (uzantı penceresi klavye alamadığı için ayrı yardımcı) |
| `Helper/HiddenToggle.swift` | Finder'ın gizli dosya ayarını değiştirip Finder'ı yeniden başlatan yardımcı |
| `Resources/Templates/` | Boş belge şablonları |
| `Scripts/make_xls.py` | Boş `.xls` (BIFF8 + OLE2) şablonunu üretir |
| `Scripts/make_icon.swift` | Uygulama simgesini çizer |

Uygulama ad-hoc imzalıdır (Apple geliştirici sertifikası yok); bu yüzden kendi Mac'inizde kaynaktan derleyerek kurmanız önerilir.
