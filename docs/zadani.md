# SealedSeal – zadání

Stav k 29. 12. 2026 · Jiří Václavovič

## 1. Shrnutí

Nativní aplikace pro iPhone, iPad a Mac, která drží citlivé a soukromé soubory v šifrovaném trezoru a synchronizuje ho mezi zařízeními jednoho uživatele přes iCloud. Obsah se prohlíží přímo v aplikaci a nikdy se nerozbaluje do nešifrované podoby.

- **Pro koho:** jeden uživatel se svými zařízeními. Aplikace může jít do App Storu. Sdílení trezoru s dalšími lidmi se neplánuje.
- **Hlavní slib:** k obsahu se nedostane nikdo jiný než majitel, tedy ani Apple, ani kdokoli na síti, ani ten, kdo získá disk nebo odemčený telefon bez hesla k trezoru.
- **Velikost:** trezor v řádu několika GB.
- **Typy souborů:** fotky (JPG, HEIC), videa (MP4, MOV), PDF, TXT.
- **Název aplikace:** SealedSeal. Doména sealedseal.com je koupená (29. 12. 2026).
- **Repozitář:** <https://github.com/sealedseal-com/sealedseal>

## 2. Platformy a technologie

Jedna nativní aplikace pro iPhone a iPad a druhá pro Mac, obě jen na systémových technologiích Applu, bez vlastního serveru.

| Oblast                   | Zadání                                                                    |
|--------------------------|---------------------------------------------------------------------------|
| Minimální systém         | iOS 26, iPadOS 26, macOS 26                                               |
| Synchronizace            | CloudKit, soukromá databáze uživatele. Ne iCloud Drive.                   |
| Úložiště v cloudu        | iCloud úložiště uživatele; trezor se počítá do jeho kvóty                 |
| Šifrování dat            | AES-256-GCM v aplikaci, před odesláním                                    |
| Odvození klíče z hesla   | Argon2id (přibalená knihovna)                                             |
| Uložení klíče v zařízení | Klíčenka zařízení bez synchronizace, vázaná na biometrii a kód zařízení   |
| Biometrie                | Face ID, Touch ID                                                         |
| Přehrávání videa         | Systémový přehrávač, kterému data po kouscích dodává a dešifruje aplikace |
| PDF                      | Systémové zobrazení PDF z dat v paměti                                    |
| Jazyky rozhraní          | Angličtina a čeština                                                      |
| Server                   | Žádný vlastní                                                             |

Programovací jazyk, technologie uživatelského rozhraní a míra sdílení kódu mezi iOS a Macem jsou na staviteli.

## 3. Bezpečnost: klíče a šifrování

Všechna data šifruje jeden náhodný 256bitový klíč trezoru, který nikdy neopustí zařízení v čitelné podobě. Bezpečnost nesmí záviset na tom, jestli má uživatel zapnutou Advanced Data Protection.

### Klíče

1.  Klíč trezoru: 256 náhodných bitů, vzniká při založení trezoru.
2.  Z něj se odvozují samostatné klíče pro katalog, náhledy a každý soubor zvlášť.
3.  Klíč trezoru je uložen dvakrát zabalený: klíčem odvozeným z hesla a obnovovacím klíčem. Obě zabalené podoby leží v CloudKitu.
4.  Obnovovací klíč: 256 náhodných bitů, zobrazí se jednou při založení k opsání nebo vytištění.
5.  V každém zařízení je navíc kopie klíče trezoru v Klíčence, bez synchronizace, vázaná na aktuální biometrii a nastavený kód zařízení.

### Odemykání

- Běžně biometrií (Face ID nebo Touch ID podle zařízení).
- Heslem na novém zařízení, po změně biometrie, po zrušení kódu zařízení a na Macu bez čtečky otisků.
- Obnovovacím klíčem při zapomenutém hesle, následuje nastavení nového hesla.
- Ztráta hesla i obnovovacího klíče současně znamená nevratnou ztrátu dat. Aplikace to při založení říká otevřeně.

### Šifrování

