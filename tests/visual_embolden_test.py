#!/usr/bin/env python3
"""Visual verification script for the e-ink TYPE_BB8 emboldening algorithm.

Renders Fern Text - Regular.otf (or a fallback system font if unavailable)
and applies the exact TYPE_BB8 LUT + +1px horizontal ink-shift algorithm with:
  - 5-edge-pixel background auto-detection (Light, Sepia, Dark/Night modes)
  - 256-entry precomputed LUTs with noise floor d < 12
  - Right-to-left row scanning so +1px horizontal ink shift never smears
  - Box width expanded +1px (clamped to width - 1) to avoid clipping rightmost strokes

Saves side-by-side comparison to `tests/embolden_comparison.png`.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import Dict, List, Tuple

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
OUT_PATH = Path(__file__).resolve().parent / "embolden_comparison.png"
CUSTOM_FONT_ENV = "DIALOGUE_TEST_FONT"

NOISE_FLOOR = 12

# Strength parameters matching dialogue_renderer.lua EMBOLDEN_PARAMS: (gain, shift)
STRENGTH_PARAMS: Dict[str, Tuple[float, float]] = {
    "subtle": (1.15, 0.35),
    "medium": (1.30, 0.60),
    "strong": (1.50, 0.85),
}


def build_luts(bg: int, strength: str) -> Tuple[List[int], List[int]]:
    """Build 256-entry self and +1px shift LUTs matching dialogue_renderer.lua."""
    gain, shift_w = STRENGTH_PARAMS[strength]
    dark_mode = bg < 128

    primary_lut = [0] * 256
    shift_lut = [0] * 256

    for v in range(256):
        d = (v - bg) if dark_mode else (bg - v)
        if d < NOISE_FLOOR:
            primary_lut[v] = v
            shift_lut[v] = 0 if dark_mode else 255
        else:
            d_primary = int(d * gain + 0.5)
            d_shift = int(d * shift_w + 0.5)
            if dark_mode:
                primary_lut[v] = min(255, bg + d_primary)
                shift_lut[v] = min(255, bg + d_shift)
            else:
                primary_lut[v] = max(0, bg - d_primary)
                shift_lut[v] = max(0, bg - d_shift)

    return primary_lut, shift_lut


def detect_background_5px(gray: Image.Image) -> int:
    """Sample 5 vertical-margin edge pixels matching dialogue_renderer.lua getEdgeSampleCoords."""
    w, h = gray.size
    px = gray.load()
    lx = min(2, w - 1)
    rx = max(0, w - 3)
    y25 = int(h * 0.25)
    y50 = int(h * 0.50)
    y75 = int(h * 0.75)
    samples = sorted([
        px[lx, y25],
        px[rx, y25],
        px[lx, y50],
        px[rx, y50],
        px[lx, y75],
    ])
    return samples[2]


def embolden_box_bb8(gray: Image.Image, box: Tuple[int, int, int, int], strength: str) -> None:
    """Apply TYPE_BB8 emboldening in-place on an 8-bit grayscale Pillow image."""
    w, h = gray.size
    x, y, bw, bh = box
    if bw <= 0 or bh <= 0:
        return

    x0 = max(0, x)
    y0 = max(0, y)
    # Expand box width +1px clamped to w - 1 so rightmost stroke's +1px shift is not clipped.
    x1 = min(w - 1, x + bw)
    y1 = min(h - 1, y + bh - 1)
    if x1 <= x0 or y1 < y0:
        return

    bg = detect_background_5px(gray)
    dark_mode = bg < 128
    primary_lut, shift_lut = build_luts(bg, strength)
    px = gray.load()

    for row in range(y0, y1 + 1):
        # Scan right-to-left so reading px[col - 1, row] always sees the original unshifted pixel.
        for col in range(x1, x0 - 1, -1):
            cur = px[col, row]
            p_val = primary_lut[cur]
            if col > x0:
                left = px[col - 1, row]
                s_val = shift_lut[left]
                out = max(p_val, s_val) if dark_mode else min(p_val, s_val)
            else:
                out = p_val
            px[col, row] = out


def load_font(size: int) -> Tuple[ImageFont.FreeTypeFont | ImageFont.ImageFont, str]:
    env_font = os.environ.get(CUSTOM_FONT_ENV)
    if env_font:
        custom_path = Path(env_font)
        if custom_path.exists():
            return ImageFont.truetype(str(custom_path), size=size), custom_path.name
    for fallback in (
        Path(r"C:\Windows\Fonts\georgia.ttf"),
        Path(r"C:\Windows\Fonts\times.ttf"),
        Path("/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf"),
        Path("/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf"),
    ):
        if fallback.exists():
            return ImageFont.truetype(str(fallback), size=size), fallback.name
    return ImageFont.load_default(), "PIL default"


def render_panel(
    font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    label_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    title: str,
    strength: str | None,
    bg_gray: int,
    fg_gray: int,
    tint_rgb: Tuple[int, int, int] | None = None,
) -> Image.Image:
    panel_w, panel_h = 560, 185
    gray = Image.new("L", (panel_w, panel_h), color=bg_gray)
    draw = ImageDraw.Draw(gray)

    # Header bar
    draw.text((16, 12), title, fill=fg_gray, font=label_font)
    sep_gray = min(255, bg_gray + 36) if bg_gray < 128 else max(0, bg_gray - 36)
    draw.line([(16, 38), (panel_w - 16, 38)], fill=sep_gray, width=1)

    lines = [
        ("Narration: ", "She lowered the lantern and listened."),
        ("Dialogue:  ", "\u201cDid you hear that? Someone\u2019s at the gate.\u201d"),
        ("Mixed:     ", "He shook his head. \u201cIt\u2019s only the wind.\u201d"),
    ]

    dialogue_boxes: List[Tuple[int, int, int, int]] = []
    y_cursor = 52
    for prefix, body in lines:
        x_cursor = 16
        draw.text((x_cursor, y_cursor), prefix, fill=fg_gray, font=font)
        prefix_w = int(draw.textlength(prefix, font=font))
        x_body = x_cursor + prefix_w
        draw.text((x_body, y_cursor), body, fill=fg_gray, font=font)

        # Locate quoted span inside body to embolden only the dialogue.
        q_start = body.find("\u201c")
        q_end = body.rfind("\u201d")
        if q_start != -1 and q_end != -1:
            pre_q = body[:q_start]
            quote_str = body[q_start : q_end + 1]
            qx = x_body + int(draw.textlength(pre_q, font=font))
            bbox = draw.textbbox((qx, y_cursor), quote_str, font=font)
            bx0, by0, bx1, by1 = bbox
            dialogue_boxes.append((max(0, bx0 - 1), max(0, by0 - 1), (bx1 - bx0) + 2, (by1 - by0) + 2))

        y_cursor += 40

    if strength is not None:
        for box in dialogue_boxes:
            embolden_box_bb8(gray, box, strength)

    rgb = gray.convert("RGB")
    if tint_rgb is not None:
        # Apply gentle sepia tint while preserving the exact BB8 luminance contrast.
        tr, tg, tb = tint_rgb
        r = gray.point(lambda v: int(v * tr / 255))
        g = gray.point(lambda v: int(v * tg / 255))
        b = gray.point(lambda v: int(v * tb / 255))
        rgb = Image.merge("RGB", (r, g, b))
    return rgb


def main() -> int:
    body_font, font_name = load_font(22)
    label_font, _ = load_font(16)
    title_font, _ = load_font(20)

    themes = [
        ("Light Mode (BB8)", 255, 18, None),
        ("Sepia Mode (BB8)", 240, 28, (255, 244, 224)),
        ("Dark / Night Mode (BB8)", 16, 232, None),
    ]
    modes: List[Tuple[str, str | None]] = [
        ("Normal (Off)", None),
        ("Subtle", "subtle"),
        ("Medium", "medium"),
        ("Strong", "strong"),
    ]

    pad = 16
    header_h = 56
    panel_w, panel_h = 560, 185
    cols = len(modes)
    rows = len(themes)

    canvas_w = pad + cols * (panel_w + pad)
    canvas_h = header_h + pad + rows * (panel_h + pad)
    canvas = Image.new("RGB", (canvas_w, canvas_h), color=(232, 232, 232))
    draw = ImageDraw.Draw(canvas)
    draw.text(
        (pad, 16),
        f"Dialogue Highlight — TYPE_BB8 Embolden Comparison ({font_name}, noise floor d < {NOISE_FLOOR})",
        fill=(25, 25, 25),
        font=title_font,
    )

    for r_idx, (theme_name, bg_g, fg_g, tint) in enumerate(themes):
        for c_idx, (mode_name, strength) in enumerate(modes):
            panel = render_panel(
                body_font,
                label_font,
                f"{theme_name} — {mode_name}",
                strength,
                bg_g,
                fg_g,
                tint,
            )
            px = pad + c_idx * (panel_w + pad)
            py = header_h + pad + r_idx * (panel_h + pad)
            canvas.paste(panel, (px, py))

    OUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(OUT_PATH)
    print(f"Saved visual comparison to {OUT_PATH} ({canvas_w}x{canvas_h}, font={font_name})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
