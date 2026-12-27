"""Flag persistent subtitle-like overlays in a local Windows QA run.

Opt-in offline triage only (Pillow, NumPy). A hit requires visual review.
No OCR, account data, network, rewriting, or automatic provider bans.
A miss is not a guarantee that a recording contains no advertising.
"""
import argparse
from collections import defaultdict
import json
from pathlib import Path
import re

_FRAME = re.compile(r"c(\d+)_e(\d+)_\d+_(\d+)ms\.png")


def bands(image):
    """Find two-tone text above a second line, near the top or bottom."""
    import numpy as np

    r, g, b = image.transpose(2, 0, 1)
    yellow = ((r >= 156) & (g >= 134) & (b <= 93)
              & (np.abs(r.astype("int16") - g) < 72))
    white = (r >= 163) & (g >= 163) & (b >= 163)
    found = set(_bands(yellow, white))

    # A warm background can join the yellow letters into a solid block.
    # Independently look for brighter strokes beside their dark outline.
    # Keep the original pass for dim or unoutlined text.
    vivid = yellow & (r >= 196) & (g >= 184)
    if vivid.any():
        dark = (r < 90) & (g < 90) & (b < 90)
        edge = np.zeros_like(dark)
        for d in (1, 2):
            edge[d:] |= dark[:-d]
            edge[:-d] |= dark[d:]
            edge[:, d:] |= dark[:, :-d]
            edge[:, :-d] |= dark[:, d:]
        light = (r >= 186) & (g >= 186) & (b >= 186)
        found.update(_bands(vivid & edge, light & edge, min_strokes=4))
    yield from sorted(found)


def _bands(yellow, white, *, min_strokes=0):
    import numpy as np

    h, w = yellow.shape
    mid = yellow[:, w // 4:3 * w // 4]
    rows = np.flatnonzero(mid.sum(axis=1) >= max(4, w // 96))
    if not rows.size:
        return
    for group in np.split(rows, np.flatnonzero(np.diff(rows) > 3) + 1):
        top, end = group[0], group[-1] + 1
        height = end - top
        if not .017 * h <= height <= .093 * h or .29 * h < top < .64 * h:
            continue
        band = mid[top:end]
        x = np.flatnonzero(band.any(axis=0)) + w // 4
        if (x[-1] - x[0] < .065 * w or x[0] > .48 * w or
                x[-1] < .52 * w or band.mean() > .4):
            continue
        if min_strokes:
            # Group first: filtering individual rows can split a tall block
            # into a caption-sized fragment. Require repeated letter strokes.
            strokes = np.count_nonzero(band[:, 1:] & ~band[:, :-1], axis=1)
            if np.count_nonzero(strokes >= min_strokes) * 2 < height:
                continue
        left = white[top:end, w // 12:x[0]].sum()
        right = white[top:end, x[-1]:11 * w // 12].sum()
        lower = white[end:end + 2 * height, w // 6:5 * w // 6].sum()
        scale = h * w / 250000
        if min(left, right) >= 29 * scale and lower >= 115 * scale:
            yield round(60 * int(top) / h)


def recurring(hits):
    """Require three distinct media times over six seconds, splitting large gaps."""
    clusters = defaultdict(set)
    for case, episode, ms, band in hits:
        clusters[case, episode, band].add(ms)
    found = {}
    for (case, episode, _), times in clusters.items():
        span = []
        for ms in [*sorted(times), None]:
            if span and (ms is None or ms - span[-1] > 8500):
                if len(span) >= 3 and span[-1] - span[0] >= 6000:
                    key = (case, episode, span[0], span[-1])
                    found[key] = max(found.get(key, 0), len(span))
                span.clear()
            span.append(ms)
    return [dict(case=c, episode=e, first_ms=a, last_ms=b, samples=n)
            for (c, e, a, b), n in sorted(found.items())]


def review(folder):
    from PIL import Image
    import numpy as np

    hits = []
    count = 0
    for file in folder.iterdir():
        match = _FRAME.fullmatch(file.name)
        if not match or file.is_symlink() or not file.is_file():
            continue
        with Image.open(file, formats=["PNG"]) as frame:
            if not (0 < frame.width <= 780 and 0 < frame.height <= 4096):
                raise ValueError("Unexpected QA frame shape")
            image = np.asarray(frame.convert("RGB"))
        for band in bands(image):
            hits.append((*map(int, match.groups()), band))
        count += 1
    return dict(frames=count, review=recurring(hits))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path)
    result = review(parser.parse_args().run)
    if not result["frames"]:
        parser.error("No decoded QA frames found")
    print(json.dumps(result))
