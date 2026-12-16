# Jak náročný je Dictum (řádky `[výkon]`)

Dictum jednou za minutu zapíše do `~/Library/Application Support/Dictum/diagnostics.log` řádek `[výkon]`,
pokud právě nahrává, zpřesňuje přepis, dělá souhrn, diktuje nebo běží hromadná úprava schůzek.
Když nic z toho neběží, zapíše ho jen tehdy, když proces za minutu spotřeboval aspoň 5 % jednoho jádra.

Příklad:

```
2026-12-04 10:15:40.120 [výkon] CPU 152 % za 60 s · paměť 410 MB (footprint 520 MB) · vlákna 41 · teplota normální
  · nahrávání=ano zpřesňování=0 souhrny=0 diktování=ne dávky=0
  · živý přepis 60 s zvuku za 30.0 s (RTF 0.50, úseků 9, nedokončeno 0)
  · diarizace 4× 12.5 s (nedokončeno 2, vynecháno 3)
```

(V logu je to jeden řádek, tady je zalomený.)

## Co znamenají jednotlivé části

| Část | Význam | Kdy je to špatně |
|---|---|---|
| `CPU 152 % za 60 s` | Čas procesoru Dictum (uživatelský + systémový) za poslední interval. 100 % = jedno jádro plně vytížené. | Trvale nad 200–300 % během nahrávání. Pozor: práce na Neural Engine a GPU (Whisper, FluidAudio) se sem nepočítá, takže skutečná zátěž Macu může být vyšší. |
| `paměť … MB (footprint … MB)` | Rezidentní paměť a „footprint“ (to, co ukazuje Monitor aktivity jako Paměť). | Footprint roste celou schůzku a neklesá. |
| `vlákna` | Počet vláken procesu. | Rychle roste – hromadí se práce, která nestíhá. |
| `teplota` | `ProcessInfo.thermalState` Macu: normální / zvýšená / vysoká / kritická. | „vysoká“ nebo „kritická“: macOS už brzdí procesor. |
| `nahrávání=… zpřesňování=… souhrny=…` | Co v tu chvíli běží (zpřesňování a souhrny = počet schůzek ve frontě nebo v práci). | Nahrávání souběžně se zpřesňováním by se už nemělo stávat (viz níže). |
| `živý přepis X s zvuku za Y s (RTF …)` | Kolik zvuku živý přepis za minutu zpracoval a jak dlouho na tom model počítal. RTF = Y / X. | RTF blízko 1 nebo víc: přepis nestíhá a text se opožďuje. `nedokončeno` = úseky, které nedoběhly do 60 s. |
| `diarizace N× … s` | Rozpoznávání hlasů během nahrávání (kdo mluví): počet volání a jejich celkový čas. | `nedokončeno` > 0: model nestíhá; po dvou za sebou se živá diarizace na 5 minut vypne (`vynecháno`), popisky mluvčích jsou zatím odhadem a opraví je zpřesnění. |
| `zpřesnění X s zvuku za Y s` | Druhý, přesný průchod po schůzce. | RTF nad ~0.5 znamená, že hodinová schůzka se zpřesňuje přes půl hodiny. |

Další řádky, které k tomu patří:

- `[zátah] hlavní vlákno nereaguje N s` – okno a ovládání bylo N sekund zamrzlé.
- `[přepis] … nedokončen do 20/60 s, přeskočeno` – jednotlivý výpočet modelu nedoběhl včas.
- `[zvuk] systémový zvuk vynechal X s` – macOS nestihl dodat zvuk z druhé strany hovoru (typicky při přetížení).
- `[výkon] odloženo na konec nahrávání: …` a `[přepis] zpřesnění počká na konec nahrávání` – těžká práce čeká, až skončí nahrávání.

## Co aplikace během nahrávání dělá

1. Každých 6 s vezme nový zvuk z mikrofonu a ze systému, zapíše ho na disk (`.mic.part` / `.system.part`) a předá ho
   živému přepisu.
2. Živý přepis pouští Whisper (výchozí model „large-v3 turbo“, 1,5 GB) na úseky zvuku obou stran.
3. U druhé strany (a u mikrofonu, když je uložený hlasový profil) pouští diarizaci FluidAudio, aby určil, kdo mluví.
4. Každých 6 s přepíše soubor přepisu a okno ho načte znovu, když se změnil.
5. Po skončení se ve frontě spustí zpřesnění: celé nahrávání znovu přes Whisper + rozpoznání mluvčích.

Whisper je sdílený: živý přepis i zpřesnění čekají na stejný model. Když běžely souběžně (3. 12. 2026 v 15:46 –
zpřesňování 49min schůzky během nového nahrávání), živý přepis nestíhal, diarizace 40× nedoběhla, okno zamrzalo
a aplikace v 16:11 spadla.

## Co už je zavedeno (verze s tímto souborem)

- Zpřesnění nikdy neběží během nahrávání; rozběhnuté se při startu nahrávání přeruší (nejpozději do 1 s přestane
  čekat a nespustí další krok) a po nahrávání se spustí znovu. Výpočet rozpoznání mluvčích, který už běží, zrušit
  nejde: dokončí se na pozadí, ale jeho výsledek se zahodí a druhý pokus se už nespouští.
  Zpřesnění běží jedno po druhém, ne několik naráz. Po „Pokračovat“ se první část zvlášť nezpřesňuje – zpřesní se
  až celá spojená schůzka.
