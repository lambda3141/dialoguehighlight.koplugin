# Changelog

All notable changes to `dialoguehighlight.koplugin` are documented in this file.

## [0.3.1] - 2026-12-14

### Fixed
- **Old-KOReader search warning**: when KOReader is both missing an internal and too old to search across inline tags, the message now mentions both instead of only the missing internal. A `findText` that cannot be identified as KOReader's search wrapper no longer risks a false "too old" warning.

## [0.3.0] - 2026-12-14

### Added
- **More quotation conventions**: `Low-high` („…“ / „…”) for German, Czech, Polish, Hungarian and Romanian; `Reversed guillemets` (»…«) for German and Danish; and `Same-sided` (”…”) for Swedish and Finnish. All are off by default and work alongside the existing styles without highlighting the narration between quotes.
- **Quote-style detection**: **This book → Detect quote styles for this book** samples about 20 pages spread across the book, works out which quote marks its dialogue uses (including »…« vs «…» orientation, British single quotes, quotation dashes and unclosed multi-paragraph quotes), and saves them as the book's quote-style override. An opt-in **Auto-detect quote styles for new books** setting runs this once, in the background, the first time a book is opened.
- **Ignore short quotes without punctuation** (optional, off by default): skips scare quotes and titles such as “so-called” or “The Raven” (up to a configurable 1–8 words, default 3), while short replies that carry their own punctuation, like “No.” or “Wait—”, are still highlighted.
- **KOReader compatibility check**: on opening a book the plugin checks the KOReader internals it relies on. If a required one is missing, highlighting is turned off for that book instead of misbehaving; if an optional one is missing, the affected feature is named. Either way the details are logged and a message is shown once per KOReader version. It also warns when KOReader is too old to search across inline tags, which leaves dialogue that mixes italic or bold with normal text only partly highlighted or not highlighted, and asks the user to update KOReader ([#2](https://github.com/lambda3141/dialoguehighlight.koplugin/issues/2)).

### Changed
- **Color-only styles on e-ink**: `Text tint` and `Text tint + embolden` are greyed out and labelled "color screens only" when color rendering is off, the Style summary notes when a color style is being shown as Embolden, and **Cycle dialogue highlight style** skips them on grayscale screens.
- **Renderer cleanup**: `dialogue_renderer.lua` is about 450 lines shorter. Light and dark page handling share one loop, the RGB24 and RGB32 fast paths share per-pixel functions, and Dim narration and Dim dialogue share their row and span code. The refactor alone produces byte-for-byte identical output to 0.2.4 across every buffer type, rotation, night mode, style and strength; the only rendering change in this release is the tint fix below.

### Fixed
- **Tint palette in night mode**: `Text tint` and `Text tint + embolden` picked the dark-page palette (pale ink) when a dark-background book was shown inverted (Android night mode, hardware-inverted e-ink night mode, or software-inverted RGB night mode), so dialogue appeared as pale color on a light page. They now use the palette for the background actually on screen.
- README version header and the style list in "How It Works".

## [0.2.4] - 2026-12-04

### Fixed
- **Cross-page straight-quote parity**: Merges carryover and backward inline spans into the forward scan before overlap filtering so mid-block page breaks inside straight double quotes (`"..."`) never drop spoken dialogue or highlight inter-quote narration.
- **HW-inverted color e-ink night mode & Kaleido waveforms**: Detects hardware-inverted night mode (`Screen.night_mode` with `bb:getInverse() == 0`) for RGB tint, shade, and underline presets, and sets `dithered` on Kaleido color e-ink devices so colored dialogue uses color refresh waveforms.
- **Overlays, Dictionary, and Find All**: Checks the per-page box cache before overlay/search guards so menus, toasts, Find All, and Dictionary popups do not hide cached highlights or clear active selections.
- **Multi-page quote jumps, scroll clamping, and nested single quotes**: Relaxes the mid-paragraph backward-scan trigger for full-page quote interiors, clamps the scroll-mode lookahead window when a pass is pre-filtered or truncated, and closes `curly_single` cleanly before `”`, `"`, `»`, and `}`.
- **Per-book Enable toggle & menu summaries**: Top-level `Enable` checkbox now reflects and toggles the active per-book override when set; `Style`, `Color preset`, and `Strength` show current values in the menu, and `Color preset` is gated to color-capable screens and styles.

### Performance
- **Fast RGB embolden (`emboldenRGBFast`)**: Adds direct FFI `int32_t*` and byte fast paths with left-neighbor carry for `embolden` on `TYPE_BBRGB32` and `TYPE_BBRGB24` displays.
- **Faster 32-bit ARM e-ink rendering**: Uses signed `int32_t*` background skipping and in-register byte extraction in `dimBB8ContiguousSpan`, reuses it in `dimDialogueBB8`, adds left-pixel carry and background early-skip in `emboldenBB8`, and hoists inner row-span helpers out of `dimNarrationBB8` and `dimNarrationRGBFast`.

## [0.2.3] - 2026-12-04

### Performance
- **Eliminated wasted full-book scans**: Pre-filters visible page text in Lua before calling CREngine's `findText`, gating `quotation_dash` and straight-quote `multiparagraph_english` on actual line-leading delimiters and triggering `curly_single` on opening `‘` (U+2018) rather than apostrophe `’` (U+2019).
- **3-page lookahead span caching**: Caches XPointer spans returned across CREngine's 3-page forward search window so roughly 2 out of every 3 sequential forward page turns skip regex scanning altogether while preserving cross-page quotes, 2-page mode, and random jumps.
- **Faster per-page detection & paint**: Skips redundant overlap sorting on single non-overlapping quote passes, caps `MAX_HITS` at `256`, and computes `dim_narration` content/highlight rects only when `Dim narration` is active.
- **Faster e-ink `Dim narration` & color RGB rendering**: Adds alignment-safe 4-byte `uint32_t` background skipping for `dim_narration` on `TYPE_BB8` e-ink screens and direct LuaJIT FFI fast paths for `TYPE_BBRGB24`/`TYPE_BBRGB32` across `Text tint`, `Text tint + embolden`, `Dim narration`, and `Dim dialogue` (preserving night-mode colors across normal, Android, and software-invert RGB devices).

### Fixed
- Cleared CREngine's internal selection immediately after visible-text pre-checks, guarded against regex-complexity errors poisoning EOF caching, and preserved mid-paragraph continuations for `quotation_dash` and `multiparagraph_english` on scroll rescans and random page jumps.

## [0.2.2] - 2026-12-01

### Added
- **Dim dialogue (`dim_dialogue`)**: Inverse of `Dim narration` — softens spoken dialogue toward the background while keeping narration and saved highlights at full contrast, with a fast `TYPE_BB8` FFI path across all 4 rotations and a generic fallback for BB4/BB8A/RGB buffers. Included in the Style menu and `cycle_dialogue_highlight_style` Dispatcher action.

## [0.2.1] - 2026-11-30

### Fixed
- **Mid-paragraph multi-paragraph English dialogue**: Split `multiparagraph_english` in `dialogue_finder.lua` so unclosed curly opening quotes (`“[^“”\r\n]+$`) run in the inline pass and match both paragraph-start and mid-paragraph continuations (for example, `“First clause,” she says. “Long speech continuing across paragraphs.`), while keeping symmetric straight double quotes `^`-anchored.
- Added regression test coverage in `tests/test_quotes.py` for mid-paragraph unclosed curly dialogue after dialogue tags and narration.

## [0.2.0] - 2026-11-30

### Added
- **RGB text color tinting (`tint`) and combined tint + embolden (`tint_embolden`)**: Anti-aliasing-preserving text color tinting on RGB buffers (`bb:isRGB()`), adapting to light, sepia, and dark modes with safe grayscale embolden fallback on BB8/BB4 screens.
- **Six readable color presets**: `Navy`, `Warm brown`, `Forest green`, `Burgundy`, `Slate`, and `Amber`, each with tuned light/sepia and dark-mode palettes used across `Text tint`, `Text tint + embolden`, `Background shade`, and `Underline` on color screens.
- **Colored background shading on RGB screens**: Uses `blendRectRGB32` with the selected color preset on RGB displays while preserving grayscale `darkenRect`/`lightenRect` shading on e-ink.
- **Dim narration (`dim_narration`)**: Keeps spoken dialogue and saved highlights at full contrast while softening non-dialogue text inside the page content area (respecting page margins, header, footer, and saved highlights), with a fast `TYPE_BB8` FFI path across all 4 rotations and a generic fallback for BB4/BB8A/RGB.
- **Per-book overrides**: Save per-book enabled state (`Use global`, `Force on`, `Force off`) and per-book quote style overrides in KOReader `doc_settings`, with a one-tap `Reset book overrides` option.
- **Quotation-dash and multi-paragraph English dialogue**: Added toggleable `quotation_dash` (paragraph-leading `—` / `―` dialogue) and `multiparagraph_english` (unclosed opening `“` or `"` paragraphs) quote styles using a separate `^`-hoisted CREngine regex pass.
- **Custom strength tuning**: Added `Custom…` strength preset with a `MultiInputDialog` to configure contrast gain (`1.00–2.00`) and horizontal stroke shift (`0.00–1.00`).
- **Cycle style Dispatcher action**: Registered `cycle_dialogue_highlight_style` alongside `toggle_dialogue_highlight` so users can bind style cycling to gestures.

### Fixed
- **Night-mode RGB color inversion**: Handled `bb:getInverse() == 1` across both Android (`canUseCbb() == true`) and non-Android software-invert RGB devices (`canUseCbb() == false`) so RGB tint, shade, and underline display accurate colors in dark mode.
- **Scroll-mode content rect**: Avoided applying page-only top/bottom margins and CREngine header height when computing the `dim_narration` region in scroll view mode.
- **Menu & highlight edge cases**: Added `TouchMenu` `keep_menu_open` and `check_callback_updates_menu` flags, guarded `highlight_visible ~= false`, clarified the top-level Enable label when overridden per book, and added `NaN` guards on custom strength parameters.

### Tests & Tooling
- Extended `tests/check_lua.py`, `tests/test_quotes.py` (19 tests), and `tests/visual_embolden_test.py` (embolden, RGB tint, and dim narration comparison panels with `FONT_PATH` / cross-platform system font fallbacks).

## [0.1.0] - 2026-11-29

### Added
- Initial release with `embolden`, `shade`, and `underline` styles (`subtle`, `medium`, `strong`), fast `TYPE_BB8` FFI emboldening across all 4 rotations, cross-page dialogue carryover, five quote styles (`curly_double`, `straight_double`, `guillemets`, `cjk_brackets`, `curly_single`), and the `toggle_dialogue_highlight` Dispatcher action.
