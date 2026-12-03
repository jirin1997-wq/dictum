# Dictum

Diktování do libovolné aplikace a zapisovatel schůzek pro macOS. Všechno běží na Macu: přepis řeči (Whisper),
rozpoznání mluvčích, a volitelně souhrny přes lokální model v Ollamě. Nahrávky ani přepisy se nikam neodesílají.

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
3. Povol mikrofon, Zpřístupnění a Nahrávání obrazovky a systémového zvuku.
4. Souhrny: Dictum pár minut po prvním spuštění samo nainstaluje [Ollamu](https://ollama.com) do `~/Applications`
   (ověří její podpis) a stáhne model gemma3:4b (asi 3,3 GB). Ne během schůzky ani přes mobilní data.
   Vypnout jde v Nastavení → Propojení → „Automaticky nainstalovat Ollamu a stáhnout model“.

Podrobně v [docs/INSTALACE.txt](docs/INSTALACE.txt). Aktualizace nabídne Dictum samo (Nastavení → Obecné → Aktualizace).

## Sestavení ze zdrojů

Potřeba macOS 14+, Apple Silicon a Command Line Tools.

```bash
DEVELOPER_DIR=/Library/Developer/CommandLineTools swift build
DICTUM_SELFTEST=1 .build/debug/Dictum      # self-test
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
