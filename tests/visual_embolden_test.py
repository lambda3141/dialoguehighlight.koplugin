#!/usr/bin/env python3
"""Visual verification script for Dialogue Highlight v0.2.0 rendering algorithms.

Generates three comparison PNGs in `tests/`:
  1. `embolden_comparison.png`      — TYPE_BB8 LUT + +1px horizontal ink-shift emboldening
                                      across Light, Sepia, and Dark modes (Off/Subtle/Medium/Strong).
  2. `tint_comparison.png`          — RGB anti-aliasing-preserving text tinting across all 6 presets
                                      (navy, warm_brown, forest_green, burgundy, slate, amber) plus
                                      tint+embolden in Light, Sepia, and Dark modes.
  3. `dim_narration_comparison.png` — Dim narration across Light, Sepia, and Dark modes showing
                                      full-contrast dialogue, dimmed narration, untouched header/footer
                                      margins, and a protected saved highlight box.

Set `FONT_PATH` (or `DIALOGUE_TEST_FONT`) to override the serif font; otherwise uses
cross-platform system serif fallbacks.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import Dict, List, Sequence, Tuple

from PIL import Image, ImageDraw, ImageFont

OUT_DIR = Path(__file__).resolve().parent
EMBOLDEN_OUT = OUT_DIR / "embolden_comparison.png"
TINT_OUT = OUT_DIR / "tint_comparison.png"
DIM_OUT = OUT_DIR / "dim_narration_comparison.png"

NOISE_FLOOR = 12

# Strength parameters matching dialogue_renderer.lua: (gain, shift)
STRENGTH_PARAMS: Dict[str, Tuple[float, float]] = {
    "subtle": (1.15, 0.35),
    "medium": (1.30, 0.60),
    "strong": (1.50, 0.85),
}

# Dim narration blend-toward-background factors: (dim_factor) — synced with dialogue_renderer.lua
DIM_FACTORS: Dict[str, float] = {
    "subtle": 0.25,
    "medium": 0.42,
    "strong": 0.58,
}

# RGB text tint presets: (key, display_name, light_rgb, dark_rgb) — synced with dialogue_renderer.lua
COLOR_PRESETS: List[Tuple[str, str, Tuple[int, int, int], Tuple[int, int, int]]] = [
    ("navy", "Navy", (24, 62, 128), (138, 184, 245)),
    ("warm_brown", "Warm brown", (122, 62, 24), (228, 178, 128)),
    ("forest_green", "Forest green", (24, 98, 56), (132, 212, 162)),
    ("burgundy", "Burgundy", (134, 28, 52), (236, 146, 164)),
    ("slate", "Slate", (56, 78, 102), (172, 194, 218)),
    ("amber", "Amber", (154, 88, 14), (244, 196, 112)),
]


def load_font(size: int) -> Tuple[ImageFont.FreeTypeFont | ImageFont.ImageFont, str]:
    for env_var in ("FONT_PATH", "DIALOGUE_TEST_FONT"):
        env_font = os.environ.get(env_var)
        if env_font:
            custom_path = Path(env_font)
            if custom_path.exists():
                return ImageFont.truetype(str(custom_path), size=size), custom_path.name
    for fallback in (
        Path(r"C:\Windows\Fonts\georgia.ttf"),
        Path(r"C:\Windows\Fonts\times.ttf"),
        Path("/System/Library/Fonts/Supplemental/Georgia.ttf"),
        Path("/System/Library/Fonts/Times.ttc"),
        Path("/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf"),
        Path("/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf"),
    ):
        if fallback.exists():
            return ImageFont.truetype(str(fallback), size=size), fallback.name
    return ImageFont.load_default(), "PIL default"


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


def detect_background_5px_gray(gray: Image.Image) -> int:
    w, h = gray.size
    px = gray.load()
    lx = min(2, w - 1)
    rx = max(0, w - 3)
    y25 = int(h * 0.25)
    y50 = int(h * 0.50)
    y75 = int(h * 0.75)
    samples = sorted([px[lx, y25], px[rx, y25], px[lx, y50], px[rx, y50], px[lx, y75]])
    return samples[2]


def detect_background_5px_rgb(img: Image.Image) -> Tuple[int, int, int]:
    w, h = img.size
    px = img.load()
    lx = min(2, w - 1)
    rx = max(0, w - 3)
    y25 = int(h * 0.25)
    y50 = int(h * 0.50)
    y75 = int(h * 0.75)
    pts = [px[lx, y25], px[rx, y25], px[lx, y50], px[rx, y50], px[lx, y75]]
    r = sorted(p[0] for p in pts)[2]
    g = sorted(p[1] for p in pts)[2]
    b = sorted(p[2] for p in pts)[2]
    return (r, g, b)


def embolden_box_bb8(gray: Image.Image, box: Tuple[int, int, int, int], strength: str) -> None:
    w, h = gray.size
    x, y, bw, bh = box
    if bw <= 0 or bh <= 0:
        return

    x0 = max(0, x)
    y0 = max(0, y)
    x1 = min(w - 1, x + bw)
    y1 = min(h - 1, y + bh - 1)
    if x1 <= x0 or y1 < y0:
        return

    bg = detect_background_5px_gray(gray)
    dark_mode = bg < 128
    primary_lut, shift_lut = build_luts(bg, strength)
    px = gray.load()

    for row in range(y0, y1 + 1):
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


def tint_box_rgb(
    img: Image.Image,
    box: Tuple[int, int, int, int],
    target_rgb: Tuple[int, int, int],
    embolden: bool = False,
    strength: str = "medium",
) -> None:
    """Apply anti-aliasing-preserving RGB text tinting (optionally with emboldening)."""
    w, h = img.size
    x, y, bw, bh = box
    if bw <= 0 or bh <= 0:
        return

    x0 = max(0, x)
    y0 = max(0, y)
    x1 = min(w - 1, x + bw)
    y1 = min(h - 1, y + bh - 1)
    if x1 <= x0 or y1 < y0:
        return

    bg_r, bg_g, bg_b = detect_background_5px_rgb(img)
    bg_luma = int((bg_r * 77 + bg_g * 150 + bg_b * 29) >> 8)
    dark_mode = bg_luma < 128
    max_ink = max(1, (255 - bg_luma) if dark_mode else bg_luma)
    gain, shift_w = STRENGTH_PARAMS[strength]
    tr, tg, tb = target_rgb
    px = img.load()

    for row in range(y0, y1 + 1):
        # Capture original ink coverage for the row so +1px shift never smears.
        orig_ink: List[float] = []
        for col in range(x0, x1 + 1):
            r, g, b = px[col, row]
            luma = int((r * 77 + g * 150 + b * 29) >> 8)
            d = (luma - bg_luma) if dark_mode else (bg_luma - luma)
            orig_ink.append(0.0 if d < NOISE_FLOOR else min(1.0, d / max_ink))

        for idx, col in enumerate(range(x0, x1 + 1)):
            alpha = orig_ink[idx]
            if embolden:
                p_alpha = min(1.0, alpha * gain) if alpha > 0.0 else 0.0
                s_alpha = min(1.0, orig_ink[idx - 1] * shift_w) if idx > 0 and orig_ink[idx - 1] > 0.0 else 0.0
                alpha = max(p_alpha, s_alpha)
            if alpha <= 0.0:
                continue
            out_r = int(bg_r + (tr - bg_r) * alpha + 0.5)
            out_g = int(bg_g + (tg - bg_g) * alpha + 0.5)
            out_b = int(bg_b + (tb - bg_b) * alpha + 0.5)
            px[col, row] = (
                max(0, min(255, out_r)),
                max(0, min(255, out_g)),
                max(0, min(255, out_b)),
            )


def dim_narration_rgb(
    img: Image.Image,
    content_rect: Tuple[int, int, int, int],
    protect_boxes: Sequence[Tuple[int, int, int, int]],
    strength: str,
) -> None:
    """Soften non-dialogue ink inside content_rect while preserving protected boxes."""
    w, h = img.size
    cx, cy, cw, ch = content_rect
    x0 = max(0, cx)
    y0 = max(0, cy)
    x1 = min(w - 1, cx + cw - 1)
    y1 = min(h - 1, cy + ch - 1)
    if x1 < x0 or y1 < y0:
        return

    bg_r, bg_g, bg_b = detect_background_5px_rgb(img)
    bg_luma = int((bg_r * 77 + bg_g * 150 + bg_b * 29) >> 8)
    dark_mode = bg_luma < 128
    dim_factor = DIM_FACTORS[strength]
    px = img.load()

    norm_protect = [(bx, by, bx + bw, by + bh) for (bx, by, bw, bh) in protect_boxes]

    for row in range(y0, y1 + 1):
        row_spans = [(px0, px1) for (px0, py0, px1, py1) in norm_protect if py0 <= row < py1]
        for col in range(x0, x1 + 1):
            protected = False
            for sx0, sx1 in row_spans:
                if sx0 <= col < sx1:
                    protected = True
                    break
            if protected:
                continue
            r, g, b = px[col, row]
            luma = int((r * 77 + g * 150 + b * 29) >> 8)
            d = (luma - bg_luma) if dark_mode else (bg_luma - luma)
            if d < NOISE_FLOOR:
                continue
            out_r = int(r + (bg_r - r) * dim_factor + 0.5)
            out_g = int(g + (bg_g - g) * dim_factor + 0.5)
            out_b = int(b + (bg_b - b) * dim_factor + 0.5)
            px[col, row] = (out_r, out_g, out_b)


def render_embolden_panel(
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
        tr, tg, tb = tint_rgb
        r = gray.point(lambda v: int(v * tr / 255))
        g = gray.point(lambda v: int(v * tg / 255))
        b = gray.point(lambda v: int(v * tb / 255))
        rgb = Image.merge("RGB", (r, g, b))
    return rgb


def generate_embolden_comparison(
    body_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    label_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    title_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    font_name: str,
) -> Path:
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
    canvas_w = pad + len(modes) * (panel_w + pad)
    canvas_h = header_h + pad + len(themes) * (panel_h + pad)
    canvas = Image.new("RGB", (canvas_w, canvas_h), color=(232, 232, 232))
    draw = ImageDraw.Draw(canvas)
    draw.text(
        (pad, 16),
        f"Dialogue Highlight v0.2.0 — TYPE_BB8 Embolden Comparison ({font_name}, noise floor d < {NOISE_FLOOR})",
        fill=(25, 25, 25),
        font=title_font,
    )

    for r_idx, (theme_name, bg_g, fg_g, tint) in enumerate(themes):
        for c_idx, (mode_name, strength) in enumerate(modes):
            panel = render_embolden_panel(
                body_font, label_font, f"{theme_name} — {mode_name}", strength, bg_g, fg_g, tint
            )
            px = pad + c_idx * (panel_w + pad)
            py = header_h + pad + r_idx * (panel_h + pad)
            canvas.paste(panel, (px, py))

    canvas.save(EMBOLDEN_OUT)
    print(f"Saved embolden comparison to {EMBOLDEN_OUT} ({canvas_w}x{canvas_h})")
    return EMBOLDEN_OUT


def render_tint_panel(
    font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    label_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    title: str,
    bg_rgb: Tuple[int, int, int],
    fg_rgb: Tuple[int, int, int],
    target_rgb: Tuple[int, int, int] | None,
    embolden: bool = False,
) -> Image.Image:
    panel_w, panel_h = 460, 170
    img = Image.new("RGB", (panel_w, panel_h), color=bg_rgb)
    draw = ImageDraw.Draw(img)

    draw.text((14, 10), title, fill=fg_rgb, font=label_font)
    sep_rgb = tuple(min(255, c + 40) if bg_rgb[0] < 128 else max(0, c - 40) for c in bg_rgb)
    draw.line([(14, 34), (panel_w - 14, 34)], fill=sep_rgb, width=1)

    lines = [
        "She lowered the lantern and listened.",
        "\u201cDid you hear that at the gate?\u201d",
        "He nodded. \u201cOnly the wind.\u201d",
    ]
    dialogue_boxes: List[Tuple[int, int, int, int]] = []
    y_cursor = 46
    for line in lines:
        draw.text((14, y_cursor), line, fill=fg_rgb, font=font)
        q_start = line.find("\u201c")
        q_end = line.rfind("\u201d")
        if q_start != -1 and q_end != -1:
            pre_q = line[:q_start]
            q_str = line[q_start : q_end + 1]
            qx = 14 + int(draw.textlength(pre_q, font=font))
            bx0, by0, bx1, by1 = draw.textbbox((qx, y_cursor), q_str, font=font)
            dialogue_boxes.append((max(0, bx0 - 1), max(0, by0 - 1), (bx1 - bx0) + 2, (by1 - by0) + 2))
        y_cursor += 38

    if target_rgb is not None:
        for box in dialogue_boxes:
            tint_box_rgb(img, box, target_rgb, embolden=embolden, strength="medium")

    return img


def generate_tint_comparison(
    body_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    label_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    title_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    font_name: str,
) -> Path:
    themes = [
        ("Light", (255, 255, 255), (20, 20, 20), False),
        ("Sepia", (244, 234, 214), (36, 28, 20), False),
        ("Dark", (18, 20, 24), (228, 228, 228), True),
    ]
    columns: List[Tuple[str, Tuple[int, int, int] | None, Tuple[int, int, int] | None, bool]] = [
        (label, light_rgb, dark_rgb, False) for (_key, label, light_rgb, dark_rgb) in COLOR_PRESETS
    ]
    # Add tint + embolden showcase column using Navy preset
    columns.append(("Navy + Embolden", COLOR_PRESETS[0][2], COLOR_PRESETS[0][3], True))

    pad = 14
    header_h = 54
    panel_w, panel_h = 460, 170
    canvas_w = pad + len(columns) * (panel_w + pad)
    canvas_h = header_h + pad + len(themes) * (panel_h + pad)
    canvas = Image.new("RGB", (canvas_w, canvas_h), color=(228, 228, 228))
    draw = ImageDraw.Draw(canvas)
    draw.text(
        (pad, 14),
        f"Dialogue Highlight v0.2.0 — RGB Text Tint Presets & Tint+Embolden ({font_name})",
        fill=(25, 25, 25),
        font=title_font,
    )

    for r_idx, (theme_name, bg_rgb, fg_rgb, is_dark) in enumerate(themes):
        for c_idx, (col_label, light_rgb, dark_rgb, embolden) in enumerate(columns):
            target = dark_rgb if is_dark else light_rgb
            panel = render_tint_panel(
                body_font,
                label_font,
                f"{theme_name} — {col_label}",
                bg_rgb,
                fg_rgb,
                target,
                embolden=embolden,
            )
            px = pad + c_idx * (panel_w + pad)
            py = header_h + pad + r_idx * (panel_h + pad)
            canvas.paste(panel, (px, py))

    canvas.save(TINT_OUT)
    print(f"Saved RGB tint comparison to {TINT_OUT} ({canvas_w}x{canvas_h})")
    return TINT_OUT


def render_dim_panel(
    font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    label_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    title: str,
    bg_rgb: Tuple[int, int, int],
    fg_rgb: Tuple[int, int, int],
    hl_bg_rgb: Tuple[int, int, int],
    strength: str | None,
) -> Image.Image:
    panel_w, panel_h = 540, 235
    img = Image.new("RGB", (panel_w, panel_h), color=bg_rgb)
    draw = ImageDraw.Draw(img)

    sep_rgb = tuple(min(255, c + 40) if bg_rgb[0] < 128 else max(0, c - 40) for c in bg_rgb)

    # Top header (outside content_rect — must NOT be dimmed)
    draw.text((16, 10), title, fill=fg_rgb, font=label_font)
    draw.line([(16, 34), (panel_w - 16, 34)], fill=sep_rgb, width=1)

    content_rect = (16, 40, panel_w - 32, 152)

    # Saved highlight box on line 1 (must be protected via protect_boxes)
    line1_pre = "She paused near the "
    line1_hl = "iron gate"
    line1_post = " in silence."
    y1 = 48
    hl_x = 16 + int(draw.textlength(line1_pre, font=font))
    hx0, hy0, hx1, hy1 = draw.textbbox((hl_x, y1), line1_hl, font=font)
    hl_box = (hx0 - 2, hy0 - 2, (hx1 - hx0) + 4, (hy1 - hy0) + 4)
    draw.rectangle([hl_box[0], hl_box[1], hl_box[0] + hl_box[2], hl_box[1] + hl_box[3]], fill=hl_bg_rgb)
    draw.text((16, y1), line1_pre + line1_hl + line1_post, fill=fg_rgb, font=font)

    # Line 2: pure dialogue (must remain full contrast)
    line2 = "\u201cDid you hear that? Someone\u2019s outside.\u201d"
    y2 = 88
    draw.text((16, y2), line2, fill=fg_rgb, font=font)
    d2x0, d2y0, d2x1, d2y1 = draw.textbbox((16, y2), line2, font=font)
    diag1_box = (max(0, d2x0 - 1), max(0, d2y0 - 1), (d2x1 - d2x0) + 2, (d2y1 - d2y0) + 2)

    # Line 3: mixed narration + dialogue
    line3_pre = "He shook his head. "
    line3_q = "\u201cOnly the wind.\u201d"
    y3 = 128
    draw.text((16, y3), line3_pre + line3_q, fill=fg_rgb, font=font)
    q3_x = 16 + int(draw.textlength(line3_pre, font=font))
    d3x0, d3y0, d3x1, d3y1 = draw.textbbox((q3_x, y3), line3_q, font=font)
    diag2_box = (max(0, d3x0 - 1), max(0, d3y0 - 1), (d3x1 - d3x0) + 2, (d3y1 - d3y0) + 2)

    # Bottom footer (outside content_rect — must NOT be dimmed)
    draw.line([(16, 198), (panel_w - 16, 198)], fill=sep_rgb, width=1)
    draw.text((16, 204), "Chapter 4  •  Page 82 / 310  (footer untouched)", fill=fg_rgb, font=label_font)

    if strength is not None:
        dim_narration_rgb(img, content_rect, [diag1_box, diag2_box, hl_box], strength)

    return img


def generate_dim_comparison(
    body_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    label_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    title_font: ImageFont.FreeTypeFont | ImageFont.ImageFont,
    font_name: str,
) -> Path:
    themes = [
        ("Light", (255, 255, 255), (20, 20, 20), (255, 240, 170)),
        ("Sepia", (244, 234, 214), (34, 26, 18), (242, 222, 148)),
        ("Dark", (18, 20, 24), (228, 228, 228), (64, 58, 28)),
    ]
    modes: List[Tuple[str, str | None]] = [
        ("Normal (Off)", None),
        ("Dim Subtle", "subtle"),
        ("Dim Medium", "medium"),
        ("Dim Strong", "strong"),
    ]

    pad = 16
    header_h = 56
    panel_w, panel_h = 540, 235
    canvas_w = pad + len(modes) * (panel_w + pad)
    canvas_h = header_h + pad + len(themes) * (panel_h + pad)
    canvas = Image.new("RGB", (canvas_w, canvas_h), color=(232, 232, 232))
    draw = ImageDraw.Draw(canvas)
    draw.text(
        (pad, 16),
        f"Dialogue Highlight v0.2.0 — Dim Narration Comparison ({font_name}, dialogue + saved highlight + footer protected)",
        fill=(25, 25, 25),
        font=title_font,
    )

    for r_idx, (theme_name, bg_rgb, fg_rgb, hl_bg_rgb) in enumerate(themes):
        for c_idx, (mode_name, strength) in enumerate(modes):
            panel = render_dim_panel(
                body_font,
                label_font,
                f"{theme_name} — {mode_name}",
                bg_rgb,
                fg_rgb,
                hl_bg_rgb,
                strength,
            )
            px = pad + c_idx * (panel_w + pad)
            py = header_h + pad + r_idx * (panel_h + pad)
            canvas.paste(panel, (px, py))

    canvas.save(DIM_OUT)
    print(f"Saved dim narration comparison to {DIM_OUT} ({canvas_w}x{canvas_h})")
    return DIM_OUT


def main() -> int:
    body_font, font_name = load_font(21)
    label_font, _ = load_font(15)
    title_font, _ = load_font(19)

    generate_embolden_comparison(body_font, label_font, title_font, font_name)
    generate_tint_comparison(body_font, label_font, title_font, font_name)
    generate_dim_comparison(body_font, label_font, title_font, font_name)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
