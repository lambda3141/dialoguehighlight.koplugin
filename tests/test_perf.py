#!/usr/bin/env python3
"""Performance and behavioral verification suite for Dialogue Highlight v0.2.3.

Zero external dependencies (Python 3.10+ stdlib only); also runs LuaJIT
directly if `luajit` is found on PATH.

Covers:
  1. Static source & contract verification for v0.2.3 optimizations in
     `main.lua`, `_meta.lua`, `dialogue_finder.lua`, and `dialogue_renderer.lua`.
  2. Faithful CREngine `findText` simulation (`searchHeight = 2 * pageHeight`,
     `firstFoundTextY` EOF scan on 0 matches) verifying:
       - Per-pass Lua pre-filtering (zero anchored `findText` calls and zero
         EOF scans on curly-quote books with inline em-dashes; zero `findText`
         calls on narration-only pages with contractions when `curly_single`
         is enabled).
       - 3-page lookahead span caching (>= 60% reduction in `findText` calls
         across a 10-page chapter with identical dialogue spans, including
         cross-page quotes, 2-page mode, `MAX_HITS` truncation safety, random
         page jumps, and anchored dialogue on prefetched pages).
  3. `TYPE_BB8` 4-byte aligned `uint32_t` background-skip dimming parity &
     benchmark across all 4 rotations, unaligned x0/width/stride, and
     Light/Sepia/Dark backgrounds.
  4. `TYPE_BBRGB24` / `TYPE_BBRGB32` FFI night-mode parity & benchmark across
     all 3 device modes (`getInverse()==0`, Android `getInverse()==1 &
     canUseCbb()==true`, SW-invert `getInverse()==1 & canUseCbb()==false`) for
     `tint`, `tint_embolden`, `dim_narration`, and `dim_dialogue`.
"""

from __future__ import annotations

import math
import re
import shutil
import struct
import subprocess
import time
import unittest
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Set, Tuple

ROOT = Path(__file__).resolve().parent.parent
MAIN_PATH = ROOT / "main.lua"
META_PATH = ROOT / "_meta.lua"
FINDER_PATH = ROOT / "dialogue_finder.lua"
RENDERER_PATH = ROOT / "dialogue_renderer.lua"

# Unicode characters used in quote patterns
LDQUO = "\u201C"  # “
RDQUO = "\u201D"  # ”
LSQUO = "\u2018"  # ‘
RSQUO = "\u2019"  # ’
LAQUO = "\u00AB"  # «
RAQUO = "\u00BB"  # »
EMDASH = "\u2014"  # —
HORBAR = "\u2015"  # ―

NOISE_FLOOR = 12
DIM_FACTORS = {"subtle": 0.25, "medium": 0.42, "strong": 0.58}
TINT_BLENDS = {"subtle": 0.55, "medium": 0.80, "strong": 1.00}
EMBOLDEN_PARAMS = {
    "subtle": (1.15, 0.35),
    "medium": (1.30, 0.60),
    "strong": (1.50, 0.85),
}
COLOR_PRESETS = {
    "navy": {"light": (24, 62, 128), "dark": (138, 184, 245)},
    "warm_brown": {"light": (122, 62, 24), "dark": (228, 178, 128)},
    "forest_green": {"light": (24, 98, 56), "dark": (132, 212, 162)},
    "burgundy": {"light": (134, 28, 52), "dark": (236, 146, 164)},
    "slate": {"light": (56, 78, 102), "dark": (172, 194, 218)},
    "amber": {"light": (154, 88, 14), "dark": (244, 196, 112)},
}

# Summary metrics collected during test runs for clean reporting
PERF_SUMMARY: List[str] = []


# ---------------------------------------------------------------------------
# Part 1: Faithful CREngine `findText` + v0.2.3 Lookahead / Pre-filter Model
# ---------------------------------------------------------------------------

INLINE_PATTERNS = {
    "curly_double": f"{LDQUO}[^{LDQUO}{RDQUO}]+{RDQUO}",
    "straight_double": r'"[^"]+"',
    "guillemets": f"{LAQUO}[^{LAQUO}{RAQUO}]+{RAQUO}",
    "curly_single": (
        f"{LSQUO}(?:[^{LSQUO}{RSQUO}]|"
        f"{RSQUO}(?=[^\\s.,;:!?\\)\\]\u2026{EMDASH}\u2013]))+{RSQUO}"
    ),
    "multiparagraph_curly": f"{LDQUO}[^{LDQUO}{RDQUO}\\r\\n]+$",
}

ANCHORED_PATTERNS = {
    "quotation_dash": (
        f"^[^\\S\\r\\n]*[{EMDASH}{HORBAR}]"
        f"[ \\t\u00A0\u2009\u202F{EMDASH}{HORBAR}]*[^\\s{EMDASH}{HORBAR}][^\\r\\n]*$"
    ),
    "multiparagraph_straight": r'^[^\S\r\n]*"[^"\r\n]+$',
}


@dataclass(frozen=True)
class Block:
    block_id: int
    start_page: int
    end_page: int
    y: int
    text: str


@dataclass(frozen=True)
class SpanHit:
    block_id: int
    start_off: int
    end_off: int
    start_page: int
    end_page: int
    text: str


class MockCREngine:
    """Simulates CREngine's `findTextEnhanced` window & EOF-scan behavior.

    Models `cre.cpp` / `lvtinydom.cpp`:
      - `searchHeight = 2 * page_height`
      - `searchHeightCheckStartY = (current_page + 1) * page_height + 1`
      - Forward scan starts at `current_page`, sets `firstFoundTextY` on the
        first match, and stops once `block.y > firstFoundTextY + searchHeight`
        or `len(hits) >= max_hits`.
      - When 0 matches are found, `firstFoundTextY` is never set and CREngine
        scans all blocks until EOF (`eof_scans += 1`).
    """

    def __init__(self, blocks: Sequence[Block], num_pages: int, page_height: int = 1000) -> None:
        self.blocks = list(blocks)
        self.num_pages = num_pages
        self.page_height = page_height
        self.find_calls = 0
        self.anchored_find_calls = 0
        self.inline_find_calls = 0
        self.backward_find_calls = 0
        self.eof_scans = 0
        self.blocks_scanned = 0

    def reset_stats(self) -> None:
        self.find_calls = 0
        self.anchored_find_calls = 0
        self.inline_find_calls = 0
        self.backward_find_calls = 0
        self.eof_scans = 0
        self.blocks_scanned = 0

    def visible_text(self, pages: Sequence[int]) -> str:
        page_set = set(pages)
        lines: List[str] = []
        for blk in self.blocks:
            if any(p in page_set for p in range(blk.start_page, blk.end_page + 1)):
                lines.append(blk.text)
        return "\n".join(lines)

    def find_text(
        self,
        pattern: str,
        current_page: int,
        reverse: bool = False,
        max_hits: int = 256,
        is_anchored: bool = False,
    ) -> List[SpanHit]:
        self.find_calls += 1
        if reverse:
            self.backward_find_calls += 1
        elif is_anchored:
            self.anchored_find_calls += 1
        else:
            self.inline_find_calls += 1

        pat = re.compile(pattern)
        hits: List[SpanHit] = []
        search_height = 2 * self.page_height

        if not reverse:
            check_start_y = (current_page + 1) * self.page_height + 1
            first_found_y: Optional[int] = None
            stopped_early = False

            for blk in self.blocks:
                if blk.end_page < current_page:
                    continue
                if first_found_y is not None and blk.y > first_found_y + search_height:
                    stopped_early = True
                    break
                self.blocks_scanned += 1
                offs = 0
                while offs < len(blk.text):
                    m = pat.search(blk.text, offs)
                    if not m:
                        break
                    if first_found_y is None:
                        first_found_y = max(blk.y, check_start_y)
                    # Determine page span of this match within the block
                    if blk.start_page == blk.end_page:
                        sp, ep = blk.start_page, blk.end_page
                    else:
                        # Cross-page block: split proportionally by char offset
                        mid = len(blk.text) // 2
                        sp = blk.start_page if m.start() < mid else blk.end_page
                        ep = blk.start_page if m.end() <= mid else blk.end_page
                    hits.append(
                        SpanHit(
                            block_id=blk.block_id,
                            start_off=m.start(),
                            end_off=m.end(),
                            start_page=sp,
                            end_page=ep,
                            text=blk.text[m.start() : m.end()],
                        )
                    )
                    if len(hits) >= max_hits:
                        stopped_early = True
                        break
                    offs = m.start() + 1
                if len(hits) >= max_hits:
                    break

            if not stopped_early:
                self.eof_scans += 1
        else:
            # Backward scan from current_page - 1 toward start of book
            check_start_y = current_page * self.page_height
            first_found_y = None
            for blk in reversed(self.blocks):
                if blk.start_page > current_page:
                    continue
                if first_found_y is not None and blk.y < first_found_y - search_height:
                    break
                self.blocks_scanned += 1
                offs = 0
                while offs < len(blk.text):
                    m = pat.search(blk.text, offs)
                    if not m:
                        break
                    if first_found_y is None:
                        first_found_y = min(blk.y, check_start_y)
                    if blk.start_page == blk.end_page:
                        sp, ep = blk.start_page, blk.end_page
                    else:
                        mid = len(blk.text) // 2
                        sp = blk.start_page if m.start() < mid else blk.end_page
                        ep = blk.start_page if m.end() <= mid else blk.end_page
                    hits.append(
                        SpanHit(
                            block_id=blk.block_id,
                            start_off=m.start(),
                            end_off=m.end(),
                            start_page=sp,
                            end_page=ep,
                            text=blk.text[m.start() : m.end()],
                        )
                    )
                    if len(hits) >= max_hits:
                        break
                    offs = m.start() + 1
                if len(hits) >= max_hits:
                    break

        return hits


