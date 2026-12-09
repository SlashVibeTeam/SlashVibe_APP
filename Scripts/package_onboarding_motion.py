#!/usr/bin/env python3
"""Package rendered onboarding frames into movies and posters (ffmpeg only).

python3 Scripts/package_onboarding_motion.py --renders RENDER_DIR --color white|black --output NEW_DIR

RENDER_DIR is the --output of render_onboarding_blender.py. For each size
(2k 2560x1600, 1k 1280x800) writes transparent HEVC-with-alpha .mov clips and
RGBA PNG posters; app/ holds the App resource format (H.264 .mp4 and .jpg on
black, 2560x1600) together with the geometry JSON.
"""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

SIZES = {'2k': (2560, 1600), '1k': (1280, 800)}
FPS = 25
GEOMETRY = ['layout', 'guidance', 'guidance-frames', 'switch-mask']


def run(*args):
    subprocess.run(['ffmpeg', '-y', '-v', 'error', *map(str, args)], check=True)


def sequence(paths, folder):
    folder.mkdir(parents=True)
    for index, path in enumerate(paths):
        (folder / f'{index:04d}.png').hardlink_to(path)
    return folder / '%04d.png'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--renders', type=Path, required=True)
    parser.add_argument('--color', choices=['white', 'black'], required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    source = args.renders / args.color
    manifest = json.loads((source / 'OnboardingMotion-manifest.json').read_text())
    destination = args.output / args.color
    if destination.exists() and any(destination.iterdir()):
        raise SystemExit(f'Use a new empty output folder: {destination}')
    app = destination / 'app'
    for folder in [*(destination / size for size in SIZES), app]:
        folder.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as scratch:
        for name, frames in manifest['clips'].items():
            pattern = sequence([Path(p) for p in frames], Path(scratch) / name)
            for size, (width, height) in SIZES.items():
                run('-framerate', FPS, '-i', pattern, '-vf', f'scale={width}:{height}:flags=lanczos',
                    '-c:v', 'hevc_videotoolbox', '-alpha_quality', '0.9', '-q:v', '72', '-tag:v', 'hvc1',
                    '-pix_fmt', 'bgra', destination / size / f'OnboardingMotion-{name}.mov')
            run('-framerate', FPS, '-i', pattern,
                '-filter_complex', f'color=black:s=2560x1600:r={FPS}[bg];[bg][0:v]overlay=shortest=1,format=yuv420p',
                '-c:v', 'libx264', '-preset', 'slow', '-crf', '16',
                '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709',
                '-movflags', '+faststart', app / f'OnboardingMotion-{name}.mp4')
            print('encoded', name, len(frames), flush=True)
    for name, path in manifest['posters'].items():
        for size, (width, height) in SIZES.items():
            run('-i', path, '-vf', f'scale={width}:{height}:flags=lanczos', destination / size / f'OnboardingMotion-{name}.png')
        run('-f', 'lavfi', '-i', 'color=black:s=2560x1600', '-i', path,
            '-filter_complex', '[0][1]overlay', '-frames:v', '1', '-q:v', '1', app / f'OnboardingMotion-{name}.jpg')
    for name in GEOMETRY:
        for folder in [*(destination / size for size in SIZES), app]:
            shutil.copy2(source / f'OnboardingMotion-{name}.json', folder)
    print('packaged', destination, flush=True)


if __name__ == '__main__':
    main()
