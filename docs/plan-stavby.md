# SealedSeal – plán stavby

Stavba jde po fázích, kde každá končí něčím, co jde samostatně vyzkoušet. Zadání je v [zadani.md](zadani.md). Podrobné prováděcí plány jednotlivých fází jsou ve složce [superpowers/plans/](superpowers/plans/); zatím existuje plán fáze 1.

## Technická rozhodnutí pro stavbu

Zadání nechává jazyk a technologii rozhraní na staviteli. Tento plán je volí takto:

| Oblast | Volba | Důvod |
| --- | --- | --- |
| Jazyk | Swift 6 | Nativní jazyk všech tří platforem, přímý přístup k CryptoKitu, CloudKitu, AVFoundation a PDFKitu |
| Rozhraní | SwiftUI, jedna sdílená kódová základna pro iPhone, iPad a Mac | Rozvržení podle šířky okna je v zadání; systémové prvky tam, kde SwiftUI nestačí (přehrávač, PDF) |
| Struktura | Swift balíčky pro jádro, tenké aplikační cíle nad nimi | Šifrování a synchronizace jdou testovat bez spouštění aplikace |
| Argon2id | [Swift-Sodium](https://github.com/jedisct1/swift-sodium) 0.11.0 | CryptoKit Argon2id nenabízí; přesný podpis volání je potřeba ověřit při zahájení fáze 1 |
| Testy | Swift Testing, `swift test` | Součást toolchainu |

## Fáze

| Fáze | Co vznikne | Hotovo, když |
| --- | --- | --- |
| 0. Pokusy předem | Zahazovací prototypy pěti rizik ze zadání | Ke každému riziku je zapsaný výsledek a rozhodnutí, jestli platí hlavní, nebo náhradní řešení |
| 1. Šifrovací jádro | Balíček `SealedSealCore`: klíče, zabalení heslem a obnovovacím klíčem, šifrování souborů po kouscích, šifrování katalogu | Projdou testy včetně pevných testovacích vektorů formátu |
| 2. Lokální úložiště | Katalog v lokální databázi, šifrovaná mezipaměť kousků, připínání a uvolňování | Jde vložit soubor, zavřít aplikaci a znovu ho přečíst bez sítě |
| 3. Synchronizace | Přenos katalogu, kousků a náhledů přes soukromou CloudKit databázi, navazování přerušených přenosů | Dvě zařízení se shodnou na obsahu i po přerušení sítě a po plném úložišti |
| 4. Trezor a zámek | Založení trezoru, heslo, obnovovací klíč, Klíčenka s biometrií, automatické zamykání, zamlžení okna, blokace při sdílení obrazu a zvuku | Projde ruční scénář: založit, zamknout, odemknout biometrií, přidat druhé zařízení heslem, obnovit klíčem |
| 5. Procházení a soubory | Složky, seznam a mřížka, vložení, export, koš, stavy položek | Odpovídá návrhům obrazovek pro Mac i úzké okno |
| 6. Prohlížeče | Fotky, PDF, TXT, video s přetáčením a celou obrazovkou | Nic se nezapíše na disk v čitelné podobě; video se přehraje i jen z iCloudu |
| 7. Dokončení | Nastavení, lokalizace EN a CS, zbývající obrazovky, příprava pro App Store | Aplikace projde kontrolou podle zadání bod po bodu |

Fáze 2 až 7 dostanou vlastní prováděcí plán vždy před zahájením, protože závisí na výsledcích fáze 0.

## Fáze 0: pokusy předem

Prototypy se nepřebírají do aplikace. Výsledek každého se zapíše do `docs/pokusy/<nazev>.md`.

| Pokus | Co vyzkoušet | Úspěch | Když to nevyjde |
| --- | --- | --- | --- |
| Video po kouscích | MP4 a MOV o velikosti 2 GB, šifrované po kouscích, přehrávané systémovým přehrávačem; přetáčení na náhodná místa; video lokálně i jen v iCloudu | Přehrávání začne do 3 sekund a přetočení naběhne do 3 sekund | Video se před přehráním stáhne celé |
| Přenos gigabajtů | Nahrání a stažení 5 GB po kouscích přes CloudKit; přerušení sítě, přechod aplikace do pozadí, plné iCloud úložiště | Přenos po každém přerušení naváže a nic se neztratí | Menší kousky, nahrávání jen v popředí |
| První synchronizace | Katalog s 10 000 položkami a náhledy na novém zařízení | Katalog je procházitelný do 1 minuty | Katalog po dávkách, náhledy na vyžádání |
| Sdílení obrazu a zvuku | iPhone, iPad a Mac s AirPlay, zrcadlením a nahráváním obrazovky; rozpoznání cíle zvuku | Aplikace stav pozná před odemčením i během přehrávání | Na Macu pevně nastavený výstup zvuku |
| Zamlžení na Macu | Jestli se zamlžení projeví i v náhledech Mission Control | Obsah není v náhledu čitelný | Zamknout hned při ztrátě fokusu |

Časové hranice u úspěchu jsou pracovní odhad, ne požadavek ze zadání.

## Pořadí

Fáze 0 a 1 na sobě nezávisí a jdou dělat souběžně. Fáze 2 potřebuje fázi 1. Fáze 3 potřebuje fázi 2 a výsledky pokusů s přenosem a první synchronizací. Fáze 6 potřebuje výsledek pokusu s videem.