def filter_overlapping_hits(hits: Sequence[SpanHit]) -> List[SpanHit]:
    """Equivalent of `filterOverlappingRanges`: sort by (block, start, -len) and drop overlaps."""
    ordered = sorted(hits, key=lambda h: (h.block_id, h.start_off, -(h.end_off - h.start_off)))
    out: List[SpanHit] = []
    for h in ordered:
        if not out or h.block_id != out[-1].block_id or h.start_off >= out[-1].end_off:
            out.append(h)
    return out


def has_line_leading_quotation_dash(text: str) -> bool:
    """Lua pre-filter equivalent: true iff a line starts with — or ― followed by non-dash text."""
    for line in text.splitlines():
        stripped = line.lstrip(" \t\u00A0\u2009\u202F")
        if stripped.startswith((EMDASH, HORBAR)):
            rest = stripped.lstrip(f" \t\u00A0\u2009\u202F{EMDASH}{HORBAR}")
            if rest:
                return True
    return False


def has_line_leading_unclosed_straight_quote(text: str) -> bool:
    """Lua pre-filter equivalent: true iff a line starts with an unclosed straight `"`."""
    for line in text.splitlines():
        stripped = line.lstrip(" \t\u00A0\u2009\u202F")
        if stripped.startswith('"') and len(stripped) > 1 and '"' not in stripped[1:]:
            return True
    return False


def visible_has_inline_trigger(text: str, cfg: Dict[str, bool], allow_closing_single: bool = False) -> bool:
    """Per-style inline pre-filter (triggers `curly_single` on opening ‘ U+2018)."""
    if cfg.get("curly_double") and (LDQUO in text or RDQUO in text):
        return True
    if cfg.get("straight_double") and '"' in text:
        return True
    if cfg.get("guillemets") and (LAQUO in text or RAQUO in text):
        return True
    if cfg.get("curly_single"):
        if LSQUO in text:
            return True
        if allow_closing_single and RSQUO in text:
            return True
    if cfg.get("multiparagraph_english") and LDQUO in text:
        return True
    return False


def build_patterns(cfg: Dict[str, bool]) -> Tuple[Optional[str], Optional[str]]:
    inline_parts: List[str] = []
    anchored_parts: List[str] = []
    if cfg.get("curly_double"):
        inline_parts.append(INLINE_PATTERNS["curly_double"])
    if cfg.get("straight_double"):
        inline_parts.append(INLINE_PATTERNS["straight_double"])
    if cfg.get("guillemets"):
        inline_parts.append(INLINE_PATTERNS["guillemets"])
    if cfg.get("curly_single"):
        inline_parts.append(INLINE_PATTERNS["curly_single"])
    if cfg.get("multiparagraph_english"):
        inline_parts.append(INLINE_PATTERNS["multiparagraph_curly"])
        anchored_parts.append(ANCHORED_PATTERNS["multiparagraph_straight"])
    if cfg.get("quotation_dash"):
        anchored_parts.append(ANCHORED_PATTERNS["quotation_dash"])

    inline_pat = "|".join(inline_parts) if inline_parts else None
    if not anchored_parts:
        anchored_pat = None
    elif len(anchored_parts) == 1:
        anchored_pat = anchored_parts[0]
    else:
        stripped = [p[1:] if p.startswith("^") else p for p in anchored_parts]
        anchored_pat = "^(?:" + "|".join(stripped) + ")"
    return inline_pat, anchored_pat


class ReferenceUncachedFinder:
    """Non-cached reference finder (scans every page fresh, no lookahead)."""

    def __init__(self, max_hits: int = 2048) -> None:
        self.max_hits = max_hits

    def get_spans_for_pages(
        self, engine: MockCREngine, visible_pages: Sequence[int], cfg: Dict[str, bool]
    ) -> List[SpanHit]:
        inline_pat, anchored_pat = build_patterns(cfg)
        page_set = set(visible_pages)
        cur_page = min(visible_pages)
        raw: List[SpanHit] = []
        if inline_pat:
            raw.extend(engine.find_text(inline_pat, cur_page, reverse=False, max_hits=self.max_hits))
            if cur_page > 1:
                raw.extend(engine.find_text(inline_pat, cur_page, reverse=True, max_hits=self.max_hits))
        if anchored_pat:
            raw.extend(
                engine.find_text(
                    anchored_pat, cur_page, reverse=False, max_hits=self.max_hits, is_anchored=True
                )
            )
            if cur_page > 1:
                raw.extend(
                    engine.find_text(
                        anchored_pat, cur_page, reverse=True, max_hits=self.max_hits, is_anchored=True
                    )
                )
        # Deduplicate exact hits then apply overlap filter and keep visible-page hits
        unique = list({(h.block_id, h.start_off, h.end_off): h for h in raw}.values())
        filtered = filter_overlapping_hits(unique)
        return [
            h
            for h in filtered
            if any(p in page_set for p in range(h.start_page, h.end_page + 1))
        ]


