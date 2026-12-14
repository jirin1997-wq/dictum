# Dictum

Diktování do libovolné aplikace a zapisovatel schůzek pro macOS. Všechno běží na Macu: přepis řeči (Whisper),
rozpoznání mluvčích, a volitelně souhrny přes lokální model v Ollamě. Nahrávky ani přepisy se nikam neodesílají.
Při prvním spuštění je potřeba se přihlásit (Google, Microsoft nebo Facebook), viz [Účet](#účet-a-osobní-údaje).

## Co umí

- **Diktování:** podrž klávesu, mluv, text se vloží do aktivní aplikace. Česky i anglicky.
- **Notetaker:** pozná hovor v Teams, nahraje obě strany, přepíše je s mluvčími a sám se zastaví, když hovor skončí
  (s tlačítkem „Pokračovat“, kdyby ještě nekončil).
- **Mluvčí:** učí se hlasy, pojmenuje lidi z dřívějších schůzek, odliší ozvěnu z reproduktoru.
- **Souhrny a názvy:** přes Ollamu (gemma3:4b) na Macu, název schůzky z kalendáře Outlooku nebo ze souhrnu.
- **Hledání** napříč schůzkami a konektor pro Claude (MCP).
- **Zpětná vazba** přímo v aplikaci (levý panel nebo menu lišta), volitelně s anonymizovanou diagnostikou.

## Instalace

1. Stáhni `Dictum-<verze>.dmg` z [Releases](../../releases/latest) a přetáhni Dictum do Aplikací.
2. Při prvním spuštění: Nastavení systému → Soukromí a zabezpečení → „Přesto otevřít“ (aplikace není z App Storu).
3. Přihlas se přes Google, Microsoft nebo Facebook (jen poprvé, potřebuje internet; potom Dictum funguje i offline).
   Souhlas se zasíláním novinek e-mailem je nepovinný.
4. Povol mikrofon, Zpřístupnění a Nahrávání obrazovky a systémového zvuku.
5. Souhrny: Dictum pár minut po prvním spuštění samo nainstaluje [Ollamu](https://ollama.com) do `~/Applications`
   (ověří její podpis) a stáhne model gemma3:4b (asi 3,3 GB). Ne během schůzky ani přes mobilní data.
   Vypnout jde v Nastavení → Propojení → „Automaticky nainstalovat Ollamu a stáhnout model“.

Podrobně v [docs/INSTALACE.txt](docs/INSTALACE.txt). Aktualizace nabídne Dictum samo (Nastavení → Obecné → Aktualizace).

## Účet a osobní údaje

Dictum vyžaduje přihlášení přes [Supabase Auth](https://supabase.com/docs/guides/auth) (Google, Microsoft, Facebook).
Do Supabase (projekt v EU, Frankfurt) se ukládá jen:

- **profil** (`public.profiles`): e-mail, jméno, poskytovatel přihlášení, verze aplikace, čas registrace a posledního
  spuštění, aktuální marketingový souhlas a verze jeho textu;
- **historie souhlasů** (`public.consent_log`): každé udělení i odvolání s přesným zobrazeným textem a časem.

Nahrávky, přepisy, souhrny ani nastavení se neodesílají. V Macu zůstává v Klíčence obnovovací token přihlášení
(položka `supabase-session`), přístupový token jen v paměti. Odhlásit se, změnit souhlas nebo smazat účet jde
v Nastavení → Účet. Schéma databáze je v [supabase/schema.sql](supabase/schema.sql), zásady ochrany osobních údajů
v [docs/OCHRANA-UDAJU.md](docs/OCHRANA-UDAJU.md).

Adresa projektu a publishable klíč jsou v Info.plist (`DictumSupabaseURL`, `DictumSupabaseKey`), oba jsou veřejné.
Přihlášení se vyžaduje jen v zabalené aplikaci (`Dictum.app`). Holý binární soubor ze `swift build` (má stejný
Info.plist) se nepřihlašuje, nečte Klíčenku a nevolá Supabase; stejně tak sestavení bez klíčů, self-test, rendery,
eval a konektor `--mcp`.

Odpověď na souhlas zadaná bez internetu čeká v Macu a odešle se, jakmile je připojení (i po odhlášení až při dalším
přihlášení téhož uživatele). Stav souhlasu v Nastavení se při každém spuštění srovná se Supabase, takže se projeví
i změna z jiného Macu nebo odhlášení odkazem v e-mailu. Při změně textu souhlasu (`ConsentText.version`) se udělený
souhlas zeptá znovu.

## Sestavení ze zdrojů

Potřeba macOS 14+, Apple Silicon a Command Line Tools.

```bash
DEVELOPER_DIR=/Library/Developer/CommandLineTools swift build -c release
DICTUM_SELFTEST=1 .build/release/Dictum    # self-test (make-app.sh ships the release build)
scripts/make-cert.sh                        # jednou: podpisový certifikát, aby macOS držel oprávnění
scripts/make-app.sh --install               # build/Dictum.app → ~/Applications
scripts/make-dmg.sh                         # build/Dictum-<verze>.dmg
scripts/release.sh 0.2 "Co je nového"       # nové vydání na GitHubu (gh auth login)
```

Vydání musí být vždy podepsaná stejným certifikátem: aktualizace v aplikaci jinak novou verzi odmítne.

Zpětná vazba chodí jako issues do soukromého repozitáře (`DictumFeedbackEndpoint` v Info.plist). Token s právem
jen na Issues je uložený v Klíčence (`security add-generic-password -U -a dictum -s dictum-feedback-token -w`)
a `make-app.sh` ho vloží až do sestavené aplikace. Bez něj se zprávy drží v `feedback/outbox` a odešlou se z další
verze, která token má.

## Licence a třetí strany

- Dictum: [MIT](LICENSE).
- [WhisperKit](https://github.com/argmaxinc/WhisperKit) (MIT), [FluidAudio](https://github.com/FluidInference/FluidAudio)
  v0.18.3 ve složce `Vendor/` (Apache 2.0).
- Písma Inter, Geist a Figtree (SIL Open Font License).