- AES-256-GCM, soubor rozdělený na kousky, každý šifrovaný a ověřovaný zvlášť.
- Do ověření kousku vstupuje identita souboru a pořadí kousku, takže kousky nejde zaměnit, přeskládat ani useknout bez odhalení.
- Šifruje se i katalog (názvy, složky, typy, velikosti, data) a náhledy.
- Postkvantová odolnost je dána 256bitovými symetrickými klíči. Návrh neobsahuje výměnu klíčů, proto se ML-KEM nepoužije.
- Změna hesla přebalí jen klíč trezoru, data se nepřešifrovávají.

### Co nesmí nastat

- Čitelná data nebo klíč kdekoli mimo paměť běžící aplikace: dočasné soubory, systémové náhledy, schránka, protokoly.
- Čitelné názvy souborů, složek nebo náhledy na straně iCloudu.

**Co Apple přesto vidí:** počet záznamů, jejich přibližnou velikost a časy změn.

## 4. Synchronizace a lokální úložiště

CloudKit slouží jen jako úložiště neprůhledných bloků; veškerá logika a šifrování jsou v aplikaci.

### Co leží v CloudKitu

- Záznam trezoru: zabalené klíče a parametry odvození hesla.
- Záznamy katalogu: jedna šifrovaná položka na soubor nebo složku, s náhodným identifikátorem.
- Záznamy kousků: šifrovaný kousek souboru.
- Záznamy náhledů: šifrovaný náhled.

### Co má zařízení u sebe

| Vrstva                    | iPhone a iPad                                          | Mac            |
|---------------------------|--------------------------------------------------------|----------------|
| Katalog a náhledy         | vždy celé                                              | vždy celé      |
| Připnuté soubory a složky | trvale                                                 | trvale         |
| Naposledy otevřené        | mezipaměť do nastaveného limitu, nejstarší se uvolňují | stejně         |
| Volba „vše lokálně“       | ne                                                     | ano, volitelně |

Lokální kopie jsou uložené ve stejném šifrovaném tvaru jako v CloudKitu a dešifrují se jen do paměti.

### Přenosy

- Nahrávání i stahování běží po kouscích a po přerušení navazuje tam, kde skončilo.
- Soubor se ostatním zařízením objeví jako úplný až po nahrání všech kousků.
- Průběh je vidět u každé položky; velké přenosy pokračují na pozadí, jak systém dovolí.
- Plné iCloud úložiště aplikace ohlásí srozumitelně a nahrávání pozastaví, nic nezahodí.
- Přerušená synchronizace nesmí vést k tiché ztrátě dat.

### Bez připojení

- Procházení katalogu s náhledy funguje vždy.
- Otevřít jde vše, co je lokálně.
- Vložené soubory se zařadí do fronty a nahrají po připojení.

**Souběh změn:** u přejmenování a přesunu vyhrává novější změna. Smazání na jednom zařízení přesune položku do koše na všech.

## 5. Funkce

Trezor je strom složek se soubory čtyř typů; každý typ se otevírá v interním prohlížeči.

### Složky a položky

- Složky jako v souborovém systému, libovolně vnořené.
- Zobrazení složky jako seznam nebo mřížka náhledů.
- Akce nad položkou: otevřít, připnout do zařízení nebo uvolnit, přejmenovat, přesunout, exportovat, smazat.
- Stav u každé položky: v zařízení, připnuto, jen v iCloudu, probíhá přenos s procenty.
- Koš trezoru: smazané položky se po 30 dnech odstraní natrvalo.

### Prohlížeče

| Typ               | Chování                                                                                                                        |
|-------------------|--------------------------------------------------------------------------------------------------------------------------------|
| Fotky (JPG, HEIC) | Zvětšování, listování mezi fotkami ve složce                                                                                   |
| Video (MP4, MOV)  | Přehrávání s přetáčením; nepřipnuté video se stahuje a dešifruje po kouscích podle pozice přehrávání; režim na celou obrazovku |
| PDF               | Stránkování, zvětšování, hledání v dokumentu                                                                                   |
| TXT               | Čtení textu                                                                                                                    |