class LookaheadPrefilterFinder:
    """Models v0.2.3 per-pass Lua pre-filtering + 3-page lookahead span caching."""

    def __init__(self, max_hits: int = 256) -> None:
        self.max_hits = max_hits
        self._page_spans: Dict[int, List[SpanHit]] = {}
        self._prefetched_inline: Set[int] = set()
        self._scanned_pages: Set[int] = set()

    def invalidate(self) -> None:
        self._page_spans.clear()
        self._prefetched_inline.clear()
        self._scanned_pages.clear()

    def get_spans_for_pages(
        self, engine: MockCREngine, visible_pages: Sequence[int], cfg: Dict[str, bool]
    ) -> List[SpanHit]:
        inline_pat, _ = build_patterns(cfg)
        cur_page = min(visible_pages)
        max_vis = max(visible_pages)
        page_set = set(visible_pages)
        vis_text = engine.visible_text(visible_pages)

        # 1. Inline pass: reuse lookahead-cached spans if all visible pages were prefetched
        inline_hits: List[SpanHit] = []
        if inline_pat:
            all_prefetched = all(p in self._prefetched_inline for p in visible_pages)
            if all_prefetched:
                for p in visible_pages:
                    inline_hits.extend(self._page_spans.get(p, ()))
            else:
                prev_scanned = (
                    cur_page <= 1
                    or (cur_page - 1) in self._scanned_pages
                    or (cur_page - 1) in self._prefetched_inline
                )
                if visible_has_inline_trigger(vis_text, cfg, allow_closing_single=not prev_scanned):
                    fwd = engine.find_text(inline_pat, cur_page, reverse=False, max_hits=self.max_hits)
                    truncated = len(fwd) >= self.max_hits
                    # Bucket returned spans by page
                    if not truncated:
                        max_start_page = max((h.start_page for h in fwd), default=0)
                        if len(fwd) == 0:
                            # EOF scan with 0 hits: all remaining pages have 0 inline hits
                            horizon_end = engine.num_pages
                        elif max_start_page > max_vis:
                            # All pages strictly before max_start_page were completely scanned
                            horizon_end = max_start_page - 1
                        else:
                            horizon_end = max_vis
                        # Filter overlapping offs++ / multi-style spans across the full window
                        # BEFORE bucketing into _page_spans (mirrors dialogue_finder.lua).
                        clean_fwd = filter_overlapping_hits(fwd)
                        for p in range(cur_page, horizon_end + 1):
                            self._prefetched_inline.add(p)
                            self._page_spans.setdefault(p, [])
                        for h in clean_fwd:
                            for p in range(h.start_page, h.end_page + 1):
                                if cur_page <= p <= horizon_end:
                                    self._page_spans.setdefault(p, []).append(h)
                    inline_hits.extend(fwd)

                    # Backward scan if cur_page > 1 and previous page was not scanned/prefetched
                    if cur_page > 1 and not prev_scanned:
                        bwd = engine.find_text(inline_pat, cur_page, reverse=True, max_hits=self.max_hits)
                        inline_hits.extend(bwd)

        # 2. Anchored passes: strictly gated per-page by Lua line-start pre-filter
        anchored_hits: List[SpanHit] = []
        active_anchored: List[str] = []
        if cfg.get("quotation_dash") and has_line_leading_quotation_dash(vis_text):
            active_anchored.append(ANCHORED_PATTERNS["quotation_dash"])
        if cfg.get("multiparagraph_english") and has_line_leading_unclosed_straight_quote(vis_text):
            active_anchored.append(ANCHORED_PATTERNS["multiparagraph_straight"])

        if active_anchored:
            if len(active_anchored) == 1:
                ap = active_anchored[0]
            else:
                ap = "^(?:" + "|".join(p[1:] if p.startswith("^") else p for p in active_anchored) + ")"
            anchored_hits.extend(
                engine.find_text(ap, cur_page, reverse=False, max_hits=self.max_hits, is_anchored=True)
            )
            if cur_page > 1 and (cur_page - 1) not in self._scanned_pages:
                anchored_hits.extend(
                    engine.find_text(ap, cur_page, reverse=True, max_hits=self.max_hits, is_anchored=True)
                )

        for p in visible_pages:
            self._scanned_pages.add(p)

        combined = inline_hits + anchored_hits
        unique = list({(h.block_id, h.start_off, h.end_off): h for h in combined}.values())
        filtered = filter_overlapping_hits(unique)
        return [
            h
            for h in filtered
            if any(p in page_set for p in range(h.start_page, h.end_page + 1))
        ]


# ---------------------------------------------------------------------------
# Part 2: BB8 4-byte Aligned `uint32_t` Background-Skip Parity & Benchmark
# ---------------------------------------------------------------------------

def build_dim_lut(bg: int, factor: float) -> bytes:
    """Exact replica of `dialogue_renderer.lua` `getDimLUT`."""
    is_dark = bg < 128
    keep = 1.0 - factor
    lut = bytearray(256)
    for c in range(256):
        d = (c - bg) if is_dark else (bg - c)
        if d < NOISE_FLOOR:
            lut[c] = c
        else:
            nv = int(math.floor(bg + (c - bg) * keep + 0.5))
            lut[c] = max(0, min(255, nv))
    return bytes(lut)


def bb8_traversal(rot: int, pw: int, ph: int, stride: int, x0: int, y0: int) -> Tuple[int, int, int]:
    """Exact replica of `dialogue_renderer.lua` `getBB8Traversal`."""
    if rot == 0:
        return y0 * stride + x0, 1, stride
    elif rot == 1:
        return x0 * stride + (pw - 1 - y0), stride, -1
    elif rot == 2:
        return (ph - 1 - y0) * stride + (pw - 1 - x0), -1, -stride
    else:  # rot == 3
        return (ph - 1 - x0) * stride + y0, -stride, 1


def dim_bb8_reference(
    buf: bytearray,
    rot: int,
    pw: int,
    ph: int,
    stride: int,
    x0: int,
    y0: int,
    x1: int,
    y1: int,
    dim_lut: bytes,
) -> None:
    """Byte-by-byte reference BB8 dimming."""
    row_base, step_x, step_y = bb8_traversal(rot, pw, ph, stride, x0, y0)
    width = x1 - x0 + 1
    for _ in range(y0, y1 + 1):
        idx = row_base
        for _ in range(width):
            cur = buf[idx]
            nv = dim_lut[cur]
            if nv != cur:
                buf[idx] = nv
            idx += step_x
        row_base += step_y


def dim_bb8_u32_fast(
    buf: bytearray,
    rot: int,
    pw: int,
    ph: int,
    stride: int,
    x0: int,
    y0: int,
    x1: int,
    y1: int,
    bg: int,
    dim_lut: bytes,
    base_addr_offset: int = 0,
) -> Tuple[int, int]:
    """Alignment-safe 4-byte `uint32_t` background-skip BB8 dimming.

    `base_addr_offset` simulates the physical pointer's alignment mod 4 so
    ARMv7-safe alignment peeling is tested for all 4 pointer alignments.
    Returns `(u32_chunks_skipped, total_pixels)`.
    """
    row_base, step_x, step_y = bb8_traversal(rot, pw, ph, stride, x0, y0)
    bg_u32 = bg | (bg << 8) | (bg << 16) | (bg << 24)
    width = x1 - x0 + 1
    skipped_chunks = 0
    total_pixels = width * (y1 - y0 + 1)

    for _ in range(y0, y1 + 1):
        idx = row_base
        if step_x == 1:
            end_idx = idx + width
            # Peel leading bytes until (base_addr_offset + idx) % 4 == 0
            while idx < end_idx and ((base_addr_offset + idx) & 3) != 0:
                cur = buf[idx]
                if cur != bg:
                    nv = dim_lut[cur]
                    if nv != cur:
                        buf[idx] = nv
                idx += 1
            # Aligned 4-byte uint32_t fast skip loop
            end4 = end_idx - 3
            while idx < end4:
                val = struct.unpack_from("<I", buf, idx)[0]
                if val == bg_u32:
                    skipped_chunks += 1
                else:
                    for off in range(4):
                        cur = buf[idx + off]
                        if cur != bg:
                            nv = dim_lut[cur]
                            if nv != cur:
                                buf[idx + off] = nv
                idx += 4
            # Trailing < 4 bytes
            while idx < end_idx:
                cur = buf[idx]
                if cur != bg:
                    nv = dim_lut[cur]
                    if nv != cur:
                        buf[idx] = nv
                idx += 1
        elif step_x == -1:
            # Contiguous descending: physical span is [row_base - width + 1 .. row_base]
            lo = row_base - width + 1
            hi = row_base + 1
            p = lo
            while p < hi and ((base_addr_offset + p) & 3) != 0:
                cur = buf[p]
                if cur != bg:
                    nv = dim_lut[cur]
                    if nv != cur:
                        buf[p] = nv
                p += 1
            end4 = hi - 3
            while p < end4:
                val = struct.unpack_from("<I", buf, p)[0]
                if val == bg_u32:
                    skipped_chunks += 1
                else:
                    for off in range(4):
                        cur = buf[p + off]
                        if cur != bg:
                            nv = dim_lut[cur]
                            if nv != cur:
                                buf[p + off] = nv
                p += 4
            while p < hi:
                cur = buf[p]
                if cur != bg:
                    nv = dim_lut[cur]
                    if nv != cur:
                        buf[p] = nv
                p += 1
        else:
            # rot 1 / rot 3: strided vertical traversal with early bg skip
            for _ in range(width):
                cur = buf[idx]
                if cur != bg:
                    nv = dim_lut[cur]
                    if nv != cur:
                        buf[idx] = nv
                idx += step_x

        row_base += step_y

    return skipped_chunks, total_pixels


# ---------------------------------------------------------------------------
# Part 3: RGB24 / RGB32 Night-Mode Algebra & FFI Parity Model
# ---------------------------------------------------------------------------

def rgb_to_lum(r: int, g: int, b: int) -> int:
    """Exact KOReader `ColorRGB24:getColor8().a` formula (`ffi/blitbuffer.lua`)."""
    return (4898 * r + 9618 * g + 1869 * b) >> 14


