# Zásady ochrany osobních údajů – Dictum

> **Návrh.** Údaje v hranatých závorkách je potřeba doplnit před vydáním: **[SPRÁVCE]** (jméno nebo název, IČO
> a adresa správce) a **[KONTAKTNÍ E-MAIL]**. Stejné zástupné texty jsou v aplikaci na jednom místě
> (`PrivacyContact` v `Sources/Dictum/Account.swift`). Dál je potřeba rozhodnout nebo ověřit body označené
> [DATUM ÚČINNOSTI], [DOBA …], [NÁZEV SLUŽBY …] a [OVĚŘIT …].

Platné od: [DATUM ÚČINNOSTI]

## 1. Kdo údaje zpracovává

Správcem osobních údajů je **[SPRÁVCE]** (dále „my“). Kontakt pro otázky k osobním údajům: **[KONTAKTNÍ E-MAIL]**.

## 2. Co Dictum dělá s tvými nahrávkami

Diktování, nahrávky schůzek, přepisy, souhrny, poznámky a nastavení se zpracovávají a ukládají jen v tvém Macu.
Neodesíláme je nám ani nikomu jinému. Výjimky jsou jen tyto:

- pokud si sám zapneš souhrny přes Claude API nebo napojení na kalendář, posílá Dictum potřebná data přímo těmto
  službám podle jejich podmínek;
- pokud nám sám pošleš **zpětnou vazbu** z aplikace, odešle se text, který napíšeš (a co do něj vložíš), případně
  jméno a kontakt, pokud je vyplníš, a anonymizovaná diagnostika, pokud ji zaškrtneš (viz bod 3);
- při **kontrole aktualizací** se Dictum ptá serveru GitHub na nejnovější verzi (viz bod 3).

## 3. Jaké osobní údaje zpracováváme

Pro používání Dicta je potřeba účet. Při přihlášení a používání aplikace ukládáme:

| Údaj | Odkud | Proč |
| --- | --- | --- |
| E-mailová adresa | od poskytovatele přihlášení (Google, Microsoft, Facebook) | identifikace účtu, případná komunikace k účtu; marketing jen se souhlasem |
| Jméno | od poskytovatele přihlášení | oslovení, správa účtu |
| Poskytovatel přihlášení | od Supabase Auth | správa účtu |
| Verze aplikace | z aplikace | podpora a kompatibilita |
| Čas registrace a posledního spuštění | z aplikace a Supabase Auth | správa účtu, přehled o používání |
| Marketingový souhlas: aktuální stav, čas a verze textu | tvoje volba | evidence souhlasu |
| Historie souhlasů: každé udělení i odvolání, přesný zobrazený text, čas, verze aplikace | tvoje volba | doložení souhlasu a jeho odvolání |

Mimo účet (jen když tyto funkce použiješ):

| Údaj | Odkud | Proč |
| --- | --- | --- |
| Zpětná vazba: text zprávy, typ (chyba, nápad, jiné), nepovinné jméno a kontakt, verze aplikace a macOS, čas | ty, v okně „Napsat zpětnou vazbu“ | odpověď na dotaz, oprava chyb, vývoj aplikace |
| Diagnostika ke zpětné vazbě: konec technického logu bez názvů schůzek, jmen, e-mailů a diktovaného textu | jen když zaškrtneš „Přiložit diagnostiku“ | hledání chyb |
| IP adresa při kontrole aktualizací (dotaz neobsahuje údaje o tobě ani o účtu) | technicky z připojení k GitHubu | nabídnutí nové verze |

Supabase Auth navíc vede technické údaje o přihlášení (např. identifikátor účtu u poskytovatele, časy přihlášení,
obnovovací tokeny). Od poskytovatele přihlášení nežádáme víc než e-mail, jméno a základní profil.

## 4. Účel a právní základ

- **Účet a jeho správa** (přihlášení, profil, verze aplikace, časy spuštění): plnění smlouvy, tedy poskytnutí
  aplikace podle podmínek užívání (čl. 6 odst. 1 písm. b) GDPR).
- **Zasílání marketingových sdělení e-mailem** o Dictu a souvisejících službách: tvůj **souhlas** (čl. 6 odst. 1
  písm. a) GDPR). Souhlas je nepovinný, ve výchozím stavu neudělený a Dictum funguje stejně i bez něj.
