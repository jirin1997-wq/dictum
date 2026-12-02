"""Scores a Dictum evaluation run against the reference: word error rate and speaker attribution."""
import json, re, sys, unicodedata

def words(text):
    text = unicodedata.normalize("NFC", text.lower())
    text = re.sub(r"[^\w\s]", " ", text)
    return text.split()

def align(ref, hyp):
    """Edit-distance alignment. Returns (errors, pairs) where pairs = [(ref_index or None, hyp_index or None)]."""
    n, m = len(ref), len(hyp)
    d = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n + 1): d[i][0] = i
    for j in range(m + 1): d[0][j] = j
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            d[i][j] = min(d[i-1][j] + 1, d[i][j-1] + 1, d[i-1][j-1] + (ref[i-1] != hyp[j-1]))
    pairs, i, j = [], n, m
    while i > 0 or j > 0:
        if i > 0 and j > 0 and d[i][j] == d[i-1][j-1] + (ref[i-1] != hyp[j-1]):
            pairs.append((i-1, j-1)); i -= 1; j -= 1
        elif i > 0 and d[i][j] == d[i-1][j] + 1:
            pairs.append((i-1, None)); i -= 1
        else:
            pairs.append((None, j-1)); j -= 1
    return d[n][m], pairs[::-1]

def main(reference_path, output_path):
    ref_turns = json.load(open(reference_path))["turns"]
    out = open(output_path, encoding="utf-8").read()
    body = out.split("EVAL-BEGIN")[1].split("EVAL-END")[0].strip().splitlines() if "EVAL-BEGIN" in out else []
    seconds = re.search(r"EVAL-SECONDS ([\d.]+)", out)
    entries = [line.split("|", 2) for line in body if line.count("|") >= 2]

    ref_words, ref_owner = [], []
    for turn in ref_turns:
        for w in words(turn["text"]):
            ref_words.append(w); ref_owner.append("me" if turn["speaker"] == "me" else "other")
    hyp_words, hyp_owner, hyp_labels = [], [], []
    for speaker, _, text in entries:
        for w in words(text):
            hyp_words.append(w); hyp_owner.append("me" if speaker == "Já" else "other"); hyp_labels.append(speaker)

    errors, pairs = align(ref_words, hyp_words)
    wer = errors / max(1, len(ref_words))
    matched = [(r, h) for r, h in pairs if r is not None and h is not None and ref_words[r] == hyp_words[h]]
    right_speaker = sum(1 for r, h in matched if ref_owner[r] == hyp_owner[h])
    me_total = sum(1 for r, h in matched if ref_owner[r] == "me")
    me_right = sum(1 for r, h in matched if ref_owner[r] == "me" and hyp_owner[h] == "me")
    other_total = len(matched) - me_total
    other_right = right_speaker - me_right

    print(f"  words: reference {len(ref_words)}, recognised {len(hyp_words)}, errors {errors}  ->  WER {wer*100:.1f} %")
    print(f"  speaker on correctly recognised words: {right_speaker}/{len(matched)} ({100*right_speaker/max(1,len(matched)):.0f} %)"
          f"   me {me_right}/{me_total}, others {other_right}/{other_total}")
    print(f"  entries: {len(entries)}, labels: {sorted(set(e[0] for e in entries))}, time {seconds.group(1) if seconds else '?'} s")

    # Voice identity: for each remote voice of the reference, which labels its matched words got.
    # One voice should keep one label (purity), and different voices should not share a label.
    ref_voice = []
    for turn in ref_turns:
        for w in words(turn["text"]):
            ref_voice.append(turn.get("voice") or ("me" if turn["speaker"] == "me" else None))
    by_voice = {}
    for r, h in matched:
        voice = ref_voice[r]
        if voice in (None, "me"):
            continue
        by_voice.setdefault(voice, {}).setdefault(hyp_labels[h], 0)
        by_voice[voice][hyp_labels[h]] += 1
    if by_voice:
        total = sum(sum(v.values()) for v in by_voice.values())
        pure = sum(max(v.values()) for v in by_voice.values())
        print(f"  voices: purity {pure}/{total} ({100*pure/max(1,total):.0f} %)")
        for voice, labels in sorted(by_voice.items()):
            top = sorted(labels.items(), key=lambda kv: -kv[1])
            print(f"    {voice}: " + ", ".join(f"{label} {n}" for label, n in top))
        remote_labels = {lab for v in by_voice.values() for lab in v}
        print(f"  remote labels used: {len(remote_labels)} for {len(by_voice)} voices")

main(sys.argv[1], sys.argv[2])