class MockRGBBlitbuffer:
    """Models KOReader `Blitbuffer` RGB24/RGB32 physical memory + `getInverse()` + `canUseCbb()`."""

    def __init__(
        self,
        pw: int,
        ph: int,
        bpp: int,  # 3 for RGB24, 4 for RGB32
        rot: int,
        inverse: int,
        can_use_cbb: bool,
    ) -> None:
        self.pw = pw
        self.ph = ph
        self.bpp = bpp
        self.rot = rot
        self.inverse = inverse
        self.can_use_cbb = can_use_cbb
        self.stride = pw * bpp
        self.data = bytearray(self.stride * ph)

    def copy(self) -> "MockRGBBlitbuffer":
        dup = MockRGBBlitbuffer(self.pw, self.ph, self.bpp, self.rot, self.inverse, self.can_use_cbb)
        dup.data[:] = self.data
        return dup

    def logical_size(self) -> Tuple[int, int]:
        return (self.pw, self.ph) if self.rot in (0, 2) else (self.ph, self.pw)

    def phys_offset(self, x: int, y: int) -> int:
        if self.rot == 0:
            px, py = x, y
        elif self.rot == 1:
            px, py = self.pw - 1 - y, x
        elif self.rot == 2:
            px, py = self.pw - 1 - x, self.ph - 1 - y
        else:
            px, py = y, self.ph - 1 - x
        return py * self.stride + px * self.bpp

    def get_raw(self, x: int, y: int) -> Tuple[int, int, int, int]:
        off = self.phys_offset(x, y)
        r, g, b = self.data[off], self.data[off + 1], self.data[off + 2]
        a = self.data[off + 3] if self.bpp == 4 else 255
        return r, g, b, a

    def set_raw(self, x: int, y: int, r: int, g: int, b: int, a: int = 255) -> None:
        off = self.phys_offset(x, y)
        self.data[off] = r
        self.data[off + 1] = g
        self.data[off + 2] = b
        if self.bpp == 4:
            self.data[off + 3] = a

    def get_pixel(self, x: int, y: int) -> Tuple[int, int, int, int]:
        """Exact `Blitbuffer:getPixel`: inverts RGB when `getInverse() == 1`."""
        r, g, b, a = self.get_raw(x, y)
        if self.inverse == 1:
            return 255 - r, 255 - g, 255 - b, a
        return r, g, b, a

    def set_pixel(self, x: int, y: int, r: int, g: int, b: int, a: int = 255) -> None:
        """Exact `Blitbuffer:setPixel`: inverts RGB when `getInverse() == 1`."""
        if self.inverse == 1:
            self.set_raw(x, y, 255 - r, 255 - g, 255 - b, a)
        else:
            self.set_raw(x, y, r, g, b, a)

    def visible_pixel(self, x: int, y: int) -> Tuple[int, int, int, int]:
        """What the user actually sees on screen across all 3 device modes.

        - Normal (`inverse==0`): raw memory directly.
        - Android night (`inverse==1, can_use_cbb==True`): HW/blit inverts raw memory (`255 - raw`).
        - SW-invert night (`inverse==1, can_use_cbb==False`): raw memory is already dark, displayed directly.
        """
        r, g, b, a = self.get_raw(x, y)
        if self.inverse == 1 and self.can_use_cbb:
            return 255 - r, 255 - g, 255 - b, a
        return r, g, b, a


def render_rgb_reference_getpixel(
    bb: MockRGBBlitbuffer,
    style: str,
    strength: str,
    preset_name: str,
    box: Tuple[int, int, int, int],
) -> None:
    """Reference `getPixel`/`setPixel` renderer matching `dialogue_renderer.lua` v0.2.2."""
    x0, y0, x1, y1 = box
    # Background sampled from (0, 0) via getPixel (matching detectBackgroundGeneric)
    bg_r, bg_g, bg_b, _ = bb.get_pixel(0, 0)
    bg_lum = rgb_to_lum(bg_r, bg_g, bg_b)
    is_dark = bg_lum < 128

    if style in ("dim_narration", "dim_dialogue"):
        keep = 1.0 - DIM_FACTORS[strength]
        w, h = bb.logical_size()
        for y in range(h):
            for x in range(w):
                in_box = x0 <= x <= x1 and y0 <= y <= y1
                if (style == "dim_narration" and in_box) or (style == "dim_dialogue" and not in_box):
                    continue
                cr, cg, cb, ca = bb.get_pixel(x, y)
                clum = rgb_to_lum(cr, cg, cb)
                d = (clum - bg_lum) if is_dark else (bg_lum - clum)
                if d >= NOISE_FLOOR:
                    nr = max(0, min(255, bg_r + int(math.floor((cr - bg_r) * keep + 0.5))))
                    ng = max(0, min(255, bg_g + int(math.floor((cg - bg_g) * keep + 0.5))))
                    nb = max(0, min(255, bg_b + int(math.floor((cb - bg_b) * keep + 0.5))))
                    if nr != cr or ng != cg or nb != cb:
                        bb.set_pixel(x, y, nr, ng, nb, ca)
        return

    # tint / tint_embolden
    sw_inv = (bb.inverse == 1) and (not bb.can_use_cbb)
    visible_is_dark = (not is_dark) if sw_inv else is_dark
    pr, pg, pb = COLOR_PRESETS[preset_name]["dark" if visible_is_dark else "light"]
    if sw_inv:
        pr, pg, pb = 255 - pr, 255 - pg, 255 - pb

    tint_mix = TINT_BLENDS[strength]
    neutral = 255 if is_dark else 0
    target_r = neutral + (pr - neutral) * tint_mix
    target_g = neutral + (pg - neutral) * tint_mix
    target_b = neutral + (pb - neutral) * tint_mix
    dr_bg = target_r - bg_r
    dg_bg = target_g - bg_g
    db_bg = target_b - bg_b
    max_ink = (255 - bg_lum) if is_dark else bg_lum
    inv_max_ink = 1.0 / max(1, max_ink)
    gain, shift = EMBOLDEN_PARAMS[strength] if style == "tint_embolden" else (1.0, 0.0)

    for y in range(y0, y1 + 1):
        for x in range(x1, x0 - 1, -1):
            cr, cg, cb, ca = bb.get_pixel(x, y)
            clum = rgb_to_lum(cr, cg, cb)
            cur_dist = (clum - bg_lum) if is_dark else (bg_lum - clum)
            eff_dist = cur_dist * gain if cur_dist >= NOISE_FLOOR else 0.0
            if style == "tint_embolden" and x > x0:
                lr, lg, lb, _ = bb.get_pixel(x - 1, y)
                llum = rgb_to_lum(lr, lg, lb)
                left_dist = (llum - bg_lum) if is_dark else (bg_lum - llum)
                if left_dist >= NOISE_FLOOR:
                    sh_dist = left_dist * shift
                    if sh_dist > eff_dist:
                        eff_dist = sh_dist
            if eff_dist > 0:
                alpha = min(1.0, eff_dist * inv_max_ink)
                nr = max(0, min(255, int(math.floor(bg_r + dr_bg * alpha + 0.5))))
                ng = max(0, min(255, int(math.floor(bg_g + dg_bg * alpha + 0.5))))
                nb = max(0, min(255, int(math.floor(bg_b + db_bg * alpha + 0.5))))
                if nr != cr or ng != cg or nb != cb:
                    bb.set_pixel(x, y, nr, ng, nb, ca)


