# Dialogue Highlight (`dialoguehighlight.koplugin`)

**Version 0.1.0** — A KOReader plugin that visually distinguishes spoken dialogue in reflowable ebooks without altering the book file or breaking reflow.

## Features

- **Three visual styles:**
  - **Embolden (e-ink):** Enhances stroke weight of dialogue text directly on the framebuffer using a fast LuaJIT FFI `TYPE_BB8` lookup table + `+1px` horizontal ink shift with a noise floor (`d < 12`) so e-ink backgrounds remain crisp. Automatically adapts to light, sepia, and dark (night) modes and all 4 screen rotations, with a generic fallback for 4-bit grayscale and RGB buffers.
  - **Background shade:** Draws a subtle, medium, or strong background tint behind dialogue spans.
  - **Underline:** Draws a clean underline beneath dialogue spans.
- **Three strength levels:** `Subtle`, `Medium`, and `Strong`.
- **Configurable quotation styles:**
  - Curly double quotes (`“…”`) — enabled by default
  - Straight double quotes (`"…"`) — enabled by default
  - Guillemets (`«…»`) — enabled by default
  - CJK corner brackets (`「…」` / `『…』`) — enabled by default
  - Curly single quotes (`‘…’`) — optional (disabled by default to avoid apostrophe/contraction false positives)
- **Cross-page dialogue support:** Tracks dialogue spans that cross page breaks so quotes starting on the previous page or continuing onto the next page stay highlighted cleanly.
- **Zero-crash safety & caching:** Caches detected boxes per page/layout, skips scanning during active text selection or search, skips offscreen thumbnails, and wraps both detection and rendering in `pcall`.
- **Gesture / Dispatcher action:** Registers `Toggle dialogue highlight` (`toggle_dialogue_highlight`) so you can bind it to any tap, swipe, or hardware button in KOReader's Gesture Manager.

## Supported Devices & Formats

- **Devices:** Any device running KOReader (Kindle, Kobo, PocketBook, Boox/Android, Linux, macOS, etc.).
- **Formats:** Reflowable CREngine documents (EPUB, FB2, MOBI, AZW3, TXT, HTML, RTF, DOC, CHM, etc.). Fixed-layout documents (PDF, DjVu, CBZ) are automatically ignored.

## Installation

1. Download `dialoguehighlight.koplugin.zip` from the [Releases](../../releases) page (or clone this repository).
2. Extract the `dialoguehighlight.koplugin` folder into your KOReader `plugins/` directory:
   - **Kindle:** `/mnt/us/koreader/plugins/dialoguehighlight.koplugin/`
   - **Kobo:** `.adds/koreader/plugins/dialoguehighlight.koplugin/`
   - **Android:** `/sdcard/koreader/plugins/dialoguehighlight.koplugin/`
   - **Desktop / Linux:** `~/.config/koreader/plugins/dialoguehighlight.koplugin/`
3. Restart KOReader and open any EPUB or other reflowable book.

## Usage & Settings

Open the top menu while reading a book and go to **Tools → Dialogue highlight**:

- **Enable:** Turn dialogue highlighting on or off.
- **Style:** Choose `Embolden (e-ink)`, `Background shade`, or `Underline`.
- **Strength:** Choose `Subtle`, `Medium`, or `Strong`.
- **Quote styles:** Enable or disable individual quotation mark sets.

Settings are persisted in `<KOReader settings dir>/dialogue_highlight.lua`.

You can also assign **Toggle dialogue highlight** to a gesture via **Settings → Taps and gestures → Gesture manager**.

## How It Works

1. `main.lua` subclasses `WidgetContainer` (`is_doc_only = true`) and registers itself as a `ReaderView` module (`dialogue_highlight`) on CREngine documents.
2. During `ReaderView:paintTo`, `dialogue_finder.lua` queries CREngine's native search API directly (`doc._document:findText` / `doc._document:clearSelection`, bypassing `doc:findText` so KOReader's render buffer is never invalidated), merges same-line bounding boxes, handles cross-page spans, and caches the result for the current page and layout.
3. `dialogue_renderer.lua` applies the selected style (`embolden`, `shade`, or `underline`) to each screen-space bounding box on the active `Blitbuffer`.
4. Layout, typography, view mode, and document lifecycle events (`DocumentRerendered`, `DocumentPartiallyRerendered`, `SetDimensions`, `RestoreDimensions`, `SetVisiblePages`, `SetStatusLine`, `ChangeViewMode`, `RenderingModeUpdate`, `ColorRenderingUpdate`, `ToggleHideNonlinear`, `CloseDocument`) automatically invalidate the cache.

## Known Limitations

- Multi-paragraph English dialogue that omits closing quotation marks at the end of intermediate paragraphs cannot be matched across separate `<p>` blocks by CREngine's per-block regex engine.
- A single uninterrupted quote spanning 3 or more pages is carried over cleanly during sequential reading, but jumping directly to an uncached middle page that contains neither the opening nor closing quotation mark will not detect it until the opening page is visited.

## Development & Tests

Run the local verification scripts from the plugin root (requires Python 3.10+ and Pillow for the visual test):

```bash
python tests/check_lua.py
python tests/test_quotes.py
python tests/visual_embolden_test.py
```

- `tests/check_lua.py` — Runs `luajit`/`luac` when available on `PATH` and performs a Python-based Lua 5.1/LuaJIT syntax, block-balance, `require`, and module-contract check.
- `tests/test_quotes.py` — Tests dialogue quote patterns across curly double, straight double, guillemets, CJK brackets, curly single, contractions/apostrophes, cross-page quotes, and nested/adjacent quotes.
- `tests/visual_embolden_test.py` — Renders sample text using the `TYPE_BB8` LUT + `+1px` horizontal ink-shift emboldening algorithm (noise floor `d < 12`) at normal, subtle, medium, and strong strengths across Light, Sepia, and Dark themes into `tests/embolden_comparison.png`.

## License

MIT License — Copyright (c) 2026 lambda3141. See [LICENSE](LICENSE).
