#!/usr/bin/env python3
"""Rebuild the onboarding agent-transfer clip on the current device render and firmware UI.

The terminal motion comes from the base recording (the HTML demo recording, 166 frames at 30fps);
the device is the rendered collection endpoint at the base device's width, its screen bezel placed on the base bezel, and the
screen board is the firmware screen library's own rendering of the practice board.
Usage (see Scripts/README.md for where each input comes from):
    python3 Scripts/compose_agent_transfer.py --base BASE.mp4 --device COLLECTION.png \
        --resources Sources/SlashVibeApp/Resources/OnboardingMotion --screen-bounds X Y W H \
        --firmware-library LIB.dylib --board BOARD.json --output NEW_DIR
"""
import argparse
import glob
import json
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image

HARNESS = r'''
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int main(int argc, char **argv) {
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) { fprintf(stderr, "%s\n", dlerror()); return 1; }
    int (*init)(void) = dlsym(lib, "nm_screen_init");
    const void *(*frame)(uint32_t) = dlsym(lib, "nm_screen_frame");
    int (*snapshot)(const char *) = dlsym(lib, "nm_screen_snapshot");
    if (!init || !frame || !snapshot || init() != 1) { fprintf(stderr, "init failed\n"); return 1; }
    FILE *f = fopen(argv[2], "rb"); fseek(f, 0, SEEK_END); long n = ftell(f); rewind(f);
    char *json = calloc(n + 1, 1); fread(json, 1, n, f); fclose(f);
    int frames = atoi(argv[4]);
    static uint8_t last[800 * 480 * 4];
    uint32_t t = 1;
    for (; t < 600; t += 16) { const void *p = frame(t); if (p) memcpy(last, p, sizeof last); }
    if (snapshot(json) != 1) { fprintf(stderr, "snapshot rejected\n"); return 1; }
    uint32_t start = t;
    for (int i = 0; i < frames; i++) {
        uint32_t target = start + (uint32_t)(i * 1000.0 / 30);
        while (t < target) { const void *p = frame(t); if (p) memcpy(last, p, sizeof last); t += 4; }
        const void *p = frame(target); if (p) memcpy(last, p, sizeof last);
        char path[1024]; snprintf(path, sizeof path, "%s/%04d.bgra", argv[3], i);
        FILE *o = fopen(path, "wb"); fwrite(last, 1, sizeof last, o); fclose(o);
    }
    return 0;
}
'''

PARSER = argparse.ArgumentParser()
PARSER.add_argument('--base', required=True, help='Base agent-transfer recording (MP4, 2560x1600, 30fps)')
PARSER.add_argument('--device', required=True, help='Rendered collection endpoint, 2560x1600 RGBA PNG')
PARSER.add_argument('--resources', required=True, help='Resources/OnboardingMotion (collectionBounds, collection switch mask)')
PARSER.add_argument('--screen-bounds', required=True, type=float, nargs=4,
                    help='Display UI area in the collection endpoint, logical points: x y width height')
PARSER.add_argument('--firmware-library', required=True, help='libSlashVibeFirmwareScreen.dylib')
PARSER.add_argument('--board', required=True, help='Practice board in the firmware snapshot JSON form')
PARSER.add_argument('--output', required=True)
ARGS = PARSER.parse_args()

OUT = Path(ARGS.output)
if OUT.exists() and any(OUT.iterdir()):
    raise SystemExit(f'{OUT} is not empty')
work = Path(tempfile.mkdtemp())
(work / 'base').mkdir()
subprocess.run(['ffmpeg', '-v', 'error', '-i', ARGS.base, str(work / 'base' / '%04d.png')], check=True)
base = sorted(glob.glob(str(work / 'base' / '*.png')))
if len(base) != 166:
    raise SystemExit(f'Base recording has {len(base)} frames, expected 166')

first = np.asarray(Image.open(base[0]).convert('RGB')).astype(np.float32)
base_device = first.max(2) > 8  # The first base frame is the device alone on black.
for _ in range(3):  # Take in the anti-aliased rim too, or it shows as a dark line beside a lighter device.
    grown = base_device.copy()
    grown[1:] |= base_device[:-1]; grown[:-1] |= base_device[1:]
    grown[:, 1:] |= base_device[:, :-1]; grown[:, :-1] |= base_device[:, 1:]
    base_device = grown
ys, xs = np.nonzero(first.max(2) > 8)
left, bottom, width = xs.min(), ys.max() + 1, xs.max() + 1 - xs.min()

resources = Path(ARGS.resources)
layout = json.loads((resources / 'OnboardingMotion-layout.json').read_text())
masks = json.loads((resources / 'OnboardingMotion-switch-mask.json').read_text())
cb = layout['collectionBounds']
s = width / (cb[2] * 2)
ox, oy = left - cb[0] * 2 * s, bottom - (cb[1] + cb[3]) * 2 * s
device = Image.open(ARGS.device).convert('RGBA')
device = device.resize((round(2560 * s), round(1600 * s)), Image.LANCZOS)


