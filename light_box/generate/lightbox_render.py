"""Shaded picture of a foot STL standing on the table, from a chosen side.
    python lightbox_render.py <stl> <out.png> <camT> <camS> <camU> [title] [x y z radius]
cam = where the camera is, as a direction from the part: T toward the front of the lamp, S = +x, U up.
With x y z radius (model frame, mm) the picture is a close-up: that point in the middle, radius mm to the nearer edge.
"""
import sys, struct
import numpy as np
from PIL import Image, ImageDraw

def load(path):
    data = open(path, 'rb').read()
    n = struct.unpack_from('<I', data, 80)[0]
    dt = np.dtype([('n', '<f4', 3), ('v', '<f4', (3, 3)), ('a', '<u2')])
    r = np.frombuffer(data, dtype=dt, count=n, offset=84); return r['v'].astype(float), r['n'].astype(float)

stl, out = sys.argv[1], sys.argv[2]
cam = np.array([float(sys.argv[4]), float(sys.argv[3]), float(sys.argv[5])]); cam /= np.linalg.norm(cam)
title = sys.argv[6] if len(sys.argv) > 6 else ''
t, sn = load(stl)
th = np.radians(5.0); s, c = np.sin(th), np.cos(th)
x, y, z = t[..., 0], t[..., 1], t[..., 2]
P = np.stack([x, y * s + z * c, -y * c + z * s], -1)           # S, T, U: right-handed
d = -cam; up0 = np.array([0, 0, 1.0])
right = np.cross(d, up0); right /= np.linalg.norm(right); up = np.cross(right, d)

sx, sy, sz = P @ right, P @ up, P @ d
nrm = np.cross(P[:, 1] - P[:, 0], P[:, 2] - P[:, 0]); ln = np.linalg.norm(nrm, axis=1); ok = ln > 1e-9
nrm = nrm[ok] / ln[ok, None]; sx, sy, sz = sx[ok], sy[ok], sz[ok]
sn = sn[ok]; sn = np.stack([sn[:, 0], sn[:, 1] * s + sn[:, 2] * c, -sn[:, 1] * c + sn[:, 2] * s], -1); sl = np.linalg.norm(sn, axis=1)
good = (sl > 0.5) & ((sn * nrm).sum(1) > 0.5 * sl); nrm[good] = sn[good] / sl[good, None]   # the file's own normals: steadier on sliver triangles
SS = 2; Wd, Ht = 1500 * SS, 1000 * SS; mg = 60 * SS
sc = min((Wd - 2 * mg) / (sx.max() - sx.min()), (Ht - 2 * mg) / (sy.max() - sy.min()))
mx, my = (sx.max() + sx.min()) / 2, (sy.max() + sy.min()) / 2
if len(sys.argv) > 10:
    c0 = np.array([float(v) for v in sys.argv[7:10]]); c0 = np.array([c0[0], c0[1] * s + c0[2] * c, -c0[1] * c + c0[2] * s])
    mx, my, sc = c0 @ right, c0 @ up, Ht / (2 * float(sys.argv[10]))
px = (sx - mx) * sc + Wd / 2; py = Ht / 2 - (sy - my) * sc
zb = np.full((Ht, Wd), np.inf); nb = np.zeros((Ht, Wd, 3)); hit = np.zeros((Ht, Wd), bool)
for i in range(len(px)):
    if np.dot(nrm[i], d) > 0: continue
    X, Y, Z = px[i], py[i], sz[i]
    x0, x1 = int(max(0, np.floor(X.min()))), int(min(Wd - 1, np.ceil(X.max())))
    y0, y1 = int(max(0, np.floor(Y.min()))), int(min(Ht - 1, np.ceil(Y.max())))
    if x1 < x0 or y1 < y0: continue
    gx, gy = np.meshgrid(np.arange(x0, x1 + 1) + 0.5, np.arange(y0, y1 + 1) + 0.5)
    den = (Y[1] - Y[2]) * (X[0] - X[2]) + (X[2] - X[1]) * (Y[0] - Y[2])
    if abs(den) < 1e-12: continue
    l1 = ((Y[1] - Y[2]) * (gx - X[2]) + (X[2] - X[1]) * (gy - Y[2])) / den
    l2 = ((Y[2] - Y[0]) * (gx - X[2]) + (X[0] - X[2]) * (gy - Y[2])) / den
    l3 = 1 - l1 - l2
    zz = l1 * Z[0] + l2 * Z[1] + l3 * Z[2]
    m = (l1 >= -1e-6) & (l2 >= -1e-6) & (l3 >= -1e-6) & (zz < zb[y0:y1 + 1, x0:x1 + 1])
    zb[y0:y1 + 1, x0:x1 + 1][m] = zz[m]; nb[y0:y1 + 1, x0:x1 + 1][m] = nrm[i]; hit[y0:y1 + 1, x0:x1 + 1][m] = True
L1 = -d * 0.5 + up * 0.6 - right * 0.62; L1 /= np.linalg.norm(L1)
L2 = -d * 0.6 + right * 0.8; L2 /= np.linalg.norm(L2)
sh = 0.30 + 0.55 * np.clip(nb @ L1, 0, 1) + 0.22 * np.clip(nb @ L2, 0, 1)
col = np.array([70, 105, 215.0])
img = np.where(hit[..., None], np.clip(sh[..., None] * col, 0, 255), 246.0)
# outlines: where the depth or the surface direction jumps
zf = np.where(hit, zb, 1e6)
e = np.zeros((Ht, Wd), bool)
for ax in (0, 1):
    dz = np.abs(np.diff(zf, axis=ax)); dn = (np.diff(nb, axis=ax) ** 2).sum(-1)
    k = (dz > 1.2 * sc / sc * 1.2) | (dn > 0.08)
    if ax == 0: e[:-1] |= k; e[1:] |= k
    else: e[:, :-1] |= k; e[:, 1:] |= k
img[e] = img[e] * 0.25
im = Image.fromarray(img.astype(np.uint8)).resize((Wd // SS, Ht // SS), Image.LANCZOS)
if title: ImageDraw.Draw(im).text((20, 16), title, fill=(30, 30, 30))
im.save(out)
print(out)
