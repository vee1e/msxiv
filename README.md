<div align="center">

# msxiv

**A ~500-line native macOS Liquid Glass image viewer inspired by `nsxiv`.** Opens 4K images in ~5 ms and 50,000-file folders in ~1.5 ms — single-file Objective-C, zero external dependencies, 100 KB binary, real macOS 26 `NSGlassEffectView` surface, and full Vim keybindings.

![msxiv overview](assets/hero.png)

</div>

## Why

Preview is slow to navigate folders, lacks Vim keybindings, and doesn't auto-load sibling images when you open one file. Linux's `nsxiv` is great, but it's X11-only.

`msxiv` brings the `nsxiv` workflow natively to macOS in a single ~500-line file ([msxiv.m](msxiv.m)) using only Apple system frameworks (`Cocoa`, `QuartzCore`, `ImageIO`, `CoreImage`):

- **Instant non-blocking startup**: Opening a single file decodes and displays it immediately via zero-copy `CALayer.contents = cgImage` (~5.3 ms on 4K JPEG, ~1.5 ms on 50k-file folders) while scanning the parent directory asynchronously in the background.
- **Kernel-fast directory scanning**: Uses raw `__getdirentries64` (256 KB batches) + branchless SWAR 4-byte extension matching (all 16 formats, case-insensitive, zero heap allocations per entry) directly in-process — no shell wrapper, no `execvp`, no `ARG_MAX` limit.
- **Native macOS 26 Liquid Glass**: Uses `NSGlassEffectView` paired with a live ambient blurred-image backdrop (generated from the current photo, toggleable with `B`). Transparent PNGs automatically get a dark radial reverse halo around the image border so edges stay crisp while the image colors bloom outward toward the glass perimeter.
- **Zero-stutter browsing**: Speculative GCD background prefetching (`+1, +2, -1, +3, -2`) into `NSCache`, hardware-composited `CATransform3D` pan/zoom/rotate/flip, and async Retina thumbnail grid (`Return`).

## Quick start

Requires Xcode Command Line Tools (`clang`) on macOS 14+.

```bash
git clone https://github.com/vee1e/msxiv.git
cd msxiv
./install.sh              # builds ~/.local/bin/msxiv and ~/Applications/msxiv.app
```

Make `msxiv.app` your default macOS viewer for all image formats (replacing Preview):

```bash
./install.sh --default
```

Then open any image from Finder, Spotlight, `open photo.jpg`, or the terminal:

```bash
msxiv photo.jpg           # opens photo.jpg and loads its full sorted folder
msxiv ~/Pictures          # opens directory at first image
msxiv -t ~/Pictures       # start in thumbnail grid
msxiv -H -o ~/Pictures    # include hidden files, print marked paths on quit
```

## Benchmarks

Measured on Apple M4 Pro (APFS) with `msxiv --bench`:

| Workload | First Frame Ready | Background Dir Scan |
| --- | ---: | ---: |
| 4K JPEG (`3840×2160`) | **5.32 ms** | 0.10 ms |
| 50,000-file folder (`40,002` images) | **1.46 ms** | 25.99 ms (async) |
| Binary size | **100 KB** | — |
| Source (`msxiv.m`) | **502 LOC** | — |

## Keybindings

| Key | Action |
| --- | --- |
| `n` / `Space` / `Right` | Next image |
| `p` / `Backspace` / `Alt+Space` / `Left` | Previous image |
| `]` / `[` | Jump +10 / -10 images |
| `g` / `G` | First / last image |
| `Return` | Toggle image / thumbnail grid mode |
| `h` / `j` / `k` / `l` | Pan image (or move selection in thumbnail grid) |
| `=` / `-` / `+` | Zoom in / zoom out / 100% |
| `w` / `W` / `F` | Scale down / fit to window / fill window |
| `>` / `<` / `?` | Rotate 90° CW / 90° CCW / 180° |
| `\|` / `_` | Flip horizontal / vertical |
| `i` | Invert colors (`CIColorInvert`, lazy) |
| `a` | Toggle antialiasing (linear / nearest-neighbor) |
| `m` | Mark / unmark current image |
| `f` | Toggle fullscreen |
| `b` | Toggle bottom status bar |
| `B` | Toggle ambient image-tinted glass vs desktop glass |
| `q` / `Esc` / `Cmd+Q` | Quit (prints marked paths if `-o` was passed) |

Trackpad pinch-to-zoom, two-finger scroll pan, and click-drag pan are also supported natively.

## CLI

| Flag | Meaning |
| --- | --- |
| `-t` | Start in thumbnail grid mode |
| `-f` | Start in fullscreen |
| `-b` | Hide bottom status bar |
| `-H` | Include hidden dotfiles |
| `-o` | Print marked image paths to stdout on quit |
| `-n <num>` | Start at 1-based index `<num>` |
| `--bench` | Print time-to-first-frame and background scan latency, then exit |

## Supported formats

Native hardware-accelerated decoding via Apple `ImageIO`:
`.jpg`, `.jpeg`, `.png`, `.gif`, `.webp`, `.heic`, `.heif`, `.avif`, `.jxl`, `.tif`, `.tiff`, `.bmp`, `.ico`, `.svg`, `.nef`, `.ppm`, `.ff`