def render_rgb_ffi_fast(
    bb: MockRGBBlitbuffer,
    style: str,
    strength: str,
    preset_name: str,
    box: Tuple[int, int, int, int],
) -> None:
    """Direct raw-memory FFI RGB24/RGB32 renderer matching v0.2.3 night-mode algebra."""
    x0, y0, x1, y1 = box
    data = bb.data
    bpp = bb.bpp
    raw_bg_r, raw_bg_g, raw_bg_b, _ = bb.get_raw(0, 0)
    raw_bg_lum = rgb_to_lum(raw_bg_r, raw_bg_g, raw_bg_b)
    raw_is_dark = raw_bg_lum < 128

    # Visible background darkness across all 3 device modes:
    # - Normal (inverse==0): visible == raw -> raw_is_dark
    # - Android night (inverse==1, can_use_cbb==True): raw is light, inverted on blit -> not raw_is_dark
    # - SW-invert night (inverse==1, can_use_cbb==False): raw is already dark -> raw_is_dark
    android_hw_inv = (bb.inverse == 1) and bb.can_use_cbb
    visible_is_dark = (not raw_is_dark) if android_hw_inv else raw_is_dark

    if style in ("dim_narration", "dim_dialogue"):
        keep = 1.0 - DIM_FACTORS[strength]
        w, h = bb.logical_size()
        # In raw memory, linear interpolation toward raw_bg commutes with (255 - x).
        # To match `getPixel`/`setPixel` rounding bit-for-bit even on exact .5 ties when
        # `getInverse() == 1`, operate in the same logical space or invert around 255:
        inv = bb.inverse == 1
        bg_r = (255 - raw_bg_r) if inv else raw_bg_r
        bg_g = (255 - raw_bg_g) if inv else raw_bg_g
        bg_b = (255 - raw_bg_b) if inv else raw_bg_b
        bg_lum = rgb_to_lum(bg_r, bg_g, bg_b)
        is_dark = bg_lum < 128

        for y in range(h):
            for x in range(w):
                in_box = x0 <= x <= x1 and y0 <= y <= y1
                if (style == "dim_narration" and in_box) or (style == "dim_dialogue" and not in_box):
                    continue
                off = bb.phys_offset(x, y)
                rr, rg, rb = data[off], data[off + 1], data[off + 2]
                # Fast background skip in raw memory
                if rr == raw_bg_r and rg == raw_bg_g and rb == raw_bg_b:
                    continue
                cr = (255 - rr) if inv else rr
                cg = (255 - rg) if inv else rg
                cb = (255 - rb) if inv else rb
                clum = rgb_to_lum(cr, cg, cb)
                d = (clum - bg_lum) if is_dark else (bg_lum - clum)
                if d >= NOISE_FLOOR:
                    nr = max(0, min(255, bg_r + int(math.floor((cr - bg_r) * keep + 0.5))))
                    ng = max(0, min(255, bg_g + int(math.floor((cg - bg_g) * keep + 0.5))))
                    nb = max(0, min(255, bg_b + int(math.floor((cb - bg_b) * keep + 0.5))))
                    if nr != cr or ng != cg or nb != cb:
                        data[off] = (255 - nr) if inv else nr
                        data[off + 1] = (255 - ng) if inv else ng
                        data[off + 2] = (255 - nb) if inv else nb
                        # Alpha byte (off + 3) deliberately untouched for RGB32
        return

    # tint / tint_embolden directly in raw memory
    pr, pg, pb = COLOR_PRESETS[preset_name]["dark" if visible_is_dark else "light"]
    # Android night mode displays `255 - raw`, so write `255 - preset.dark` into raw memory.
    # Normal and SW-invert display raw directly, so write preset RGB directly into raw memory.
    if android_hw_inv:
        pr, pg, pb = 255 - pr, 255 - pg, 255 - pb

    # Note: match getPixel/setPixel space for exact bit-for-bit tie-breaking on rounding
    inv = bb.inverse == 1
    bg_r = (255 - raw_bg_r) if inv else raw_bg_r
    bg_g = (255 - raw_bg_g) if inv else raw_bg_g
    bg_b = (255 - raw_bg_b) if inv else raw_bg_b
    bg_lum = rgb_to_lum(bg_r, bg_g, bg_b)
    is_dark = bg_lum < 128

    # Preset in getPixel space is `255 - raw_preset` when inv else `raw_preset`
    gp_r = (255 - pr) if inv else pr
    gp_g = (255 - pg) if inv else pg
    gp_b = (255 - pb) if inv else pb

    tint_mix = TINT_BLENDS[strength]
    neutral = 255 if is_dark else 0
    target_r = neutral + (gp_r - neutral) * tint_mix
    target_g = neutral + (gp_g - neutral) * tint_mix
    target_b = neutral + (gp_b - neutral) * tint_mix
    dr_bg = target_r - bg_r
    dg_bg = target_g - bg_g
    db_bg = target_b - bg_b
    max_ink = (255 - bg_lum) if is_dark else bg_lum
    inv_max_ink = 1.0 / max(1, max_ink)
    gain, shift = EMBOLDEN_PARAMS[strength] if style == "tint_embolden" else (1.0, 0.0)

    for y in range(y0, y1 + 1):
        for x in range(x1, x0 - 1, -1):
            off = bb.phys_offset(x, y)
            rr, rg, rb = data[off], data[off + 1], data[off + 2]
            if rr == raw_bg_r and rg == raw_bg_g and rb == raw_bg_b:
                cur_dist = 0
                cr, cg, cb = bg_r, bg_g, bg_b
            else:
                cr = (255 - rr) if inv else rr
                cg = (255 - rg) if inv else rg
                cb = (255 - rb) if inv else rb
                clum = rgb_to_lum(cr, cg, cb)
                cur_dist = (clum - bg_lum) if is_dark else (bg_lum - clum)
            eff_dist = cur_dist * gain if cur_dist >= NOISE_FLOOR else 0.0
            if style == "tint_embolden" and x > x0:
                loff = bb.phys_offset(x - 1, y)
                lrr, lrg, lrb = data[loff], data[loff + 1], data[loff + 2]
                if not (lrr == raw_bg_r and lrg == raw_bg_g and lrb == raw_bg_b):
                    lr = (255 - lrr) if inv else lrr
                    lg = (255 - lrg) if inv else lrg
                    lb = (255 - lrb) if inv else lrb
                    llum = rgb_to_lum(lr, lg, lb)
                    left_dist = (llum - bg_lum) if is_dark else (bg_lum - llum)
                    if left_dist >= NOISE_FLOOR:
                        sh_dist = left_dist * shift
                        if sh_dist > eff_dist:
                            eff_dist = sh_dist
            if eff_dist > 0:
                alpha = min(1.0, eff_dist * inv_max_ink)
                nr = max(0, min(255, int(math.floor(bg_r + dr_bg * alpha + 0.5))))
                ng = max(0, min(255, int(math.floor(bg_g + dg_bg * alpha + 0.5))))
                nb = max(0, min(255, int(math.floor(bg_b + db_bg * alpha + 0.5))))
                if nr != cr or ng != cg or nb != cb:
                    data[off] = (255 - nr) if inv else nr
                    data[off + 1] = (255 - ng) if inv else ng
                    data[off + 2] = (255 - nb) if inv else nb


# ---------------------------------------------------------------------------
# Test Suites
# ---------------------------------------------------------------------------

