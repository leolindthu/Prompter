"""Score the blur: python3 blur_score.py original.mp4 blurred.mov plain.mov mask.raw out.jpg
Looks at the sharpest tenth of the original. Background: how much of it is gone. Person: how much is kept.
plain.mov is the control: same frames, same encoder, no blur. So the encoder's own loss does not count.
Edge: how steady the cut-out is from frame to frame, apart from real movement."""
import sys
import cv2, numpy as np
src, out, control = [cv2.VideoCapture(p) for p in sys.argv[1:4]]
raw = open(sys.argv[4], "rb").read()
w, h, n = np.frombuffer(raw[:12], np.int32)
masks = np.frombuffer(raw[12:], np.uint8).reshape(n, h, w)
lap = lambda g: np.abs(cv2.Laplacian(cv2.GaussianBlur(g, (0, 0), 1.2), cv2.CV_32F))
bg, person, steady, sheet, last = [], [], [], [], None
for i in range(n):
    a, b, c = src.read()[1], out.read()[1], control.read()[1]
    if a is None or b is None or c is None:
        break
    if i % 5:
        continue
    H, W = a.shape[:2]
    m = cv2.resize(masks[i], (W, H))
    ga, gb = cv2.cvtColor(a, cv2.COLOR_BGR2GRAY), cv2.cvtColor(b, cv2.COLOR_BGR2GRAY)
    da, db, dc = lap(ga), lap(gb), lap(cv2.cvtColor(c, cv2.COLOR_BGR2GRAY))
    k = np.ones((41, 41), np.uint8)
    far, inside = cv2.dilate(m, k) < 20, cv2.erode(m, k) > 235
    for area, keep in ((far, bg), (inside, person)):
        if area.mean() > 0.02:
            sharp = area & (da > np.percentile(da[area], 90))
            keep.append(db[sharp].sum() / dc[sharp].sum())
    # change of the mask where the picture itself did not change
    if last is not None:
        still = cv2.GaussianBlur(cv2.absdiff(ga, last[0]), (0, 0), 6) < 2
        edge = (cv2.dilate(m, k) > 20) & (cv2.erode(m, k) < 235) & still
        if edge.sum() > 500:
            steady.append(np.abs(m[edge].astype(float) - last[1][edge]).mean() / 255)
    last = (ga, m)
    if i in (0, n // 2 // 5 * 5, (n - 1) // 5 * 5):
        s = 900 / H
        sheet.append(np.hstack([cv2.resize(x, None, fx=s, fy=s, interpolation=cv2.INTER_AREA) for x in (a, b)]))
cv2.imwrite(sys.argv[5], np.vstack(sheet), [cv2.IMWRITE_JPEG_QUALITY, 92])
gone, kept = 100 * (1 - np.mean(bg)), 100 * np.mean(person)
print(f"background detail gone {gone:.0f}%  person detail kept {kept:.0f}%  edge change on still parts {100 * np.mean(steady) if steady else 0:.1f}%")
sys.exit(0 if gone >= 70 and kept >= 95 else 1)
