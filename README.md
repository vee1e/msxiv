<div align="center">

# msxiv

**A fast, keyboard-first image viewer for macOS.** Open any photo, flip through the whole folder without waiting, and browse in a Liquid Glass window built for Vim keys and trackpad gestures.

![msxiv overview](assets/hero.png)

</div>

## What it does

macOS Preview takes too long to move through folders, ignores sibling images when you double-click a single file, and has no Vim navigation. `msxiv` brings the `nsxiv` workflow natively to macOS.

- **Opens right away.** Double-click a photo in Finder or run `msxiv photo.jpg` from the terminal. The image appears immediately while the rest of the folder loads in the background.
- **Liquid Glass that fits the photo.** The window softly reflects the colors of the image you are viewing. Transparent PNGs keep a clean dark backing behind their borders so edges stay readable, and you can press `B` anytime to switch to desktop glass.
- **Built for large folders.** Jump into a smooth thumbnail grid with `Return`, mark images with `m`, and print marked paths on quit with `-o` for shell pipelines.
- **Keyboard and trackpad native.** Full Vim keybindings for browsing, panning, zooming, rotating, flipping, and inverting colors, plus native pinch-to-zoom, two-finger scroll, and click-drag pan.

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
| `m` | Mark / unmark current image |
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

## Supported formats

`.jpg`, `.jpeg`, `.png`, `.gif`, `.webp`, `.heic`, `.heif`, `.avif`, `.jxl`, `.tif`, `.tiff`, `.bmp`, `.ico`, `.svg`, `.nef`, `.ppm`, `.ff`