class TestStaticContractsV023(unittest.TestCase):
    """Static source & contract verification for v0.2.3 optimizations."""

    def test_meta_version_matches_readme_and_changelog(self) -> None:
        """_meta.lua, the README header and the newest CHANGELOG entry agree,
        so a release bump only needs those three files, not this test."""
        root = META_PATH.parent
        meta = re.search(r'version\s*=\s*"([^"]+)"', META_PATH.read_text(encoding="utf-8"))
        readme = re.search(r"^\*\*Version ([^*]+)\*\*", (root / "README.md").read_text(encoding="utf-8"), re.M)
        changelog = re.search(r"^## \[([^\]]+)\]", (root / "CHANGELOG.md").read_text(encoding="utf-8"), re.M)
        self.assertIsNotNone(meta, "_meta.lua has no version")
        self.assertIsNotNone(readme, "README.md has no **Version x.y.z** header")
        self.assertIsNotNone(changelog, "CHANGELOG.md has no ## [x.y.z] entry")
        self.assertRegex(meta.group(1), r"^\d+\.\d+\.\d+$")
        self.assertEqual(readme.group(1), meta.group(1), "README version differs from _meta.lua")
        self.assertEqual(changelog.group(1), meta.group(1), "newest CHANGELOG entry differs from _meta.lua")

    def test_main_gates_dim_narration_helpers(self) -> None:
        src = MAIN_PATH.read_text(encoding="utf-8")
        m = re.search(
            r'if\s+self\.style\s*==\s*"dim_narration"\s+then(.*?)end',
            src,
            re.DOTALL,
        )
        self.assertIsNotNone(
            m,
            'main.lua: expected `if self.style == "dim_narration" then ... end` gate in paintTo',
        )
        block = m.group(1)
        self.assertIn("collectProtectBoxes(", block)
        self.assertIn("computeContentRect(", block)
        # Ensure neither helper is called unconditionally elsewhere in paintTo
        paint_m = re.search(r"function\s+DialogueHighlight:paintTo\b.*", src, re.DOTALL)
        self.assertIsNotNone(paint_m)
        paint_src = paint_m.group(0)
        self.assertEqual(paint_src.count("collectProtectBoxes("), 1)
        self.assertEqual(paint_src.count("computeContentRect("), 1)

    def test_finder_v023_contracts(self) -> None:
        src = FINDER_PATH.read_text(encoding="utf-8")
        # 1. MAX_HITS cap <= 256
        m_hits = re.search(r"local\s+MAX_HITS\s*=\s*(\d+)", src)
        self.assertIsNotNone(m_hits, "dialogue_finder.lua: missing MAX_HITS constant")
        self.assertLessEqual(
            int(m_hits.group(1)),
            256,
            f"dialogue_finder.lua: expected MAX_HITS <= 256, got {m_hits.group(1)}",
        )
        # 2. Lookahead span caching (_page_spans or prefetched horizon)
        self.assertIsNotNone(
            re.search(r"_page_spans|_prefetched|_span_horizon|prefetch", src),
            "dialogue_finder.lua: missing 3-page lookahead span cache fields",
        )
        # 3. Per-pass Lua pre-filtering (line-start dash / straight quote check)
        self.assertIsNotNone(
            re.search(
                r"gmatch|hasQuotationDash|hasLineLeading|prefilter|preFilter|hasUnclosedStraight|lineHas",
                src,
            ),
            "dialogue_finder.lua: missing per-pass Lua pre-filtering",
        )
        # Check that curly_single pre-filter does not blindly trigger on closing apostrophe alone
        m_qc = re.search(r"curly_single\s*=\s*\{([^}]+)\}", src)
        if m_qc:
            self.assertNotIn(
                r"\226\128\153",
                m_qc.group(1),
                "dialogue_finder.lua: curly_single QUOTE_CHARS should trigger on opening U+2018, not apostrophe U+2019",
            )

    def test_renderer_v023_contracts(self) -> None:
        src = RENDERER_PATH.read_text(encoding="utf-8")
        # 1. 4-byte uint32_t background skip in TYPE_BB8
        self.assertIsNotNone(
            re.search(r'require\s*\(\s*["\']bit["\']\s*\)', src),
            "dialogue_renderer.lua: expected require('bit') for 4-byte BB8 background skip",
        )
        self.assertIn(
            "0x01010101",
            src,
            "dialogue_renderer.lua: expected unsigned bg * 0x01010101 for 4-byte bg_u32 construction",
        )
        self.assertIsNotNone(
            re.search(r"uint32_t\s*\*", src),
            "dialogue_renderer.lua: expected uint32_t* FFI type for 4-byte BB8 background skip",
        )
        # 2. Direct FFI fast paths for TYPE_BBRGB24 and TYPE_BBRGB32
        self.assertIn(
            "TYPE_BBRGB24",
            src,
            "dialogue_renderer.lua: expected TYPE_BBRGB24 FFI fast path",
        )
        self.assertIn(
            "TYPE_BBRGB32",
            src,
            "dialogue_renderer.lua: expected TYPE_BBRGB32 FFI fast path",
        )
        self.assertIn(
            "canUseCbb",
            src,
            "dialogue_renderer.lua: expected canUseCbb night-mode check",
        )
        # 3. Direct RGB embolden fast path, HW-invert night mode, and int32_t* BB8 skip
        self.assertIn("emboldenRGBFast", src)
        self.assertIn("isHWInverted", src)
        self.assertIn("int32pt", src)
        self.assertIn("tobit(bg * 0x01010101)", src)

    def test_v024_review_fix_contracts(self) -> None:
        finder_src = FINDER_PATH.read_text(encoding="utf-8")
        self.assertIn("isDragSelectionActive", finder_src)
        self.assertIn("inline_prefix_spans", finder_src)
        self.assertIn("all_passes_clean", finder_src)
        self.assertNotIn("mid_para and quote_cfg.multiparagraph_english", finder_src)

        main_src = MAIN_PATH.read_text(encoding="utf-8")
        self.assertIn("hw_night_mode", main_src)
        self.assertIn("_installKaleidoDitherHook", main_src)
        self.assertIn("isColorEnabled", main_src)