Vše se zobrazuje z paměti, na disk se nezapisuje žádná čitelná podoba.

### Vložení do trezoru

- iPhone a iPad: výběr z Fotek, výběr ze Souborů, položka „Uložit do trezoru“ v nabídce sdílení jiných aplikací.
- Mac: přetažení do okna, dialog pro výběr souborů.
- Po vložení se aplikace zeptá, jestli originál smazat. U Fotek připomene, že snímek zůstává 30 dní v Naposledy smazaných.
- Nepodporovaný typ souboru aplikace odmítne se srozumitelnou hláškou.

### Export z trezoru

- Vždy vědomá akce s upozorněním, že soubor opouští trezor.
- iPhone a iPad: do Souborů, do Fotek nebo přes nabídku sdílení.
- Mac: uložení dialogem nebo přetažení ven.
- Žádné „Otevřít v jiné aplikaci“ bez exportu a žádný obsah trezoru ve schránce.

## 6. Zamykání a ochrana při sdílení

Trezor se zamyká sám podle nastavení a neodemkne se, dokud zařízení sdílí obraz nebo posílá zvuk jinam.

### Automatické zamykání

- Nastavitelné zvlášť pro každé zařízení: po zvoleném počtu minut nečinnosti a volitelně hned při zamčení telefonu nebo Macu.
- iPhone a iPad: výchozí je zamknout hned při odchodu aplikace do pozadí; v nastavení jde zvolit prodleva v minutách.
- Mac: výchozí je zamknout po 5 minutách nečinnosti a vždy při zamčení obrazovky nebo uspání.
- Ruční zamčení tlačítkem Zamknout.
- Při zamčení se klíče a dešifrovaný obsah smažou z paměti.

### Zamlžení okna

- Jakmile aplikace přestane být aktivní, okno se zamlží. Platí na iPhonu, iPadu i Macu, i když je nastavená prodleva zamykání.
- Na iPhonu a iPadu tak není obsah vidět v přepínači aplikací, na Macu při přepnutí do jiné aplikace.

### Sdílení obrazu a zvuku

- Když se obrazovka zrcadlí nebo nahrává, nebo když zvuk zařízení směřuje na AirPlay (HomePod, Apple TV), aplikace se neodemkne.
- Místo obsahu ukáže upozornění „Pozor, sdílíš obraz“ nebo „Pozor, zvuk jde na jiné zařízení“, s názvem cíle, pokud ho systém sdělí.
- Když sdílení začne při odemčeném trezoru, aplikace se okamžitě zamkne, zastaví přehrávání a ukáže stejné upozornění.
- Odemknout jde až po ukončení sdílení. Aplikace sdílení sama nevypíná ani nepřesměrovává.
- Přehrávač videa má odesílání obrazu na externí zařízení vypnuté a v aplikaci není tlačítko AirPlay.
- Reproduktor zařízení a sluchátka (kabelová i Bluetooth) se za sdílení nepovažují.
- Mac: stejné chování; záložní řešení pro zvuk je pevně nastavené výstupní zařízení přehrávače.

**Přijatá mezera:** zrcadlení iPhonu na Mac (iPhone Mirroring) aplikace nepozná. Neřeší se, protože jde o vlastní Mac uživatele.

## 7. UX a vzhled

Moderní, minimalistické rozhraní s důrazem na Mac, kde je na něj prostor. Směr: tmavý grafitový vzhled, jedna tyrkysová akcentní barva, systémové písmo. Náhledy navržených obrazovek jsou v oddílu 8.

### Rozvržení podle šířky okna

- Úzké okno (iPhone, iPad v děleném zobrazení): jeden sloupec s navigací dovnitř složek.
- Široké okno (iPad, Mac): strom složek vlevo, obsah vpravo.
- Funguje na výšku i na šířku a na iPadu ve více oknech vedle jiných aplikací.

### Zásady