- **Zpětná vazba a diagnostika**: oprávněný zájem na vyřízení tvé zprávy a opravě chyb (čl. 6 odst. 1 písm. f)
  GDPR); odesíláš ji sám a dobrovolně.
- **Kontrola aktualizací**: oprávněný zájem na tom, aby aplikace byla aktuální a bezpečná (čl. 6 odst. 1 písm. f)
  GDPR).
- **Evidence souhlasů** (historie udělení a odvolání): splnění povinnosti doložit souhlas (čl. 7 odst. 1 GDPR)
  a oprávněný zájem na obraně právních nároků (čl. 6 odst. 1 písm. f) GDPR).

## 5. Zpracovatelé a příjemci

- **Supabase** (Supabase Inc.) – databáze a přihlašování; data jsou uložena v datacentru v EU (Frankfurt, Německo).
  Se Supabase je uzavřena smlouva o zpracování osobních údajů (DPA). [OVĚŘIT: DPA podepsaná v nastavení Supabase.]
- **Poskytovatelé přihlášení** – Google, Microsoft, Facebook (Meta). Přihlášení probíhá na jejich stránkách podle
  jejich zásad ochrany soukromí; od nich dostáváme jen údaje uvedené výše.
- **GitHub** (GitHub, Inc., USA) – zpětná vazba se ukládá jako záznam (issue) v neveřejném repozitáři na GitHubu;
  ze stránky vydání na GitHubu si Dictum také stahuje informaci o nové verzi. Předání do USA je kryto rámcem
  EU–US Data Privacy Framework a standardními smluvními doložkami. [OVĚŘIT]
- **Služba pro rozesílání e-mailů**, pokud ji budeme používat pro marketing: [NÁZEV SLUŽBY, pokud bude], jen pro
  adresy se souhlasem.

Údaje neprodáváme a nepředáváme dalším stranám pro jejich vlastní marketing. Někteří zpracovatelé mohou mít sídlo
mimo EU (např. v USA); předání je pak kryto standardními smluvními doložkami nebo rámcem EU–US Data Privacy Framework.
[OVĚŘIT u každého zpracovatele.]

## 6. Jak dlouho údaje uchováváme

- **Účet a profil**: po dobu existence účtu. Po smazání účtu se profil smaže okamžitě.
- **Marketingový souhlas**: do jeho odvolání nebo smazání účtu.
- **Historie souhlasů**: po dobu existence účtu; smazáním účtu se smaže také.
- **Zpětná vazba**: do vyřízení a nejdéle [DOBA, např. 2 roky], pak ji smažeme. O dřívější smazání můžeš požádat
  na **[KONTAKTNÍ E-MAIL]**. (Smazání účtu v aplikaci zpětnou vazbu nemaže, není s účtem propojená.)
- **Neaktivní účty**: [DOBA, např. 3 roky od posledního spuštění], poté je smažeme.
- Záložní kopie databáze u Supabase se přepisují v řádu dnů.

## 7. Tvoje práva

Máš právo:

- **odvolat souhlas** s marketingem kdykoli: v aplikaci v **Nastavení → Účet** (vypnutím přepínače) nebo odkazem
  v každém marketingovém e-mailu. Odvolání nemá vliv na zákonnost zpracování před ním;
- **smazat účet**: v aplikaci v **Nastavení → Účet → Smazat účet**. Smaže se účet, profil a historie souhlasů
  v Supabase. Nahrávky a přepisy ve tvém Macu zůstanou;
- na **přístup** k údajům, jejich **opravu**, **omezení zpracování**, **přenositelnost** a **vznést námitku**
  proti zpracování na základě oprávněného zájmu – stačí napsat na **[KONTAKTNÍ E-MAIL]**;
- podat **stížnost** u Úřadu pro ochranu osobních údajů (www.uoou.gov.cz), Pplk. Sochora 27, 170 00 Praha 7.

## 8. Zabezpečení

Komunikace se Supabase je šifrovaná (HTTPS). Každý uživatel vidí a mění jen své vlastní záznamy (row level security).
V Macu je přihlášení uložené v Klíčence macOS. Aplikace nemá přístup k heslu tvého účtu u Google, Microsoftu ani
Facebooku.

## 9. Změny zásad

Tyto zásady můžeme aktualizovat. O podstatných změnách tě informujeme v aplikaci. Změní-li se text marketingového
souhlasu, požádáme o souhlas znovu.

## 10. Kontakt

**[SPRÁVCE]**, e-mail **[KONTAKTNÍ E-MAIL]**.