class TestFinderPrefilterAndLookahead(unittest.TestCase):
    """Faithful CREngine `findText` pre-filter & 3-page lookahead simulation tests."""

    def _build_curly_book_with_inline_dashes(self, num_pages: int = 50) -> MockCREngine:
        blocks: List[Block] = []
        bid = 1
        for p in range(1, num_pages + 1):
            base_y = (p - 1) * 1000
            if p <= 10:
                blocks.append(
                    Block(
                        bid,
                        p,
                        p,
                        base_y + 100,
                        f"She looked at the child{EMDASH}one who had waited{EMDASH}and paused.",
                    )
                )
                bid += 1
                blocks.append(
                    Block(
                        bid,
                        p,
                        p,
                        base_y + 350,
                        f"{LDQUO}Page {p} spoken dialogue,{RDQUO} she whispered.",
                    )
                )
                bid += 1
                # Cross-page dialogue spanning pages 3->4 and 7->8
                if p in (3, 7):
                    blocks.append(
                        Block(
                            bid,
                            p,
                            p + 1,
                            base_y + 750,
                            f"He began, {LDQUO}This quote starts on page {p} and finishes cleanly on page {p + 1}.{RDQUO} Silence.",
                        )
                    )
                    bid += 1
                else:
                    blocks.append(
                        Block(
                            bid,
                            p,
                            p,
                            base_y + 700,
                            f"Narration with an inline dash{EMDASH}never at line start{EMDASH}continues.",
                        )
                    )
                    bid += 1
            else:
                blocks.append(Block(bid, p, p, base_y + 200, f"Later chapter narration on page {p}."))
                bid += 1
        return MockCREngine(blocks, num_pages=num_pages)

    def test_curly_book_with_dash_and_multiparagraph_zero_anchored_and_zero_eof(self) -> None:
        engine = self._build_curly_book_with_inline_dashes(num_pages=50)
        cfg = {
            "curly_double": True,
            "straight_double": True,
            "guillemets": True,
            "curly_single": False,
            "quotation_dash": True,
            "multiparagraph_english": True,
        }
        finder = LookaheadPrefilterFinder(max_hits=256)
        for p in range(1, 11):
            spans = finder.get_spans_for_pages(engine, [p], cfg)
            self.assertGreater(len(spans), 0, f"Expected curly dialogue on page {p}")

        self.assertEqual(
            engine.anchored_find_calls,
            0,
            "Curly-quote book with inline em-dashes must make ZERO anchored findText calls",
        )
        self.assertEqual(
            engine.eof_scans,
            0,
            "Curly-quote book with inline em-dashes must make ZERO EOF scans",
        )
        PERF_SUMMARY.append(
            f"Pre-filter (curly+dash+mp, 10p): anchored_calls={engine.anchored_find_calls}, "
            f"eof_scans={engine.eof_scans}, total_calls={engine.find_calls}"
        )

    def test_narration_only_contractions_with_curly_single_zero_find_calls(self) -> None:
        blocks = [
            Block(1, 1, 1, 100, f"It{RSQUO}s a quiet night; they don{RSQUO}t speak and O{RSQUO}Connor waits."),
            Block(2, 1, 1, 300, f"They couldn{RSQUO}t tell whether it{RSQUO}d rain before dawn."),
            Block(3, 2, 2, 1100, "More narration on page 2."),
        ]
        engine = MockCREngine(blocks, num_pages=20)
        cfg = {
            "curly_double": True,
            "straight_double": True,
            "guillemets": True,
            "curly_single": True,
            "quotation_dash": False,
            "multiparagraph_english": False,
        }
        finder = LookaheadPrefilterFinder(max_hits=256)
        # Mark page 0/start so we test normal sequential reading onto page 1
        spans = finder.get_spans_for_pages(engine, [1], cfg)
        self.assertEqual(spans, [])
        self.assertEqual(
            engine.find_calls,
            0,
            "Narration-only page with contractions (don’t, it’s) must make ZERO findText calls",
        )
        self.assertEqual(engine.eof_scans, 0)

    def test_forward_10_page_chapter_lookahead_reduces_calls_60pct_and_matches_reference(self) -> None:
        engine_ref = self._build_curly_book_with_inline_dashes(num_pages=50)
        engine_opt = self._build_curly_book_with_inline_dashes(num_pages=50)
        cfg = {
            "curly_double": True,
            "straight_double": True,
            "guillemets": True,
            "curly_single": False,
            "quotation_dash": False,
            "multiparagraph_english": False,
        }
        ref_finder = ReferenceUncachedFinder(max_hits=2048)
        opt_finder = LookaheadPrefilterFinder(max_hits=256)

        for p in range(1, 11):
            ref_spans = ref_finder.get_spans_for_pages(engine_ref, [p], cfg)
            opt_spans = opt_finder.get_spans_for_pages(engine_opt, [p], cfg)
            self.assertEqual(
                opt_spans,
                ref_spans,
                f"Lookahead spans diverged from reference on page {p}",
            )

        reduction = 1.0 - (engine_opt.find_calls / max(1, engine_ref.find_calls))
        self.assertGreaterEqual(
            reduction,
            0.60,
            f"Expected >= 60% findText call reduction, got {reduction:.1%} "
            f"({engine_opt.find_calls} vs {engine_ref.find_calls})",
        )
        PERF_SUMMARY.append(
            f"10-page forward lookahead: {engine_ref.find_calls} -> {engine_opt.find_calls} "
            f"findText calls ({reduction:.1%} reduction)"
        )

    def test_two_page_mode_matches_reference(self) -> None:
        engine_ref = self._build_curly_book_with_inline_dashes(num_pages=30)
        engine_opt = self._build_curly_book_with_inline_dashes(num_pages=30)
        cfg = {
            "curly_double": True,
            "straight_double": True,
            "guillemets": True,
            "curly_single": False,
            "quotation_dash": False,
            "multiparagraph_english": False,
        }
        ref_finder = ReferenceUncachedFinder(max_hits=2048)
        opt_finder = LookaheadPrefilterFinder(max_hits=256)

        for p in range(1, 10, 2):
            pair = [p, p + 1]
            self.assertEqual(
                opt_finder.get_spans_for_pages(engine_opt, pair, cfg),
                ref_finder.get_spans_for_pages(engine_ref, pair, cfg),
                f"2-page mode diverged on spread {pair}",
            )

    def test_max_hits_truncation_safety(self) -> None:
        """When findText hits MAX_HITS, lookahead must NOT mark truncated pages as prefetched."""
        blocks: List[Block] = []
        bid = 1
        # 5 dense pages with 120 quotes each (total 360 in a 3-page window > MAX_HITS=256)
        for p in range(1, 6):
            for i in range(120):
                y = (p - 1) * 1000 + (i * 8)
                blocks.append(Block(bid, p, p, y, f"{LDQUO}P{p}Q{i}{RDQUO}"))
                bid += 1
        engine_ref = MockCREngine(blocks, num_pages=10)
        engine_opt = MockCREngine(blocks, num_pages=10)
        cfg = {"curly_double": True}

        ref_finder = ReferenceUncachedFinder(max_hits=2048)
        opt_finder = LookaheadPrefilterFinder(max_hits=256)

        for p in range(1, 6):
            ref_spans = ref_finder.get_spans_for_pages(engine_ref, [p], cfg)
            opt_spans = opt_finder.get_spans_for_pages(engine_opt, [p], cfg)
            self.assertEqual(
                opt_spans,
                ref_spans,
                f"MAX_HITS truncation caused missed dialogue on page {p}",
            )

    def test_random_page_jumps_match_reference(self) -> None:
        engine_ref = self._build_curly_book_with_inline_dashes(num_pages=30)
        engine_opt = self._build_curly_book_with_inline_dashes(num_pages=30)
        cfg = {"curly_double": True}
        ref_finder = ReferenceUncachedFinder(max_hits=2048)
        opt_finder = LookaheadPrefilterFinder(max_hits=256)

        for p in (1, 8, 4, 10, 2, 7, 3, 9):
            self.assertEqual(
                opt_finder.get_spans_for_pages(engine_opt, [p], cfg),
                ref_finder.get_spans_for_pages(engine_ref, [p], cfg),
                f"Random jump diverged on page {p}",
            )

    def test_cross_page_straight_quote_lookahead_no_overlap_corruption(self) -> None:
        """Regression test: spurious offs++ straight-quote overlap must not poison prefetched page 2."""
        # Paragraph spanning page 1 -> page 2: '"Wait," she said. "Don\'t go."'
        # plus a quote on page 3 so page 2 is prefetched on the page 1 scan.
        blocks = [
            Block(1, 1, 2, 950, '"Wait," she said. "Don\'t go."'),
            Block(2, 3, 3, 2200, '"We will meet at dawn."'),
        ]
        engine_ref = MockCREngine(blocks, num_pages=4)
        engine_opt = MockCREngine(blocks, num_pages=4)
        cfg = {"curly_double": True, "straight_double": True}

        ref_finder = ReferenceUncachedFinder(max_hits=2048)
        opt_finder = LookaheadPrefilterFinder(max_hits=256)

        p1_opt = opt_finder.get_spans_for_pages(engine_opt, [1], cfg)
        p1_ref = ref_finder.get_spans_for_pages(engine_ref, [1], cfg)
        self.assertEqual(p1_opt, p1_ref)

        p2_opt = opt_finder.get_spans_for_pages(engine_opt, [2], cfg)
        p2_ref = ref_finder.get_spans_for_pages(engine_ref, [2], cfg)
        self.assertEqual(p2_opt, p2_ref)
        texts = [h.text for h in p2_opt]
        self.assertIn('"Don\'t go."', texts)
        self.assertNotIn('" she said. "', texts)

    def test_mid_block_straight_quote_carryover_preserves_parity(self) -> None:
        """Regression test: merging carryover before overlap filtering preserves straight-quote parity."""
        pat = re.compile(r'"[^"]+"')
        block = '"I told you before," she said. "Leave now." He did not move. "Please," she added.'

        def scan(substr: str, base_off: int) -> List[Tuple[int, int]]:
            out: List[Tuple[int, int]] = []
            offs = 0
            while offs < len(substr):
                m = pat.search(substr, offs)
                if not m:
                    break
                out.append((base_off + m.start(), base_off + m.end()))
                offs = m.start() + 1
            return out

        def filt(spans: Sequence[Tuple[int, int]]) -> List[Tuple[int, int]]:
            ordered = sorted(set(spans), key=lambda s: (s[0], -(s[1] - s[0])))
            accepted: List[Tuple[int, int]] = []
            for s, e in ordered:
                if not accepted or s >= accepted[-1][1]:
                    accepted.append((s, e))
            return accepted

        # Page break lands inside the first quote before "before,"
        page2_top = block.index("before")
        carried = (0, block.index(" she"))
        raw_fwd = scan(block[page2_top:], page2_top)

        # Merging carryover BEFORE filtering preserves all 3 spoken quotes
        merged_before = filt([carried] + raw_fwd)
        reference = filt(scan(block, 0))
        self.assertEqual(
            [block[s:e] for s, e in merged_before],
            [block[s:e] for s, e in reference],
        )
        self.assertEqual(
            [block[s:e] for s, e in merged_before],
            ['"I told you before,"', '"Leave now."', '"Please,"'],
        )

    def test_prefetched_page_still_detects_quotation_dash_and_straight_mp(self) -> None:
        blocks = [
            Block(1, 1, 1, 100, f"{LDQUO}Opening curly quote on page 1.{RDQUO}"),
            Block(2, 2, 2, 1100, f"{EMDASH} Dash-led dialogue on prefetched page 2."),
            Block(3, 2, 2, 1300, '"Unclosed straight speech on prefetched page 2.'),
            Block(4, 3, 3, 2100, f"{LDQUO}Curly quote on page 3.{RDQUO}"),
        ]
        engine_ref = MockCREngine(blocks, num_pages=10)
        engine_opt = MockCREngine(blocks, num_pages=10)
        cfg = {
            "curly_double": True,
            "quotation_dash": True,
            "multiparagraph_english": True,
        }
        ref_finder = ReferenceUncachedFinder(max_hits=2048)
        opt_finder = LookaheadPrefilterFinder(max_hits=256)

        for p in (1, 2, 3):
            self.assertEqual(
                opt_finder.get_spans_for_pages(engine_opt, [p], cfg),
                ref_finder.get_spans_for_pages(engine_ref, [p], cfg),
                f"Prefetched page {p} missed anchored dialogue",
            )


