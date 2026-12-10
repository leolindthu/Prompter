"""Speak hard_spoken.json with macOS voices into one WAV with a pause after each line.
Writes hard.wav and hard_timing.json (end second of each spoken line)."""
import json, subprocess, sys, wave
zh, en = sys.argv[1], sys.argv[2]
lines = json.load(open("tests/hard_spoken.json"))
frames, ends, params = [], [], None
for i, (lang, text, _) in enumerate(lines):
    subprocess.run(["say", "-v", zh if lang == "zh" else en, "-o", f"l{i}.aiff", text], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@22050", "-c", "1", f"l{i}.aiff", f"l{i}.wav"], check=True)
    w = wave.open(f"l{i}.wav"); params = params or w.getparams()
    frames.append(w.readframes(w.getnframes()))
    frames.append(b"\0\0" * int(22050 * 1.2))  # pause
total = 0.0
for k in range(0, len(frames), 2):
    total += len(frames[k]) / 2 / 22050
    ends.append(round(total, 2))
    total += 1.2
o = wave.open("hard.wav", "wb"); o.setparams(params)
for f in frames: o.writeframes(f)
o.close()
json.dump(ends, open("hard_timing.json", "w"))
print("duration", round(total, 1), "s; line ends", ends)
