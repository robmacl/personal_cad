"""Crop SolidWorks screen pictures to the model, in place.

    python lightbox_crop.py <picture.jpg> [more.jpg ...]

lightbox_generate.ps1 -What views saves the whole graphics window, with the model somewhere in it.
This finds the model by its dark outline and keeps a margin round it. Says so if the model touches
the edge of the window (then it was clipped: use a smaller zoom).
"""
import sys
import numpy as np
from PIL import Image

MARGIN = 45
for path in sys.argv[1:]:
    im = Image.open(path).convert('RGB')
    dark = np.asarray(im).astype(int).sum(2) < 330
    ys, xs = np.where(dark)
    x0, x1, y0, y1 = int(xs.min()), int(xs.max()), int(ys.min()), int(ys.max())
    clipped = x0 <= 1 or y0 <= 1 or x1 >= im.width - 2 or y1 >= im.height - 2
    box = (max(0, x0 - MARGIN), max(0, y0 - MARGIN), min(im.width, x1 + MARGIN), min(im.height, y1 + MARGIN))
    im.crop(box).save(path, quality=92)
    print('%s: %d x %d%s' % (path, box[2] - box[0], box[3] - box[1], '  !! the model touches the edge of the window' if clipped else ''))
