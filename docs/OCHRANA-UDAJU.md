# Zásady ochrany osobních údajů – Dictum

Webová verze: https://jirin1997-wq.github.io/privacy.html

Platné od: 5. 12. 2026

## 1. Kdo údaje zpracovává

Správcem osobních údajů je **Dictum** (dále „my“). Kontakt pro otázky k osobním údajům: **jiri.n.1997@gmail.com**.

## 2. Co Dictum dělá s tvými nahrávkami

Diktování, nahrávky schůzek, přepisy, souhrny, poznámky a nastavení se zpracovávají a ukládají jen v tvém Macu.
Neodesíláme je nám ani nikomu jinému. Výjimky jsou jen tyto:

- pokud si sám zapneš **Claude** (Nastavení → Propojení) a nepoužíváš lokální model, posílá Dictum společnosti
  Anthropic přímo z tvého Macu text potřebný pro danou funkci: přepis schůzky, tvé poznámky a jména účastníků
  a mluvčích (souhrn a název schůzky), výpisy ze všech schůzek (dotaz napříč schůzkami), text, který označíš v jiné
  aplikaci (úpravy textu jako „Formálněji“ nebo „Přeložit“), a tvé křestní jméno z účtu macOS. Požadavky jdou buď
  přes tvé předplatné v Claude Code, nebo přes tvůj API klíč, a řídí se podmínkami Anthropicu. Přepisy obsahují
  i to, co řekli ostatní účastníci schůzky. Anthropic není náš zpracovatel; používáš ho na základě vlastní smlouvy
  s ním;
- pokud si sám přidáš Dictum jako **konektor do Claude Desktop nebo Claude Code**, může Claude na tvůj pokyn číst
  tvé schůzky (přepisy, poznámky, účastníky, souhrny) a poslední diktáty a ukládat do Dicta souhrny. Tato data pak
  zpracovává Anthropic v rámci tvého účtu Claude a podle jeho podmínek; Dictum samo nic neodesílá;
- pokud si zapneš **kalendář**, Dictum z něj čte názvy, časy a odkazy na online schůzky dnešních událostí, aby
  pojmenovalo nahrávku. Do kalendáře nic neposílá. Kalendář macOS se čte jen v Macu. U Outlooku (Microsoft 365) se
  přihlašuješ zvlášť a Dictu povolíš jen čtení kalendáře (Calendars.Read); přihlašovací token zůstává v Klíčence
  macOS. U odkazu ICS si Dictum kalendář stahuje ze zadané adresy. Toto přihlášení není přihlášení k účtu Dictum;
- pokud nám sám pošleš **zpětnou vazbu** z aplikace, odešle se text, který napíšeš (a co do něj vložíš, třeba
  kontakt pro odpověď), nepovinné jméno, pokud ho vyplníš, a anonymizovaná diagnostika, pokud ji zaškrtneš
  (viz bod 3);
- při **stahování a aktualizaci** se Dictum připojuje k serverům třetích stran: kontroluje a stahuje nové verze
  aplikace z GitHubu (a v nečinnosti je samo instaluje), při prvním použití stahuje modely pro přepis a rozpoznání
  mluvčích z Hugging Face a, pokud to nevypneš v Nastavení, stahuje lokální jazykový model Ollama z ollama.com,
  GitHubu a registru Ollamy. Tyto požadavky neobsahují tvoje nahrávky ani údaje o účtu; daný server ale technicky
  vidí tvou IP adresu.

## 3. Jaké osobní údaje zpracováváme

Pro používání Dicta je potřeba účet. Při přihlášení a používání aplikace ukládáme:

| Údaj | Odkud | Proč |
| --- | --- | --- |
| E-mailová adresa | od poskytovatele přihlášení (nyní Google; později případně i Microsoft nebo Facebook) | identifikace účtu, případná komunikace k účtu; marketing jen se souhlasem |
| Jméno | od poskytovatele přihlášení | oslovení, správa účtu |
| Poskytovatel přihlášení | od Supabase Auth | správa účtu |
| Verze aplikace | z aplikace | podpora a kompatibilita |
| Čas registrace a posledního spuštění | z aplikace a Supabase Auth | správa účtu, přehled o používání |
| Marketingový souhlas: aktuální stav, čas a verze textu | tvoje volba | evidence souhlasu |
| Historie souhlasů: každé udělení i odvolání, přesný zobrazený text, čas, verze aplikace | tvoje volba | doložení souhlasu a jeho odvolání |

Mimo účet (jen když tyto funkce použiješ):

| Údaj | Odkud | Proč |
| --- | --- | --- |
| Zpětná vazba: text zprávy, typ (chyba, nápad, jiné), nepovinné jméno, verze aplikace a macOS, čas a náhodný identifikátor zprávy | ty, v okně „Napsat zpětnou vazbu“ | oprava chyb, vývoj aplikace; odpověď jen pokud do zprávy napíšeš kontakt |
| Diagnostika ke zpětné vazbě: konec technického logu (nejvýš 150 řádků), ze kterého aplikace odstraní názvy schůzek, okna Teams, e-mailové adresy, jméno uživatele macOS a diktovaný text; ojediněle v ní může zůstat jméno nebo název souboru z chybové hlášky. Před odesláním si ji můžeš celou prohlédnout. | jen když zaškrtneš „Přiložit diagnostiku“ | hledání chyb |
| IP adresa při kontrole a stahování aktualizací a modelů (požadavky neobsahují údaje o tobě ani o účtu) | technicky z připojení ke GitHubu, Hugging Face a Ollamě | stažení aplikace, modelů a nových verzí |