def place(x, y):
    canvas = Image.new('RGBA', (2560, 1600), (0, 0, 0, 0))
    canvas.alpha_composite(device, (round(x), round(y)))
    return np.asarray(canvas).astype(np.float32) / 255


def bezel(silhouette):
    """Top edge and horizontal centre of the screen bezel (the lid's top rows)."""
    top = np.nonzero(silhouette.any(axis=1))[0].min()
    row = np.nonzero(silhouette[top + 40])[0]
    return top, (row.min() + row.max()) / 2


# Keep the device size from the width fit, then move it so its screen bezel sits where the base bezel was.
rgba = place(ox, oy)
base_top, base_centre = bezel(first.max(2) > 8)
new_top, new_centre = bezel(rgba[..., 3] > .5)
ox, oy = ox + round(base_centre - new_centre), oy + base_top - new_top
rgba = place(ox, oy)
alpha = rgba[..., 3:4]
device_rgb = rgba[..., :3] * alpha

# The base device is wider than the new one in places: those strips take the window colour next to them.
uncovered = base_device & (alpha[..., 0] < .5)
fills = []
for y in range(1600):
    row = np.nonzero(base_device[y])[0]
    if len(row) == 0:
        continue
    l, r = row.min(), row.max()
    gap = np.nonzero(uncovered[y, l:r + 1])[0] + l
    if len(gap) == 0:
        continue
    mid = (l + r) / 2
    gl, gr = gap[gap < mid], gap[gap >= mid]
    fills.append((y, l, r, gl.max() + 1 if len(gl) else 0, gr.min() if len(gr) else 0))

# The base screen stays black until its board appears; the firmware board starts on that frame.
screen = (slice(ys.min(), ys.min() + 300), slice(left, left + width))
board_start = next(i for i, f in enumerate(base) if i > 110 and
                   np.abs(np.asarray(Image.open(f).convert('RGB')).astype(np.float32)[screen] - first[screen]).max(2).mean() > .3)

harness = work / 'harness'
subprocess.run(['clang', '-O2', '-x', 'c', '-', '-o', str(harness)], input=HARNESS.encode(), check=True)
(work / 'fw').mkdir()
subprocess.run([str(harness), ARGS.firmware_library, ARGS.board, str(work / 'fw'), str(len(base) - board_start)], check=True)
sx, sy, sw, sh = ARGS.screen_bounds
X, Y, W, H = round(ox + sx * 2 * s), round(oy + sy * 2 * s), round(sw * 2 * s), round(sh * 2 * s)

frames = OUT / 'frames'
frames.mkdir(parents=True)
for i, f in enumerate(base):
    o = np.asarray(Image.open(f).convert('RGB')).astype(np.float32) / 255
    windows = np.where(base_device[..., None], 0, o)
    for y, l, r, gl, gr in fills:
        if gl:
            windows[y, l:gl] = windows[y, l - 2]
        if gr:
            windows[y, gr:r + 1] = windows[y, r + 2]
    out = windows * (1 - alpha) + device_rgb
    if i >= board_start:
        raw = (work / 'fw' / f'{i - board_start:04d}.bgra').read_bytes()
        board = Image.frombytes('RGB', (800, 480), raw, 'raw', 'BGRX').resize((W, H), Image.LANCZOS)
        out[Y:Y + H, X:X + W] = np.clip(out[Y:Y + H, X:X + W] + np.asarray(board).astype(np.float32) / 255, 0, 1)
    Image.fromarray((out * 255 + .5).astype(np.uint8)).save(frames / f'{i + 1:04d}.png')

subprocess.run(['ffmpeg', '-v', 'error', '-framerate', '30', '-i', str(frames / '%04d.png'), '-c:v', 'libx264',
                '-profile:v', 'high', '-pix_fmt', 'yuv420p', '-crf', '16', '-preset', 'slow', '-movflags', '+faststart',
                str(OUT / 'OnboardingMotion-agent-transfer.mp4')], check=True)
Image.open(frames / '0001.png').convert('RGB').save(OUT / 'OnboardingMotion-agent-transfer-start.jpg', quality=92)
Image.open(frames / f'{len(base):04d}.png').convert('RGB').save(OUT / 'OnboardingMotion-agent-transfer.jpg', quality=92)
bounds = [ox / 2 + cb[0] * s, oy / 2 + cb[1] * s, cb[2] * s, cb[3] * s]
switch = [[round(ox / 2 + x * s, 4), round(oy / 2 + y * s, 4)] for x, y in masks['collection'][-1]]
(OUT / 'agent-transfer-geometry.json').write_text(json.dumps(
    {'agentTransferBounds': [round(v, 4) for v in bounds], 'switchMask': [switch], 'boardStartFrame': board_start}))
print('COMPLETE', OUT)
