<div align="center">

# msxiv

**A fast, keyboard-first image viewer for macOS.** Open any photo, flip through the whole folder without waiting, and browse in a Liquid Glass window built for Vim keys and trackpad gestures.

![msxiv overview](assets/hero.png)

</div>

## What it does

macOS Preview takes too long to move through folders, ignores sibling images when you double-click a single file, and has no Vim navigation. `msxiv` brings the [nsxiv](https://github.com/nsxiv/nsxiv) workflow natively to macOS.

- **Opens right away.** Double-click a photo in Finder or run `msxiv photo.jpg` from the terminal. The image appears immediately while the rest of the folder loads in the background.
- **Liquid Glass that fits the photo.** The window softly reflects the colors of the image you are viewing. Transparent PNGs keep a clean dark backing behind their borders so edges stay readable, and you can press `B` anytime to switch to desktop glass.
- **Built for large folders.** Jump into a smooth thumbnail grid with `Return`, mark images with `m`, and print marked paths on quit with `-o` for shell pipelines.
- **Keyboard and trackpad native.** Full Vim keybindings for browsing, panning, zooming, rotating, flipping, and inverting colors, plus native pinch-to-zoom, two-finger scroll, and click-drag pan.

## Benchmarks

Measured on Apple Silicon macOS (median of 3 cold launches, wall-clock time until the app window appears on screen, plus resident memory right after launch):

| Workload | `msxiv` | Quick Look (`qlmanage -p`) | macOS Preview | vs Preview |
| --- | --- | --- | --- | --- |
| 1600x1066 JPEG | **121 ms** (112 MB) | 287 ms (118 MB) | 603 ms (130 MB) | **5.0x faster** |
| 36 MP HEIC (`Sonoma.heic`, 6016x6016) | **297 ms** (260 MB) | 550 ms (355 MB) | 865 ms (307 MB) | **2.9x faster** |
| Folder of 681 images | **137 ms** (88 MB) | N/A | 695 ms for 50 JPEGs (cannot open folders directly) | **5.1x faster** |
| On-disk size | **144 KB** (336 KB `.app`) | System service | 7.6 MB `.app` | **23x smaller** |

## Install

Requires macOS 14+ and Xcode Command Line Tools (`clang`).

```bash
git clone https://github.com/vee1e/msxiv.git
cd msxiv
./install.sh
```

Set `msxiv` as your default image viewer on macOS (replacing Preview):

```bash
./install.sh --default
```

## Usage

Open any image from Finder, Spotlight, `open photo.jpg`, or the terminal:

```bash
msxiv photo.jpg           # open photo.jpg and load its folder
msxiv ~/Pictures          # open a folder at the first image
msxiv -t ~/Pictures       # start in thumbnail grid view
msxiv -H -o ~/Pictures    # include hidden files and print marked paths on quit
```

## Keybindings

| Key | Action |
| --- | --- |
| `n` / `Space` / `Right` | Next image |
| `p` / `Backspace` / `Alt+Space` / `Left` | Previous image |
| `]` / `[` | Skip forward / back 10 images |
| `g` / `G` | First / last image |
| `/` | Search filenames live (`Tab`/`Shift+Tab` cycle matches, `Enter` confirm, `Esc` cancel) |
| `Return` | Toggle image view and thumbnail grid |
| `h` / `j` / `k` / `l` | Pan image (or move selection in grid) |
| `=` / `-` / `+` | Zoom in / zoom out / 100% |
| `w` / `W` / `F` | Scale down / fit to window / fill window |
| `>` / `<` / `?` | Rotate 90° CW / 90° CCW / 180° |
| `\|` / `_` | Flip horizontal / vertical |
| `i` | Invert colors |
| `a` | Toggle antialiasing (smooth / sharp pixels) |
| `m` | Mark / unmark current image and move to next |
| `o` / `Cmd+O` | Open files or folder |
| `f` | Toggle fullscreen |
| `b` | Toggle bottom status bar |
| `B` | Toggle photo-tinted glass vs desktop glass |
| `q` / `Esc` / `Cmd+Q` | Quit |

## CLI flags

| Flag | Meaning |
| --- | --- |
| `-t` | Start in thumbnail grid mode |
| `-f` | Start in fullscreen |
| `-b` | Hide bottom status bar |
| `-H` | Include hidden dotfiles |
| `-o` | Print marked image paths to stdout on quit |
| `-n <num>` | Start at 1-based index `<num>` |
| `-h` / `--help` | Show usage |
| `-v` / `--version` | Show version |

## Supported formats

`.jpg`, `.jpeg`, `.png`, `.gif`, `.webp`, `.heic`, `.heif`, `.avif`, `.jxl`, `.tif`, `.tiff`, `.bmp`, `.ico`, `.svg`, `.nef`, `.ppm`, `.ff`