class TestBB8AlignmentAndRGBFFIParity(unittest.TestCase):
    """Bit-for-bit parity and benchmark tests for BB8 uint32 skip and RGB24/RGB32 FFI."""

    def test_bb8_u32_skip_bit_for_bit_parity_all_rotations_and_alignments(self) -> None:
        backgrounds = [0xFF, 0xE8, 0x00]  # Light, Sepia, Dark
        cases = [
            # (pw, ph, stride, x0, y0, x1, y1)
            (64, 48, 64, 0, 0, 63, 47),
            (65, 49, 67, 1, 3, 61, 45),   # odd stride & odd x0/width
            (37, 29, 39, 3, 2, 35, 27),
            (19, 17, 21, 5, 1, 5, 15),    # 1-pixel wide
            (19, 17, 21, 2, 1, 4, 15),    # 3-pixel wide (< 4 bytes)
            (19, 17, 21, 2, 1, 5, 15),    # 4-pixel wide
            (19, 17, 21, 2, 1, 6, 15),    # 5-pixel wide
        ]

        for bg in backgrounds:
            dim_lut = build_dim_lut(bg, DIM_FACTORS["medium"])
            for rot in (0, 1, 2, 3):
                for pw, ph, stride, x0, y0, x1, y1 in cases:
                    lw, lh = (pw, ph) if rot in (0, 2) else (ph, pw)
                    cx0, cy0 = min(x0, lw - 1), min(y0, lh - 1)
                    cx1, cy1 = min(x1, lw - 1), min(y1, lh - 1)
                    if cx0 > cx1 or cy0 > cy1:
                        continue

                    # Populate ~80% background, ~20% varied ink
                    src = bytearray([bg] * (stride * ph))
                    for idx in range(0, len(src), 5):
                        src[idx] = (bg ^ ((idx * 37) & 0xFF)) & 0xFF

                    for ptr_align in (0, 1, 2, 3):
                        buf_ref = bytearray(src)
                        buf_opt = bytearray(src)
                        dim_bb8_reference(buf_ref, rot, pw, ph, stride, cx0, cy0, cx1, cy1, dim_lut)
                        dim_bb8_u32_fast(
                            buf_opt, rot, pw, ph, stride, cx0, cy0, cx1, cy1, bg, dim_lut, ptr_align
                        )
                        self.assertEqual(
                            buf_opt,
                            buf_ref,
                            f"BB8 mismatch: bg={bg:#x}, rot={rot}, align={ptr_align}, "
                            f"box=({cx0},{cy0},{cx1},{cy1}), stride={stride}",
                        )

    def test_bb8_u32_skip_benchmark_summary(self) -> None:
        # Realistic e-ink content area (~80% background)
        pw, ph = 600, 800
        stride = pw
        bg = 0xFF
        dim_lut = build_dim_lut(bg, DIM_FACTORS["medium"])
        src = bytearray([bg] * (stride * ph))
        # Simulate horizontal lines of text (~18% ink pixels)
        for y in range(40, ph - 40, 24):
            for dy in range(10):
                row_off = (y + dy) * stride
                for x in range(40, pw - 40, 3):
                    src[row_off + x] = 0x20

        buf_ref = bytearray(src)
        t0 = time.perf_counter()
        dim_bb8_reference(buf_ref, 0, pw, ph, stride, 30, 30, pw - 31, ph - 31, dim_lut)
        dt_ref = (time.perf_counter() - t0) * 1000.0

        buf_opt = bytearray(src)
        t0 = time.perf_counter()
        skipped, total = dim_bb8_u32_fast(buf_opt, 0, pw, ph, stride, 30, 30, pw - 31, ph - 31, bg, dim_lut)
        dt_opt = (time.perf_counter() - t0) * 1000.0

        self.assertEqual(buf_opt, buf_ref)
        skip_pct = (skipped * 4.0) / max(1, total) * 100.0
        self.assertGreater(skip_pct, 50.0, "Expected >50% of page pixels skipped via 4-byte uint32 checks")
        PERF_SUMMARY.append(
            f"BB8 600x800 dim_narration: {skip_pct:.1f}% pixels skipped in 4-byte chunks "
            f"(py ref={dt_ref:.1f}ms, u32={dt_opt:.1f}ms)"
        )

    def test_rgb_night_mode_algebra_and_ffi_parity_all_3_modes(self) -> None:
        """Verify raw FFI RGB24/RGB32 matches `getPixel`/`setPixel` visible output bit-for-bit."""
        # All 3 KOReader device modes:
        #   (name, inverse, can_use_cbb, raw_bg, raw_ink)
        device_modes = [
            ("normal_light", 0, True, (250, 246, 238), (24, 22, 20)),
            ("normal_dark", 0, True, (18, 20, 24), (232, 230, 224)),
            ("android_night", 1, True, (248, 248, 248), (22, 22, 22)),     # raw is white, inverted on blit
            ("sw_invert_night", 1, False, (16, 18, 20), (236, 234, 228)),  # raw is dark, displayed directly
        ]
        styles = ("tint", "tint_embolden", "dim_narration", "dim_dialogue")

        for bpp in (3, 4):
            for mode_name, inv, cbb, raw_bg, raw_ink in device_modes:
                for rot in (0, 1, 2, 3):
                    for style in styles:
                        pw, ph = 20, 16
                        bb_ref = MockRGBBlitbuffer(pw, ph, bpp, rot, inv, cbb)
                        lw, lh = bb_ref.logical_size()
                        # Fill with background + distinct alpha bytes on RGB32
                        for y in range(lh):
                            for x in range(lw):
                                alpha_val = (0x80 + ((x * 7 + y * 13) & 0x7F)) & 0xFF
                                bb_ref.set_raw(x, y, raw_bg[0], raw_bg[1], raw_bg[2], alpha_val)
                        # Paint anti-aliased text strokes inside and outside dialogue box
                        box = (3, 3, lw - 4, lh - 4)
                        for y in range(1, lh - 1):
                            for x in range(1, lw - 1):
                                if (x + y) % 3 == 0:
                                    # Full ink
                                    a = bb_ref.get_raw(x, y)[3]
                                    bb_ref.set_raw(x, y, raw_ink[0], raw_ink[1], raw_ink[2], a)
                                elif (x + y) % 3 == 1:
                                    # Mid-gray anti-aliased edge
                                    mr = (raw_bg[0] + raw_ink[0]) // 2
                                    mg = (raw_bg[1] + raw_ink[1]) // 2
                                    mb = (raw_bg[2] + raw_ink[2]) // 2
                                    a = bb_ref.get_raw(x, y)[3]
                                    bb_ref.set_raw(x, y, mr, mg, mb, a)

                        bb_ffi = bb_ref.copy()
                        alpha_before = [
                            bb_ffi.get_raw(x, y)[3] for y in range(lh) for x in range(lw)
                        ]

                        render_rgb_reference_getpixel(bb_ref, style, "medium", "navy", box)
                        render_rgb_ffi_fast(bb_ffi, style, "medium", "navy", box)

                        # Compare visible pixels AND raw memory bit-for-bit
                        for y in range(lh):
                            for x in range(lw):
                                self.assertEqual(
                                    bb_ffi.visible_pixel(x, y),
                                    bb_ref.visible_pixel(x, y),
                                    f"RGB{bpp*8} visible mismatch: mode={mode_name}, rot={rot}, "
                                    f"style={style}, at ({x},{y})",
                                )
                        self.assertEqual(
                            bb_ffi.data,
                            bb_ref.data,
                            f"RGB{bpp*8} raw buffer mismatch: mode={mode_name}, rot={rot}, style={style}",
                        )
                        if bpp == 4:
                            alpha_after = [
                                bb_ffi.get_raw(x, y)[3] for y in range(lh) for x in range(lw)
                            ]
                            self.assertEqual(
                                alpha_after,
                                alpha_before,
                                f"RGB32 alpha channel modified in mode={mode_name}, style={style}",
                            )

        PERF_SUMMARY.append(
            "RGB24/RGB32 FFI parity: 128/128 combinations (2 formats x 4 modes x 4 rots x 4 styles) bit-for-bit identical"
        )

    def test_luajit_direct_runtime_if_available(self) -> None:
        """If `luajit` is installed on PATH, load plugin Lua modules directly in LuaJIT."""
        luajit = shutil.which("luajit")
        if not luajit:
            self.skipTest("luajit not found on PATH")

        lua_script = (
            "package.path = '" + str(ROOT).replace("\\", "/") + "/?.lua;' .. package.path\n"
            "local finder = require('dialogue_finder')\n"
            "assert(type(finder.QUOTE_KEYS) == 'table' and #finder.QUOTE_KEYS == 10)\n"
            "local f = finder:new()\n"
            "assert(type(f.invalidate) == 'function')\n"
            "print('LUAJIT_OK')\n"
        )
        proc = subprocess.run([luajit, "-e", lua_script], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, f"LuaJIT check failed: {proc.stderr}")
        self.assertIn("LUAJIT_OK", proc.stdout)


def main() -> int:
    suite = unittest.defaultTestLoader.loadTestsFromModule(__import__(__name__))
    runner = unittest.TextTestRunner(verbosity=2)
    result = runner.run(suite)
    if PERF_SUMMARY:
        print("\n--- Performance & Parity Summary ---")
        for line in PERF_SUMMARY:
            print(f"  * {line}")
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