- Pojmenování schůzky jazykovým modelem po zpřesnění také čeká na konec nahrávání.
- Automatické souhrny čekají na konec nahrávání.
- Živá diarizace se po dvou nedokončených voláních na 5 minut vypne a nikdy neběží dvakrát současně.
- Fronta živého přepisu nenarůstá: když předchozí úsek ještě čeká, nový tik další nepřidá (zvuk se jen přidá k čekajícímu).
- Živý Whisper nikdy neběží dvakrát současně: když volání nestihlo 60 s a pořád běží, další zvuk počká na příští tik
  (v řádku `[výkon]` jako `čekalo N×`, v logu jednou `[přepis] živý přepis čeká na předchozí úsek`).
- Nahromaděný zvuk jde do Whisperu po kusech nejvýš 25 s (dřív jeden kus přes minutu, který se pak přepisoval
  znovu po polovinách až osminách).
- Zvuk se během nahrávání drží na disku, ne v paměti (dřív 350 MB na kanál u 90min schůzky).
- Načtení WAV pro zpřesnění a složení WAV po skončení běží mimo hlavní vlákno.
- Přepis se na disk zapíše jen tehdy, když přibyl text, a okno ho za nahrávání načte jen po takové změně (dřív
  každých 6 s, i v tichu); animace vlnky při nahrávání běží 12× za sekundu místo 30×.
- Kontrola „reproduktory v mikrofonu“ (`BleedGate.analyse`) a test tichého systémového zvuku běží při zpřesnění
  mimo hlavní vlákno.
- Hledání ozvěny v přepisu (běží při každém zápisu, tj. každých 6 s) už nestaví množiny slov O(n²).
- Aplikace se instaluje jako release build (`scripts/make-app.sh`, od 2026-12-11). Do té doby to byl debug build bez
  optimalizací, takže Swift části WhisperKitu, FluidAudia (diarizace) a vlastní zvukové smyčky běžely mnohonásobně
  pomaleji. Debug jen pro vývoj: `DICTUM_BUILD_CONFIG=debug scripts/make-app.sh`.
- Automatické zpřesnění a souhrn čekají, dokud je tlak na paměť aspoň 2 minuty normální (`LoadGovernor.calmNeeded`),
  nejvýš 30 minut. Dřív je pustilo první minutové „normální“ čtení.
- Automatické zpřesnění běží s prioritou `.background` (úsporná jádra, I/O se brzdí). Zpřesnění spuštěné ručně
  zůstává na `.utility`.
- Každé volání Whisperu při zpřesnění stojí asi 0,8 s bez ohledu na délku úseku. Počet úseků je v logu jako
  `[přepis] zpřesnění systém: úseků N`. Spojování tahů přes pauzy zatím ne: zhoršilo by mazání ozvěny.
- Videa čekají i na zpřesnění a souhrn schůzky, ne jen na nahrávání a diktát.
- `BleedGate` počítá hladiny a korelace přes Accelerate (vDSP).

## Tři další opatření podle toho, co ukážou řádky `[výkon]`

1. **Menší model Whisperu pro živý přepis.** Živý text je jen náhled – zpřesnění ho po schůzce přepíše přesným
   modelem. Kdyby `živý přepis … RTF` bylo trvale nad ~0.5 nebo CPU/teplota vysoké, nabízí se pro živý přepis
   „Vyvážený (632 MB)“ nebo „Rychlý (216 MB)“ a velký model nechat jen pro zpřesnění. Vyžaduje mít dva modely
   v paměti (asi +0,3–0,7 GB), takže to dává smysl jen při potvrzené zátěži.
2. **Delší interval živých úseků.** Dnes se zvuk předává každých 6 s; 10–15 s by snížilo počet volání modelu
   i diarizace zhruba na polovinu za cenu pozdějšího zobrazení textu. Stačí změnit `chunkInterval` v `Notetaker`.
3. **Živá diarizace jen tam, kde je potřeba.** Během hovoru přes Teams známe mluvčího z Teams (SpeakingWatch) a po
   schůzce určí mluvčí zpřesnění. Pokud `diarizace … s` tvoří velkou část minuty, lze živou diarizaci druhé strany
   vypnout úplně (nebo ji pouštět jen na každý druhý úsek) a popisky nechat na zpřesnění.

## Snímky sdílené obrazovky (od 16. 12. 2026)

Během nahrávání `ScreenWatch` (MeetingScreens.swift) každé 2 s vezme okno hovoru (Teams, Zoom) zmenšené na 320 px
a porovná ho s minulým vzorkem (64×36 bodů, stejné prahy jako u slidů videí). Text čte (Vision, asi 100 ms na
snímek 1080p) jen když se obrazovka zastavila na něčem novém; plný snímek uloží jen když na něm je text, který
nejsou jména lidí. Nejvýš jeden snímek za 8 s a 150 za schůzku. Horký Mac nebo úsporný režim: jen každý třetí
vzorek. Seznam oken se obnovuje každých 10 s. Přehled za schůzku je v logu:

```
grep "\[obrazovka\]" ~/Library/Application\ Support/Dictum/diagnostics.log | tail -n 20
```

Řádek `konec: vzorků N, čteno N, odmítnuto N, uloženo N` ukáže, kolikrát se četl text a kolik snímků zůstalo.

## Jak to sledovat

```
grep "\[výkon\]\|\[zátah\]" ~/Library/Application\ Support/Dictum/diagnostics.log | tail -n 60
```

Porovnej minuty s nahráváním (`nahrávání=ano`) a bez něj, a hledej souvislost mezi vysokým CPU, `RTF` a řádky `[zátah]`.
