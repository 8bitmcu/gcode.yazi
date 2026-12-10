# gcode.yazi

[Yazi](https://github.com/sxyazi/yazi) previewer and spotter for 3D-printer G-code files. It shows
the thumbnail your slicer embedded in the file alongside a compact print summary (print time,
filament, material, layer height, temps, printer), instead of a wall of `G1` moves. When a file has
no thumbnail, it falls back to parsed print metadata (or Yazi's built-in `code` previewer). Pressing
`Tab` opens the spotter with full slicer metadata.

Works with plain-text G-code (`.gcode`, `.gco`) and Prusa's binary G-code (`.bgcode`), and with PNG,
JPG and QOI thumbnails. When a file has several thumbnails (e.g. a small one for the printer list and
a large one for the printer screen), the largest is shown. Thumbnails are stored in Yazi's preview
cache, so each file is only decoded once until it changes.

![gcode_preview](gcode_preview.png)

## Requirements

- Yazi v26.x or newer
- A terminal Yazi can show images in (kitty, WezTerm, Ghostty, iTerm2, foot/sixel, ...)
- For image previews, G-code with an embedded PNG, JPG or QOI thumbnail (see [Slicer setup](#slicer-setup))

## Installation

```sh
ya pkg add 8bitmcu/gcode
```

Or manually:

```sh
# Linux / macOS
git clone https://github.com/8bitmcu/gcode.yazi.git ~/.config/yazi/plugins/gcode.yazi

# Windows
git clone https://github.com/8bitmcu/gcode.yazi.git %AppData%\yazi\config\plugins\gcode.yazi
```

## Configuration

Add to your `~/.config/yazi/yazi.toml`:

```toml
[plugin]
prepend_preloaders = [
	{ url = "*.{gcode,gco,bgcode}", run = "gcode" },
]
prepend_previewers = [
	{ url = "*.{gcode,gco,bgcode}", run = "gcode" },
]
prepend_spotters = [
	{ url = "*.{gcode,gco,bgcode}", run = "gcode" },
]
```

The preloader and spotter are optional. With the preloader, thumbnails are decoded in the background
before you hover the file; without it, they're decoded on first preview. With the spotter, pressing
`Tab` shows full slicer and print metadata (PrusaSlicer, OrcaSlicer, Bambu Studio, Cura, and
`.bgcode`).

## Slicer setup

The thumbnail has to be in the G-code. Most slicers only write one if you ask them to:

- **PrusaSlicer / SuperSlicer**: Printer Settings → General → Firmware → *G-code thumbnails*, e.g.
  `32x32/PNG, 400x300/QOI`. Any of PNG, JPG or QOI works. *Supports binary G-code* on the same page
  switches the output to `.bgcode`.
- **OrcaSlicer**: Printer Settings → Basic information → *G-code thumbnails*, format
  `PNG`, `JPG` or `QOI`.
- **Cura**: Extensions → Post Processing → Modify G-Code → add *Create Thumbnail*.

In text G-code the plugin reads the `; thumbnail begin` / `; thumbnail_PNG|JPG|JPEG|QOI begin`
blocks in the comment header (ignoring non-image blocks like `thumbnail_COLPIC`) and stops at the
first G-code command. Print metadata is read from header comments and the last 64 KB footer. In
`.bgcode` it reads uncompressed thumbnail and INI metadata blocks up to the first G-code block.

## Limitations

- Local files only (not files on Yazi's remote/VFS providers).

## License

MIT, see [LICENSE](LICENSE).