- Přehrávač na celou obrazovku je důležitý hlavně na iPhonu a iPadu.
- Video v přehrávači jde od kraje ke kraji okna a nahoře až k liště, bez rámečku.
- Stav ochrany je vždy vidět: kde soubor leží, že se dešifruje jen v paměti, že obraz a zvuk zůstávají v zařízení.
- Odemykání má být rychlé (biometrie), aby přísné zamykání neobtěžovalo.
- Hlášky jsou srozumitelné a říkají, co má uživatel udělat (plné úložiště, nepodporovaný typ, aktivní sdílení).

### Lokalizace

- Angličtina a čeština od první verze.
- Jazyk se řídí nastavením systému, pro ostatní jazyky se použije angličtina.
- Texty jsou oddělené od kódu, aby šly další jazyky přidat později.

Obrazovky pro iPhone (seznam souborů), zamčený stav, upozornění na sdílení, založení trezoru a nastavení zatím navržené nejsou.

## 8. Náhledy obrazovek

Názvy souborů a čísla v náhledech jsou ukázková data.

<figure>
<img src="nahledy/mac-seznam-souboru.png" alt="Mac – seznam souborů" />
<figcaption><strong>Mac – seznam souborů.</strong> Strom složek vlevo, seznam se stavem položek, přepínač seznam/mřížka, tlačítko Vložit, využití místa v Macu a tlačítko Zamknout.</figcaption>
</figure>

<figure>
<img src="nahledy/mac-prehravac-videa.png" alt="Mac – přehrávač videa" />
<figcaption><strong>Mac – přehrávač videa.</strong> Video od kraje ke kraji okna, časová osa s přehranou a už staženou částí, štítky stavu ochrany, Připnout do zařízení a Exportovat.</figcaption>
</figure>

<figure class="phone">
<img src="nahledy/iphone-prehravac-cela-obrazovka.png" alt="iPhone – přehrávač na celou obrazovku" />
<figcaption><strong>iPhone – přehrávač na celou obrazovku.</strong> Video přes celý displej na šířku, ovládání přes obraz, klepnutím se skryje.</figcaption>
</figure>

## 9. Mimo rozsah první verze

- Sdílení trezoru nebo položek s jinými lidmi.
- Úpravy souborů uvnitř trezoru.
- Další formáty (kancelářské dokumenty, RAW, jiné kontejnery videa).
- Hledání v obsahu souborů napříč trezorem.
- Přidání zařízení přes QR kód.
- Odemykání přes Apple Watch.
- Výměna klíče trezoru s přešifrováním všech dat.
- Verze pro web, Windows nebo Android.

## 10. Otevřené body

### K vyzkoušení prototypem před stavbou

| Riziko                                   | Co vyzkoušet                                                                          | Náhradní řešení                         |
|------------------------------------------|---------------------------------------------------------------------------------------|-----------------------------------------|
| Přehrávání šifrovaného videa po kouscích | MP4 a MOV o velikosti 2 GB, přetáčení na náhodná místa, video lokálně i jen v iCloudu | Video se před přehráním stáhne celé     |
| Přenos gigabajtů přes CloudKit           | Nahrání a stažení 5 GB, přerušení sítě, přechod do pozadí, plné úložiště              | Menší kousky, nahrávání jen v popředí   |
| První synchronizace nového zařízení      | Katalog s 10 000 položkami a náhledy                                                  | Katalog po dávkách, náhledy na vyžádání |
| Rozpoznání cíle zvuku a sdílení obrazu   | iPhone, iPad a Mac s AirPlay, zrcadlením a nahráváním obrazovky                       | Na Macu pevně nastavený výstup zvuku    |
| Zamlžení okna na Macu                    | Jestli se projeví i v náhledech Mission Control                                       | Zamknout hned při ztrátě fokusu         |

### Neověřeno

- Že Argon2id není v CryptoKitu a musí se přibalit knihovna; výběr knihovny a parametrů pro iPhone.
- Podmínky App Storu pro aplikace se šifrováním (exportní prohlášení).
- Limit 50 GB na jeden asset v CloudKitu stojí na odpovědi inženýra Applu na fóru, v oficiální dokumentaci není.

### K rozhodnutí

- Podoba obnovovacího klíče (slova, nebo znaky po skupinách).
- Zbývající obrazovky podle oddílu 7.
