"""Score a speech test log: for each spoken line, did the prompter reach the end of
its script line within 3 s after the line was spoken? And did the last word of the line
stand on the screen when it was spoken?
score.py result.txt timing.json lines-needed [take]
With "take" the run must also have saved a video file."""
import json, re, sys
log = open(sys.argv[1]).read()
script = open("tests/hard_script.txt").read()
spoken = json.load(open("tests/hard_spoken.json"))
ends = json.load(open(sys.argv[2]))
# Token count at the end of each script line, from the app log ("lineEnd k n").
line_end = {int(k): int(n) for k, n in re.findall(r"lineEnd (\d+) (\d+)", log)}
track = [(float(t), int(p)) for t, p in re.findall(r"t=([\d.]+) pos=(\d+)", log)]
seen = [(float(t), int(a), int(b)) for t, a, b in re.findall(r"at=([\d.]+) see=(\d+)-(\d+)", log)]
stops = [round(b[0] - a[0], 1) for a, b in zip(seen, seen[1:]) if b[0] - a[0] > 1]
ok = shown = 0
lags = []
for (lang, text, target), end in zip(spoken, ends):
    need = line_end[target] - 1  # allow the last token to be missing
    hit = next((t for t, p in track if p >= need), None)
    good = hit is not None and hit <= end + 3.0
    ok += good
    see = any(a <= need < b for t, a, b in seen if abs(t - end) <= 0.5)
    shown += see
    lag = "never" if hit is None else f"{hit - end:+.1f}s"
    lags.append(min(10.0, hit - end) if hit is not None else 10.0)
    print(f"{'OK ' if good else 'MISS'} line {target:2d} ({lang}) reached {lag}{'' if see else ', NOT ON SCREEN'}")
final = track[-1][1] if track else 0
print(f"SCORE {ok}/{len(spoken)} lines on time; mean lag {sum(lags)/len(lags):.2f}s; final position {final}/{line_end[max(line_end)]}")
saved = re.search(r"^take (.*)", log, re.M)
print(f"SCREEN {shown}/{len(spoken)} lines on the screen when spoken; screen stood still for {stops or 'no'} s")
print("TAKE", saved.group(1) if saved else "missing")
need_take = sys.argv[4:] == ["take"]
sys.exit(0 if min(ok, shown) >= int(sys.argv[3]) and (not need_take or "take last-" in log) else 1)