Supabase Auth navíc vede technické údaje o přihlášení: identifikátor účtu u poskytovatele, profil od poskytovatele
(jméno, e-mail, odkaz na profilovou fotku), časy přihlášení, IP adresu a identifikaci aplikace (User-Agent)
u přihlášení a relací a obnovovací tokeny. Od poskytovatele přihlášení nežádáme víc než e-mail, jméno a základní
profil.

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

### Údaje od Googlu

Při přihlášení přes Google dostává Dictum od Googlu jen e-mail, jméno a základní profil (rozsahy `openid`, `email`,
`profile`). Používáme je jen k vytvoření a správě účtu podle tabulky výše, nepředáváme je dalším stranám (kromě
zpracovatelů v bodě 5) a nepoužíváme je k reklamě. Nakládání s údaji z Google API se řídí zásadami
[Google API Services User Data Policy](https://developers.google.com/terms/api-services-user-data-policy), včetně
požadavků na omezené použití (Limited Use).

## 5. Zpracovatelé a příjemci

- **Supabase** (Supabase Inc.) – databáze a přihlašování; data jsou uložena v datacentru v EU (Frankfurt, Německo).
  Supabase zpracovává údaje jako náš zpracovatel podle své smlouvy o zpracování osobních údajů (DPA).
- **Poskytovatelé přihlášení** – přihlášení nyní probíhá přes Google. Microsoft a Facebook (Meta) můžeme zapnout
  později. Přihlášení probíhá na stránkách poskytovatele podle jeho zásad ochrany soukromí; od něj dostáváme jen
  údaje uvedené výše.
- **GitHub** (GitHub, Inc., USA) – zpětná vazba se ukládá jako záznam (issue) v neveřejném repozitáři na GitHubu;
  ze stránky vydání na GitHubu si Dictum také stahuje informaci o nové verzi. Předání do USA je kryto rámcem
  EU–US Data Privacy Framework a standardními smluvními doložkami.
- **Služba pro rozesílání e-mailů**: zatím žádnou nepoužíváme. Pokud ji pro marketing začneme používat, uvedeme ji
  zde; dostane jen adresy se souhlasem.

Údaje neprodáváme a nepředáváme dalším stranám pro jejich vlastní marketing. Někteří zpracovatelé mohou mít sídlo
mimo EU (např. v USA); předání je pak kryto standardními smluvními doložkami nebo rámcem EU–US Data Privacy Framework.

### Web Dicta

Web Dicta běží na GitHub Pages (GitHub, Inc.). Nepoužívá cookies, analytické nástroje ani reklamní sledování. GitHub
může podle svých vlastních podmínek vést technické záznamy o přístupech, včetně IP adresy.

## 6. Jak dlouho údaje uchováváme

- **Účet a profil**: po dobu existence účtu. Po smazání účtu se profil smaže okamžitě.
- **Marketingový souhlas**: do jeho odvolání nebo smazání účtu.
- **Historie souhlasů**: po dobu existence účtu; smazáním účtu se smaže také.
- **Zpětná vazba**: do vyřízení a nejdéle 2 roky; starší záznamy mažeme ručně nejméně jednou ročně. O dřívější
  smazání můžeš požádat na **jiri.n.1997@gmail.com**. (Smazání účtu v aplikaci zpětnou vazbu nemaže, není s účtem
  propojená. Kopie odeslané zprávy zůstává ve tvém Macu ve složce aplikace.)
- **Neaktivní účty**: účty, které se 3 roky nespustily, mažeme nejméně jednou ročně.
- Záložní kopie databáze u Supabase se přepisují v řádu dnů.

## 7. Tvoje práva

Máš právo:

- **odvolat souhlas** s marketingem kdykoli: v aplikaci v **Nastavení → Účet** (vypnutím přepínače) nebo odkazem
  v každém marketingovém e-mailu. Odvolání nemá vliv na zákonnost zpracování před ním;
- **smazat účet**: v aplikaci v **Nastavení → Účet → Smazat účet**. Smaže se účet, profil a historie souhlasů
  v Supabase. Nahrávky a přepisy ve tvém Macu zůstanou;
- na **přístup** k údajům, jejich **opravu**, **omezení zpracování**, **přenositelnost** a **vznést námitku**
  proti zpracování na základě oprávněného zájmu – stačí napsat na **jiri.n.1997@gmail.com**;
- podat **stížnost** u Úřadu pro ochranu osobních údajů (www.uoou.gov.cz), Pplk. Sochora 27, 170 00 Praha 7.

## 8. Zabezpečení

Komunikace se Supabase je šifrovaná (HTTPS). Každý uživatel vidí a mění jen své vlastní záznamy (row level security).
V Macu je přihlášení uložené v Klíčence macOS. Zpětná vazba se odesílá šifrovaně (HTTPS) do neveřejného repozitáře
na GitHubu. Přístupový klíč k němu je součástí aplikace, proto do zpětné vazby nepiš citlivé údaje. Aplikace nemá
přístup k heslu tvého účtu u Googlu (ani u Microsoftu či Facebooku, pokud je později zapneme).

## 9. Změny zásad

Tyto zásady můžeme aktualizovat. O podstatných změnách tě informujeme v aplikaci. Změní-li se text marketingového
souhlasu, požádáme o souhlas znovu.

## 10. Kontakt

**Dictum**, e-mail **jiri.n.1997@gmail.com**.
