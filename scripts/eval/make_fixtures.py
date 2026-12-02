"""Builds evaluation recordings with known content from macOS text-to-speech (run inside the output folder).
Layout matches Dictum's meeting audio: 16 kHz, 16-bit, stereo, left = microphone, right = system audio."""
import json, struct, subprocess, wave, os

RATE = 16000

def speak(voice, text, name):
    path = f"{name}.wav"
    subprocess.run(["say", "-v", voice, "-o", path, "--data-format=LEI16@16000", text], check=True)
    with wave.open(path) as w:
        assert w.getframerate() == RATE and w.getnchannels() == 1
        data = w.readframes(w.getnframes())
    os.remove(path)
    return list(struct.unpack(f"<{len(data)//2}h", data))

def write_stereo(path, mic, system):
    n = max(len(mic), len(system))
    mic += [0] * (n - len(mic)); system += [0] * (n - len(system))
    frames = bytearray()
    for l, r in zip(mic, system):
        frames += struct.pack("<hh", l, r)
    with wave.open(path, "wb") as w:
        w.setnchannels(2); w.setsampwidth(2); w.setframerate(RATE); w.writeframes(bytes(frames))

ME, COLLEAGUE, REMOTE = "Zuzana", "Laura", "Simon"

# 1. The user's voice alone, for the voice profile (different text than the meetings).
profile_text = ("Dobrý den, tohle je ukázka mého hlasu pro aplikaci. Mluvím klidně a srozumitelně, "
                "aby si program zapamatoval, jak zním. Dnes je středa a venku je zataženo. "
                "Zítra mám několik schůzek a potřebuji si z nich udělat poznámky.")
write_stereo("profile.wav", speak(ME, profile_text, "p"), [])

# 2. One speaker, Czech, about 80 s: measures plain recognition accuracy.
mono_text = ("Dobrý den všem, začneme dnešní poradu k zákaznické kampani. Nejdřív projdeme výsledky z minulého týdne. "
             "Otevřenost e-mailů vzrostla o čtyři procenta a proklik zůstal na stejné úrovni. "
             "Největší problém vidím v segmentaci, protože část zákazníků dostává zprávy dvakrát. "
             "Potřebujeme upravit dotaz v databázi a vyřadit duplicitní kontakty. "
             "Druhý bod je příprava nové šablony pro věrnostní program. Grafika bude hotová ve čtvrtek. "
             "Texty prosím zkontrolujte do pátku, ať můžeme v pondělí spustit testovací rozesílku. "
             "Nakonec bych rád domluvil termín další schůzky. Navrhuji úterý v deset hodin dopoledne. "
             "Pokud někdo nemůže, napište mi to prosím ještě dnes. Děkuji a pojďme na první bod.")
write_stereo("mono.wav", speak(ME, mono_text, "m"), [])
json.dump({"turns": [{"speaker": "me", "text": mono_text}]}, open("mono.json", "w"), ensure_ascii=False, indent=1)

# 3. Conversation: the user and a colleague share the microphone, a remote English speaker is on system audio.
turns = [
    ("me", ME, "mic", "Ahoj, díky, že jste si našli čas. Dnes potřebujeme rozhodnout, kdy spustíme novou kampaň."),
    ("remote", REMOTE, "system", "Hello everyone. From my side the data export is ready and I can share the numbers today."),
    ("colleague", COLLEAGUE, "mic", "Já bych navrhovala počkat do příštího týdne, protože ještě nemáme schválené texty."),
    ("me", ME, "mic", "Rozumím. Kdy přesně budou texty hotové a kdo je má schválit?"),
    ("remote", REMOTE, "system", "The legal team needs two days. I will send them the final version tomorrow morning."),
    ("colleague", COLLEAGUE, "mic", "Dobře, tak já připravím segmenty a v pátek pošlu testovací rozesílku."),
    ("me", ME, "mic", "Výborně. Takže kampaň spustíme v pondělí ráno a ve středu se podíváme na první výsledky."),
    ("remote", REMOTE, "system", "Sounds good. I will prepare the dashboard so we can track the open rate."),
]
gap = [0] * int(0.7 * RATE)
mic, system, ref = [], [], []
for who, voice, channel, text in turns:
    audio = speak(voice, text, "t")
    position = max(len(mic), len(system))
    mic += [0] * (position - len(mic)); system += [0] * (position - len(system))
    (mic if channel == "mic" else system).extend(audio)
    ref.append({"speaker": who, "channel": channel, "start": position / RATE, "end": (position + len(audio)) / RATE, "text": text})
    (mic if channel == "mic" else system).extend(gap)
write_stereo("talk.wav", mic, system)
json.dump({"turns": ref}, open("talk.json", "w"), ensure_ascii=False, indent=1)

# 4. Short dictations in three languages, one second apart: the push-to-talk path.
phrases = [
    ("Zuzana", "Test jedna dva tři."),
    ("Zuzana", "Pošli mi prosím ten soubor."),
    ("Simon", "Please send me the file today."),
    ("Zuzana", "Zítra v deset mám schůzku."),
    ("Anna", "Ich komme morgen um zehn Uhr."),
    ("Zuzana", "Díky, ozvu se odpoledne."),
    ("Simon", "Sounds good, talk to you later."),
    ("Zuzana", "Ahoj."),
    ("Zuzana", "Potřebuju upravit dotaz v databázi."),
    ("Zuzana", "Dobře."),
]
mic, turns = [], []
for voice, text in phrases:
    mic += speak(voice, text, "f") + [0] * int(1.0 * RATE)
    turns.append({"speaker": "me", "text": text})
with wave.open("phrases.wav", "wb") as w:
    w.setnchannels(2); w.setsampwidth(2); w.setframerate(RATE)
    w.writeframes(b"".join(struct.pack("<hh", s, 0) for s in mic))
json.dump({"turns": turns}, open("phrases.json", "w"), ensure_ascii=False, indent=1)

for name in ("profile", "mono", "talk", "phrases"):
    with wave.open(f"{name}.wav") as w:
        print(f"{name}.wav  {w.getnframes() / RATE:.1f} s")
