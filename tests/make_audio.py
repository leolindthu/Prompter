"""Speak hard_spoken.json with macOS voices into one WAV with a pause after each line.
Writes hard.wav and hard_timing.json (end second of each spoken line).
Variant "stress": fast speech (words per minute 260) and steady background noise at about 8 dB SNR."""
import array, json, math, random, subprocess, sys, wave
zh, en = sys.argv[1], sys.argv[2]
stress = len(sys.argv) > 3 and sys.argv[3] == "stress"
rate = ["-r", "260"] if stress else []
lines = json.load(open("tests/hard_spoken.json"))
frames, ends, params = [], [], None
for i, (lang, text, _) in enumerate(lines):
    subprocess.run(["say", "-v", zh if lang == "zh" else en, *rate, "-o", f"l{i}.aiff", text], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@22050", "-c", "1", f"l{i}.aiff", f"l{i}.wav"], check=True)
    w = wave.open(f"l{i}.wav"); params = params or w.getparams()
    frames.append(w.readframes(w.getnframes()))
    frames.append(b"\0\0" * int(22050 * 1.2))  # pause
total = 0.0
for k in range(0, len(frames), 2):
    total += len(frames[k]) / 2 / 22050
    ends.append(round(total, 2))
    total += 1.2
pcm = array.array("h", b"".join(frames))
if stress:
    random.seed(7)
    speech = [x for x in pcm if abs(x) > 300]
    rms = math.sqrt(sum(x * x for x in speech) / max(1, len(speech)))
    amp = rms / 2.5  # about 8 dB below the speech
    hum = 0.0
    for k in range(len(pcm)):
        hum = 0.97 * hum + 0.03 * random.gauss(0, amp * 4)  # low rumble, like a room or street
        pcm[k] = max(-32768, min(32767, int(pcm[k] + random.gauss(0, amp * 0.5) + hum)))
o = wave.open("hard.wav", "wb"); o.setparams(params)
o.writeframes(pcm.tobytes())
o.close()
json.dump(ends, open("hard_timing.json", "w"))
print("duration", round(total, 1), "s; line ends", ends)
