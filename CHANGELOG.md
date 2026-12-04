# Changelog

All notable changes to `dialoguehighlight.koplugin` are documented in this file.

## [0.2.3] - 2026-12-04

### Performance
- **Per-pass Lua pre-filtering**: Pre-filters visible page text in Lua before calling CREngine's `findText`, gating `quotation_dash` and straight-quote `multiparagraph_english` on actual line-leading delimiters and triggering `curly_single` on opening `‘` (U+2018) rather than apostrophe `’` (U+2019), eliminating wasted full-book EOF scans.
- **3-page lookahead span caching**: Buckets XPointer spans returned across CREngine's 3-page forward search window by page and tracks the verified prefetched horizon, cutting `findText` calls by >= 60% during sequential forward page turns while preserving cross-page quotes, 2-page mode, and random jumps.
- **Overlap-filter fast skip & `MAX_HITS` cap**: Skips redundant overlap filtering when only a single non-overlapping pass runs and caps `MAX_HITS` at `256` to bound worst-case CREngine scan work.
- **4-byte BB8 background skip & RGB24/RGB32 FFI fast paths**: Adds alignment-safe 4-byte `uint32_t` background skipping for `dim_narration` on `TYPE_BB8` buffers and direct LuaJIT FFI paths for `TYPE_BBRGB24`/`TYPE_BBRGB32` across `tint`, `tint_embolden`, `dim_narration`, and `dim_dialogue` (preserving night-mode parity across normal, Android, and software-invert RGB devices).
- **Gated `dim_narration` rect queries in `main.lua`**: Calls `computeContentRect` and `collectProtectBoxes` only when `self.style == "dim_narration"`, avoiding two `pcall` document queries and table allocations on every paint for the other six styles.

### Tests
- Added `tests/test_perf.py` covering static optimization contracts, CREngine `findText` pre-filter & 3-page lookahead simulation, BB8 4-byte alignment parity, and RGB24/RGB32 night-mode FFI parity.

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
