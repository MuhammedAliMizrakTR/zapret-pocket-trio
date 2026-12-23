# Changelog

## v81 — offline paket

**İndirme gerektirmeyen zip**
- `tools/pack-offline.sh --binaries <dizin|zip> [--out FILE]` modül ağacını
  binary'lerle birlikte paketler: `zapret/nfqws-*`, `zapret/nfqws2-*`,
  `dnscrypt/dnscrypt-proxy-*`, `curl-*`, `system/app/VpnHotspot.apk`.
  Kaynak, CI çıktısı ya da herhangi bir binary'li modül zip'i olabilir; son
  isimler (`nfqws`, `dnscrypt-proxy`, `curl`) ABI isimlerine geri eşlenir.
  Ağaç önce geçici dizine kopyalanır → `config/` asla pakete sızmaz.
- Paketlenen zip'e `offline-bundle` işaretçisi yazılır; kurulum bu dosyayı
  görürse **hiç ağa erişmez** (v80'in indirme yolu tamamen atlanır).
- `--strict` eksik ABI'de üretimi durdurur; varsayılanda uyarır ve devam eder.

**Kısmi paketlere tolerans**
- Artık yalnızca **engine** (nfqws veya nfqws2) zorunlu. `dnscrypt-proxy` yoksa
  kurulum durmuyor: DNS yarısı `config/dnscrypt=0` ile kapatılıyor ve binary
  geldiğinde `zapret setup dnscrypt 1` ile geri açılabiliyor. `curl` yoksa
  hız testi / ipset indirme devre dışı kalıyor, kurulum devam ediyor.

## v80 — binary'ler kendiliğinden gelsin

**Sorun:** kod-only zip, cihazda hiç kurulu modül yokken kurulamıyordu; binary'ler
CI'da derleniyor ve repoda tutulmuyor.

**Çözüm: kurulum sırasında otomatik indirme**
- Cihazda binary bulunamazsa `customize.sh` bir **binary build** indirir ve
  yalnızca içindeki ikilileri alır (script/config/liste alınmaz):
  `zapret/nfqws-*`, `zapret/nfqws2-*`, `dnscrypt/dnscrypt-proxy-*`, `curl-*`,
  `system/app/VpnHotspot.apk`.
- İndirici sırası: `curl` → `wget` → `busybox wget` (yöneticilerin busybox'ı
  kurulum anında hazır olduğu için modülün kendi curl'ü gerekmez). Açma:
  `unzip` → `busybox unzip`.
- Varsayılan kaynak upstream binary build'i
  (`sevcator/zapret-pocket` release). Değiştirmek için:
  `zapret setup binary-source https://...` (`default` ile geri döner),
  tamamen kapatmak için `zapret setup fetch-binaries 0`.
- İndirilen zip `$TMPDIR` altında açılır, iş bitince silinir.
- İndirme başarısız olursa (ağ yok, URL ölü, unzip yok) kurulum eskisi gibi
  cihazda hiçbir şeyi değiştirmeden durur ve yapılacakları yazar.

**Yeni ayarlar**
- `config/fetch-binaries` (varsayılan `1`)
- `config/binary-source` (yorum satırı = yerleşik varsayılan)
- CLI: `setup fetch-binaries 0|1`, `setup binary-source <url>|default`

## v79 — kurulumu biten hata: binary devralma

**Sorun:** kod-only zip, cihazda hiç kurulu modül yokken `Missing zapret binary`
ile duruyordu (ekran görüntüsündeki hata). Binary'ler CI'da derleniyor ve repoda
tutulmuyor; bu yüzden cihazda bulunmaları gerekiyor.

**Çözüm — devralma artık çok daha geniş**
- Binary'ler artık yalnızca `zapret/nfqws` gibi son isimlerle değil,
  **ABI isimleriyle** de (`nfqws-aarch64`, `nfqws2-aarch64`,
  `dnscrypt-proxy-arm64`, `curl-aarch64`) aranıyor.
- Aranan yerler: kurulu modül dizini, `modules_update`, **bütün modül
  dizinleri** (`/data/adb/modules/*`, farklı id ile kurulmuş eski sürümler dahil),
  ve kullanıcının elle hazırlayabileceği klasörler:
  `/sdcard/zapret-bins`, `/sdcard/Download/zapret-bins`, `/data/local/tmp/zapret-bins`.
- VpnHotspot APK'sı da aynı şekilde devralınıyor.

**Hata erken ve açıklayıcı**
- Binary kontrolü artık kurulumun **en başında**: eksikse cihazda hiçbir şey
  değiştirilmiyor (Private DNS, tether offload, APK kurulumu çalışmıyor).
- Mesaj üç çalışan yolu tek tek yazıyor: `/sdcard/zapret-bins`'e koy, binary'li
  bir sürümün üzerine kur, ya da CI'ın ürettiği zip'i kullan.

## v78 — yeniden başlatmadan etkinleştirme

**KernelSU / KernelSU-Next: hot install**
- `customize.sh`, yönetici destekliyorsa (`KSU_HAS_HOT_INSTALL`) hot install
  istiyor: modül kurulum biter bitmez `/data/adb/modules/zapret` ile değiştiriliyor
  ve `hotinstall.sh` çalışıyor. WebUI, action.sh ve module.prop **anında** canlı;
  çekirdek (engine), dnscrypt ve denetçiler arka planda hemen başlıyor.
- KernelSU bir hot install'da boot script'lerini çalıştırmaz ve eski sürümü
  durdurmaz — bu yüzden `hotinstall.sh` doğrudan `install --live` çağırıyor:
  eski runtime durur, bayat pid/durum silinir, yeni sürüm başlar, `config/`
  ve listeler korunur.
- `config/hot-install` = `0` ile kapatılabilir.

**Magisk / APatch: `zapret activate`**
- Bu yöneticilerde resmî bir hot install yok; modül `modules_update/` içinde
  bekletilir. Yeni `zapret activate [--from DIR]` komutu boot'ta yapılacak
  birleştirmeyi şimdi yapıyor: ağacı yerine kopyalar, `update` bayrağını siler,
  `install --live` ile başlatır ve son durumu yazar. Yeniden başlatma ya da soft
  reboot gerekmez.
- Kurulum çıktısı artık "reboot et" demiyor; yönetici hot install desteklemiyorsa
  çalıştırılacak tek komutu yazıyor.

**Taşınabilir ağaç**
- CLI ve çekirdek script'ler (`core/watchdog.sh`, `core/guard.sh`,
  `core/autopilot.sh`, `zapret/zapret.sh`, `dnscrypt/dnscrypt.sh`) kök dizini
  artık kendi konumlarından çözüyor (`MODPATH` verilmişse o kazanıyor) ve CLI
  bunu çocuk süreçlere `export` ediyor. Böylece modül yalnızca
  `/data/adb/modules/zapret` altında değil, açılmış bir zip'ten ya da
  `activate --from` ile de doğru çalışıyor.
- `activate`, yöneticinin boot'ta yaptığı gibi staged ağaca önce kullanıcı
  verisini taşıyor (`config/`, kullanıcı listeleri, dnscrypt overlay'leri):
  strateji, listeler ve denetim ayarları korunuyor.

**Doğrulanan**
- `hotinstall.sh` ve `request_hot_install` dört senaryoda (KSU destekli, KSU yok,
  config'ten kapalı, hotinstall.sh yok) beklendiği gibi.
- `activate` üç yolda: staged ağacı tanıtma, yerinde yeniden başlatma, eksik ağaç
  reddi. `config/` ve listeler korunuyor, `update` bayrağı siliniyor.
- `hotinstall.sh` açılmış bir ağaçtan (MODPATH verilmeden) çalıştırıldığında da
  doğru kökü buluyor; `zapret watchdog state` bunu doğruluyor.

## v77 — protokol bazlı Wi-Fi, güvenli anahtarlar

**Wi-Fi artık isme değil protokole bakıyor**
- Ağ adı yerine anahtar yönetimi sınıflandırılıyor: **NONE** (açık),
  **OWE / Enhanced Open**, **WPA2/WPA3-Enterprise (EAP / 802.1X)** → zapret ve
  dnscrypt askıya alınır. **PSK / SAE** (kişisel ağlar) → zapret açık kalır.
- Sınıflandırma `dumpsys wifi` yapılandırma bloğundan, bulunamazsa tarama
  sonucu `capabilities` satırından okunur (Android 12+ bağlı ağ için anahtar
  yönetimini göstermez). Kelime sınırı eşleşmesi kullanılır: "ALLOWED…" içindeki
  "OWE" ya da "POWER" gibi yanlış eşleşmeler elenir.
- Protokolü belirlenemeyen ağda muhafazakâr davranılır: askıya alınmaz.
- `state/health` artık `wifi=open|owe|enterprise|secured|unknown` yayınlıyor;
  WebUI sağlık kartında "Wi-Fi güvenliği" satırı gösteriliyor.

**İki liste, ikisi de WebUI'da (Ayarlar → Wi-Fi ağları)**
- *Ek olarak durdurulacak ağlar* (`config/open-wifi-ssids`): protokol
  algılanamadığında adla zorla askıya alma.
- *Asla durdurulmayacak ağlar* (`config/wifi-keep`): protokol kuralını ve üstteki
  listeyi geçersiz kılan kullanıcı istisnası — "kullanıcı aksini söylemediği
  sürece" kuralının karşılığı.
- Listeler tek düğmeyle kaydedilir; kaydetme Wi-Fi kararının önbelleğini de
  düşürdüğü için kural bir sonraki 5 saniyelik turda yürürlükte olur.
- Yeni anahtar: **WPA-Enterprise'da durdur** (`config/pause-wifi-enterprise`).

**zapret / dnscrypt anahtarları**
- Durum kartındaki iki satır artık gerçek anahtar: **zapret** satırı servisi
  başlatır/durdurur, **dnscrypt** satırı yalnızca DNS katmanını açar/kapatır.
- dnscrypt kapatıldığında DNS 53→5253 yönlendirmesi ve proxy birlikte kaldırılır,
  DNS sistem çözümleyicisine döner; DPI motoru etkilenmez. Sağlık tarafında
  `dnscrypt=disabled`, `dns=skip` olarak raporlanır ve **arıza sayılmaz**;
  kapatma sonrası kalan artık süreç watchdog tarafından temizlenir.
- CLI: `zapret dnscrypt [status|on|off]`, `zapret setup dnscrypt 0|1`.

**Anahtarlar güvenli ve hızlı**
- Tüm başlat/durdur işlemleri tek bir kilitten geçiyor: çift dokunuş, ters
  komut yarışı ve "yarım kalmış" arayüz yok. Dokunuş anında hedef durum
  (nokta nabız atarak "Başlatılıyor…"/"Durduruluyor…") gösterilir, 300 ms'lik
  hızlı yoklamayla gerçek duruma dönülür.
- 10 saniyelik arka plan yoklaması uçuştaki değişikliğin üzerine yazmıyor.
- Tam ekran yükleme perdesi başlat/durdur'dan kaldırıldı (kullanıcı tam da
  izlemek istediği durumu görüyor); yalnızca düğmeler ve satır kilitleniyor.
- Uzun süren ilk başlatmada "arka planda devam ediyor" bilgisi verilir, hata
  durumunda arayüz yine gerçek duruma döner.

**Watchdog düzeltmeleri**
- Sağlık dosyası artık ölçüm yapılmadan "healthy" yazmıyor: ölçüm yoksa son
  gerçek karar taşınır, o da yoksa `unknown` yazılır.
- Ölü yük yeniden başlatıldıktan sonra kısa bir bekleme ile sağlık turu çalışır,
  böylece ne ayağa kalktığı (ya da kalkmadığı) kayda geçer.

## v76 — ağ farkındalığı ve canlı kurulum

**Suspension (VPN / açık Wi-Fi / giriş portalı)**
- Zapret now gets out of the way of the network instead of fighting it: while a
  VPN/tunnel is up, on an open (NONE/OWE) Wi-Fi — including the name list in
  `config/open-wifi-ssids` (default `ibbwifi`) — or behind a captive portal, the
  payload is torn down (zapret + dnscrypt + firewall) and the login/portal page
  works again.
- The moment the condition clears the payload comes back on its own, in the same
  tick — typically under 5 seconds, no restart needed.
- The WebUI says what happened with a single toast ("VPN algılandı → zapret
  durduruldu" / "Açık Wi-Fi algılandı → …" / "Giriş portalı algılandı → …") and
  a neutral *Paused* pill; suspension never looks like a fault. New toggles in
  Settings switch each rule off.
- A VPN is detected from `/proc/net/dev` + `ip link`, the Wi-Fi security class
  from `cmd wifi status`/`dumpsys wifi`, and a portal from the same
  `generate_204` endpoint Android itself probes. Both slow verdicts are cached
  per network fingerprint, so the 5s tick stays free of `dumpsys` calls.

**Intent vs. condition**
- New `config/desired-state` (`running|stopped`) records what the *user* wants;
  `config/pause` (`vpn|open-wifi|portal|manual`) records why the payload is
  deliberately down right now. `zapret start/stop` only writes the former, so a
  crash is still recovered instantly while an intentional stop is never undone
  (and now survives a reboot).
- A start/stop/restart from the UI writes a 120s `busy` marker, so the watchdog
  cannot race the operation it just triggered.

**Faster, quieter supervision (`core/watchdog.sh`)**
- Split into a cheap 5s critical tick (liveness, network/VPN, transport change)
  and the health pass on `health-interval` (90s), which alternates deep TLS
  passes with fast ones (`health-deep-every`).
- An unrequested death is restarted immediately instead of after N failures;
  only failures heal through the threshold path.
- Recovery is surgical: only the DPI engine or only the resolver is restarted
  when that half is the broken one, with the full-stack bounce kept as fallback.
- "Silent kill" detection: `dnscrypt-proxy` alive but no UDP socket on 5253, or
  a DNS answer whose transaction id is not ours, now counts as a failure.
- `nfqws` alive with no NFQUEUE rule in the chain is reported as `degraded`.
- Autopilot handover now counts *failed recoveries* (`state/health-restarts`)
  instead of a raw failure counter, so it fires when restarting really stops
  helping — not on a flaky link.

**Install / update**
- `customize.sh` schedules a live takeover: as soon as the new files land in
  `/data/adb/modules/zapret`, the old runtime is stopped, stale pids/state are
  dropped and the new version is started — no soft reboot required. `config/`
  (strategy, lists, options) is preserved as before.
- `service.sh` honours `desired-state` at boot (a stopped module stays stopped),
  clears stale suspension reasons, and seeds any config key a new version added.

**CLI**
- `zapret install [--live]` — take over a freshly installed module.
- `zapret watchdog state` — `<desired> <pause> <health>` one-liner.
- `zapret info` gained `desired`, `pause`, `pause-since`.
- `zapret setup pause-vpn|pause-open-wifi|pause-captive-portal [1|0]`.

## v75 — bazı stabil bir taban

**Engine**
- zapret2 (`nfqws2` + Lua) is now the default engine; a fresh install starts on
  `general_z2`. Legacy (`ZAPRET=1`) strategies are still shipped but live behind
  the WebUI's "advanced" switch.
- One-time migration moves the old `general` default onto `general_z2`
  (`config/keep-legacy-engine=1` opts out).
- New `zapret engine 2|legacy` switches engines by picking the strategy twin.
- `zapret strategy <name>` is now non-interactive and restarts the payload, so a
  strategy change is live immediately.

**Battery / SGKILL protection (`core/guard.sh`)**
- Auto-detects the installed root manager (ReSukiSU, SukiSU, KernelSU, KernelSU
  Next, Magisk, Magisk Delta, APatch, MMRL — plus fuzzy matching for rebrands).
- Whitelists it for Doze/battery, keeps its standby bucket `active`, and clears
  the inactive flag, so Android and vendor cleaners cannot freeze it.
- Disables the Android 12+ phantom-process killer (the child-process limit that
  was quietly killing `nfqws`/`dnscrypt-proxy`).
- Re-applies `oom_score_adj=-1000` / `nice -20` to the engine, the DNS proxy and
  the supervisors every tick — a restarted process is born unprotected.

**Health monitor (`core/watchdog.sh`)**
- Processes → internet → blocked-site probes, cheapest first.
- TCP/TLS probes for sites blocked/throttled in Türkiye (`core/targets-tr.txt`,
  user-editable) plus a UDP:53 probe through the DNSCrypt redirect.
- Network fingerprint (route + addresses) triggers a full re-test after a short
  settle delay on Wi-Fi ↔ mobile changes.
- Self-heal: restarts only the payload (zapret + dnscrypt) after N consecutive
  failures, with a 60s cooldown, and hands over to the autopilot if restarts do
  not help.

**Strategy autopilot (`core/autopilot.sh`)**
- Curated zapret2 candidate list → the existing tester → winner applied and
  activated automatically.
- If nothing stock passes, it writes a ladder of new strategies
  (`custom-auto-*.sh`) and tests those.
- Progress is published in `.service/state/autopilot`.

**WebUI**
- Turkish / Russian / English, chosen from the system locale (`tr` → Turkish,
  `ru` → Russian, otherwise English) with an explicit override.
- New cards: protection, health, autopilot; new settings: engine, automation,
  advanced mode.
- First-run welcome screen offering the (slow) automatic optimisation.
- Author line updated; toasts, live autopilot progress, and one-call state reads.

**CLI**
- New: `info`, `version`, `lang`, `guard`, `watchdog`, `autopilot`, `health`,
  `engine 2|legacy`, `strategy <name>`.
- New `setup` keys: `guard`, `health-monitor`, `network-watch`,
  `auto-optimize`, `advanced-ui`, `language`.

## v74
- Previous release (zapret2 support, strategy tester, tg-ws-proxy).
