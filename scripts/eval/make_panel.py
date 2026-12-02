"""Panel scenario for the eval: the user on the microphone, three other people on system audio, each with
their own voice. Tests whether the live pass keeps one label per voice. Run inside the output folder."""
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

ME = "Zuzana"
# (who, voice, channel, text). Three remote voices alternate, so each must keep its own label.
turns = [
    ("me", ME, "mic", "Dobře, začneme. Dnes probereme výsledky kampaně a rozhodneme o dalším postupu."),
    ("anna", "Samantha", "system", "The open rate went up by six percent this week, mostly on mobile devices."),
    ("simon", "Simon", "system", "I think we should test the new subject line before the big send on Friday."),
    ("me", ME, "mic", "Souhlasím. Kdo ten test připraví a do kdy?"),
    ("karen", "Karen", "system", "I can prepare the variants by Thursday and share the numbers with the team."),
    ("anna", "Samantha", "system", "Perfect. I will also send the final list of recipients tomorrow morning."),
    ("simon", "Simon", "system", "Sounds good. Let us track the results on the dashboard every day."),
    ("me", ME, "mic", "Výborně. Takže test v pátek a výsledky v pondělí ráno."),
]
gap = [0] * int(0.7 * RATE)
mic, system, ref = [], [], []
for who, voice, channel, text in turns:
    audio = speak(voice, text, "t")
    position = max(len(mic), len(system))
    mic += [0] * (position - len(mic)); system += [0] * (position - len(system))
    (mic if channel == "mic" else system).extend(audio)
    ref.append({"speaker": who, "voice": voice if who != "me" else None, "channel": channel,
                "start": position / RATE, "end": (position + len(audio)) / RATE, "text": text})
    (mic if channel == "mic" else system).extend(gap)
write_stereo("panel.wav", mic, system)
json.dump({"turns": ref}, open("panel.json", "w"), ensure_ascii=False, indent=1)
print("panel.wav:", round(max(len(mic), len(system)) / RATE, 1), "s")
