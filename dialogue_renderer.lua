--[[--
Pixel-level dialogue highlight renderer for KOReader Blitbuffers.

Supports seven visual styles across four strengths ("subtle", "medium", "strong",
"custom"):
  - "embolden": Fast LuaJIT FFI paths for Blitbuffer.TYPE_BB8 and
    TYPE_BBRGB24/32 (all 4 rotations, right-to-left row scan with left-neighbor
    carry, +1px horizontal ink shift, 256-entry LUTs with noise floor d < 12,
    and 5-point vertical-margin background detection for light, sepia, and dark
    modes) plus a generic fallback for BB4, BB8A, and RGB16 buffers. Supports
    custom gain/shift parameters.
  - "tint": Anti-aliasing-preserving RGB text color tinting on RGB buffers
    with light/sepia and dark-mode preset palettes; falls back cleanly to
    "embolden" on grayscale buffers.
  - "tint_embolden": Combined RGB text color tinting and emboldening on RGB
    buffers; falls back cleanly to "embolden" on grayscale buffers.
  - "shade": Colored translucent shading on RGB buffers (via blendRectRGB32)
    and grayscale shading on non-RGB buffers (via darkenRect/lightenRect).
  - "underline": Preset-colored underline on RGB buffers (via paintRectRGB32)
    and grayscale underline on non-RGB buffers (via paintRect).
  - "dim_narration": Preserves dialogue boxes and protected boxes (e.g. saved
    highlights) at full contrast while softening non-dialogue ink inside the
    page content region toward the detected background color.
  - "dim_dialogue": Softens ink inside dialogue boxes toward the detected
    background color while preserving narration at full contrast.

@module dialogue_renderer
--]]

local bit = require("bit")
local ffi = require("ffi")
local Blitbuffer = require("ffi/blitbuffer")

local floor = math.floor
local ceil = math.ceil
local min = math.min
local max = math.max
local band = bit.band
local bor = bit.bor
local lshift = bit.lshift
local rshift = bit.rshift
local tobit = bit.tobit

local uint8pt = ffi.typeof("uint8_t*")
local uint32pt = ffi.typeof("uint32_t*")
local int32pt = ffi.typeof("int32_t*")
local uint32_t = ffi.typeof("uint32_t")
local uintptr_t = ffi.typeof("uintptr_t")
local IS_LE = ffi.abi("le")

local TYPE_BB8 = Blitbuffer.TYPE_BB8
local TYPE_BB8A = Blitbuffer.TYPE_BB8A
local TYPE_BBRGB24 = Blitbuffer.TYPE_BBRGB24
local TYPE_BBRGB32 = Blitbuffer.TYPE_BBRGB32
local Color8 = Blitbuffer.Color8
local Color8A = Blitbuffer.Color8A
local ColorRGB24 = Blitbuffer.ColorRGB24
local ColorRGB32 = Blitbuffer.ColorRGB32

local NOISE_FLOOR = 12
local DEFAULT_COLOR_PRESET = "navy"
local DEFAULT_CUSTOM_GAIN = 1.30
local DEFAULT_CUSTOM_SHIFT = 0.60

-- Embolden parameters:
--   gain:  multiplier on existing ink distance from background
--   shift: fraction of left-neighbor ink distance shifted +1px right
local EMBOLDEN_PARAMS = {
    subtle = { gain = 1.15, shift = 0.35 },
    medium = { gain = 1.30, shift = 0.60 },
    strong = { gain = 1.50, shift = 0.85 },
}

-- RGB color presets for light/sepia and dark modes
local COLOR_PRESETS = {
    navy = {
        light = { 24, 62, 128 },
        dark  = { 138, 184, 245 },
    },
    warm_brown = {
        light = { 122, 62, 24 },
        dark  = { 228, 178, 128 },
    },
    forest_green = {
        light = { 24, 98, 56 },
        dark  = { 132, 212, 162 },
    },
    burgundy = {
        light = { 134, 28, 52 },
        dark  = { 236, 146, 164 },
    },
    slate = {
        light = { 56, 78, 102 },
        dark  = { 172, 194, 218 },
    },
    amber = {
        light = { 154, 88, 14 },
        dark  = { 244, 196, 112 },
    },
}

-- RGB tint intensity (blend toward target preset ink color)
local TINT_BLEND = {
    subtle = 0.55,
    medium = 0.80,
    strong = 1.00,
}

-- Grayscale shade opacity factors (passed to darkenRect / lightenRect)
local SHADE_ALPHA = {
    subtle = 0.08,
    medium = 0.15,
    strong = 0.24,
}

-- RGB shade opacity factors (passed to blendRectRGB32)
local RGB_SHADE_ALPHA = {
    subtle = 0.12,
    medium = 0.20,
    strong = 0.30,
}

-- Narration dimming factors (fraction of ink distance blended toward background)
local DIM_FACTOR = {
    subtle = 0.25,
    medium = 0.42,
    strong = 0.58,
}

-- Underline thickness (px) and grayscale colors for light vs dark backgrounds
local UNDERLINE_PARAMS = {
    subtle = {
        thickness = 1,
        light_color = Blitbuffer.COLOR_GRAY_9,
        dark_color  = Blitbuffer.COLOR_GRAY_6,
    },
    medium = {
        thickness = 2,
        light_color = Blitbuffer.COLOR_GRAY_5,
        dark_color  = Blitbuffer.COLOR_GRAY_B,
    },
    strong = {
        thickness = 3,
        light_color = Blitbuffer.COLOR_GRAY_2,
        dark_color  = Blitbuffer.COLOR_GRAY_E,
    },
}

-- Preset LUT caches keyed by [strength][bg]
local embolden_lut_cache = {
    subtle = {},
    medium = {},
    strong = {},
}

-- Single-slot cache for custom embolden LUTs (prevents unbounded cache growth)
local custom_embolden_cache = {
    gain = nil,
    shift = nil,
    bg = nil,
    entry = nil,
}

-- Preset LUT caches for dim_narration keyed by [strength][bg]
local dim_lut_cache = {
    subtle = {},
    medium = {},
    strong = {},
}

-- Single-slot cache for custom dim_narration LUTs
local custom_dim_cache = {
    factor = nil,
    bg = nil,
    lut = nil,
}

local function clamp(v, lo, hi)
    if not v or v ~= v then return lo end
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function normalizeStrength(strength)
    if strength == "custom" or EMBOLDEN_PARAMS[strength] then
        return strength
    end
    return "medium"
end

local function resolveColorPreset(opts)
    local name = opts and opts.color_preset or DEFAULT_COLOR_PRESET
    return COLOR_PRESETS[name] or COLOR_PRESETS[DEFAULT_COLOR_PRESET]
end

local function resolveEmboldenParams(strength, opts)
    if strength == "custom" then
        local gain = tonumber(opts and opts.custom_gain)
        if not gain or gain ~= gain then gain = DEFAULT_CUSTOM_GAIN end
        local shift = tonumber(opts and opts.custom_shift)
        if not shift or shift ~= shift then shift = DEFAULT_CUSTOM_SHIFT end
        return clamp(gain, 1.00, 2.00), clamp(shift, 0.00, 1.00)
    end
    local params = EMBOLDEN_PARAMS[strength] or EMBOLDEN_PARAMS.medium
    return params.gain, params.shift
end

--- Compute a normalized custom intensity in [0, 1] from custom gain/shift.
local function resolveCustomIntensity(opts)
    local gain, shift = resolveEmboldenParams("custom", opts)
    local g_norm = clamp((gain - 1.00) / 0.60, 0.0, 1.0)
    return clamp(0.5 * g_norm + 0.5 * shift, 0.0, 1.0)
end

local function resolveTintMix(strength, opts)
    if strength == "custom" then
        return clamp(0.45 + 0.55 * resolveCustomIntensity(opts), 0.35, 1.00)
    end
    return TINT_BLEND[strength] or TINT_BLEND.medium
end

local function resolveShadeAlpha(strength, opts, is_rgb)
    if strength == "custom" then
        local u = resolveCustomIntensity(opts)
        if is_rgb then
            return clamp(0.08 + 0.24 * u, 0.06, 0.35)
        end
        return clamp(0.06 + 0.22 * u, 0.05, 0.30)
    end
    if is_rgb then
        return RGB_SHADE_ALPHA[strength] or RGB_SHADE_ALPHA.medium
    end
    return SHADE_ALPHA[strength] or SHADE_ALPHA.medium
end

local function resolveDimFactor(strength, opts)
    if strength == "custom" then
        return clamp(0.18 + 0.45 * resolveCustomIntensity(opts), 0.12, 0.68)
    end
    return DIM_FACTOR[strength] or DIM_FACTOR.medium
end

local function resolveUnderlineParams(strength, opts)
    if strength == "custom" then
        local u = resolveCustomIntensity(opts)
        if u < 0.33 then
            return UNDERLINE_PARAMS.subtle
        elseif u < 0.67 then
            return UNDERLINE_PARAMS.medium
        end
        return UNDERLINE_PARAMS.strong
    end
    return UNDERLINE_PARAMS[strength] or UNDERLINE_PARAMS.medium
end

--- Build a 256-entry pair of uint8_t LUTs for emboldening at (gain, shift, bg).
-- Below NOISE_FLOOR (d < 12), self_lut[v] = v and shift_lut[v] = identity element
-- (255 for min in light/sepia mode, 0 for max in dark mode), so background pixels
-- and dithering noise are never modified.
local function buildEmboldenLUTs(gain, shift, bg)
    local is_dark = bg < 128

    local self_lut = ffi.new("uint8_t[256]")
    local shift_lut = ffi.new("uint8_t[256]")

    if not is_dark then
        -- Light or sepia background: ink is darker than bg (v < bg)
        for v = 0, 255 do
            local d = bg - v
            if d < NOISE_FLOOR then
                self_lut[v] = v
                shift_lut[v] = 255
            else
                local sv = bg - floor(d * gain + 0.5)
                if sv < 0 then sv = 0 end
                self_lut[v] = sv

                local shv = bg - floor(d * shift + 0.5)
                if shv < 0 then shv = 0 end
                shift_lut[v] = shv
            end
        end
    else
        -- Dark background: ink is brighter than bg (v > bg)
        for v = 0, 255 do
            local d = v - bg
            if d < NOISE_FLOOR then
                self_lut[v] = v
                shift_lut[v] = 0
            else
                local sv = bg + floor(d * gain + 0.5)
                if sv > 255 then sv = 255 end
                self_lut[v] = sv

                local shv = bg + floor(d * shift + 0.5)
                if shv > 255 then shv = 255 end
                shift_lut[v] = shv
            end
        end
    end

    return {
        self_lut = self_lut,
        shift_lut = shift_lut,
        is_dark = is_dark,
    }
end

local function getEmboldenLUTs(strength, bg, opts)
    if strength == "custom" then
        local gain, shift = resolveEmboldenParams("custom", opts)
        if custom_embolden_cache.entry
            and custom_embolden_cache.gain == gain
            and custom_embolden_cache.shift == shift
            and custom_embolden_cache.bg == bg
        then
            return custom_embolden_cache.entry
        end
        local entry = buildEmboldenLUTs(gain, shift, bg)
        custom_embolden_cache.gain = gain
        custom_embolden_cache.shift = shift
        custom_embolden_cache.bg = bg
        custom_embolden_cache.entry = entry
        return entry
    end

    local by_bg = embolden_lut_cache[strength]
    local entry = by_bg[bg]
    if not entry then
        local params = EMBOLDEN_PARAMS[strength]
        entry = buildEmboldenLUTs(params.gain, params.shift, bg)
        by_bg[bg] = entry
    end
    return entry
end

--- Build a 256-entry uint8_t LUT for dimming ink pixels toward bg.
-- Pixels within NOISE_FLOOR of bg are left untouched.
local function buildDimLUT(factor, bg)
    local is_dark = bg < 128
    local keep = 1.0 - factor
    local lut = ffi.new("uint8_t[256]")

    if not is_dark then
        for v = 0, 255 do
            local d = bg - v
            if d < NOISE_FLOOR then
                lut[v] = v
            else
                local nv = bg - floor(d * keep + 0.5)
                if nv < 0 then nv = 0 elseif nv > 255 then nv = 255 end
                lut[v] = nv
            end
        end
    else
        for v = 0, 255 do
            local d = v - bg
            if d < NOISE_FLOOR then
                lut[v] = v
            else
                local nv = bg + floor(d * keep + 0.5)
                if nv < 0 then nv = 0 elseif nv > 255 then nv = 255 end
                lut[v] = nv
            end
        end
    end

    return lut
end

local function getDimLUT(strength, bg, opts)
    if strength == "custom" then
        local factor = resolveDimFactor("custom", opts)
        if custom_dim_cache.lut
            and custom_dim_cache.factor == factor
            and custom_dim_cache.bg == bg
        then
            return custom_dim_cache.lut
        end
        local lut = buildDimLUT(factor, bg)
        custom_dim_cache.factor = factor
        custom_dim_cache.bg = bg
        custom_dim_cache.lut = lut
        return lut
    end

    local by_bg = dim_lut_cache[strength]
    local lut = by_bg[bg]
    if not lut then
        lut = buildDimLUT(DIM_FACTOR[strength], bg)
        by_bg[bg] = lut
    end
    return lut
end

-- Precompute common pure-white (255) and pure-black (0) LUTs at module load
for strength_name in pairs(EMBOLDEN_PARAMS) do
    getEmboldenLUTs(strength_name, 255)
    getEmboldenLUTs(strength_name, 0)
    getDimLUT(strength_name, 255)
    getDimLUT(strength_name, 0)
end

--- Return the median of 5 numeric values without table allocation.
local function median5(a, b, c, d, e)
    if a > b then a, b = b, a end
    if c > d then c, d = d, c end
    if a > c then a, c = c, a; b, d = d, b end
    if b > e then b, e = e, b end
    if b > c then b, c = c, b; e, d = d, e end
    if c > e then return e else return c end
end

--- Compute the 5 edge sample coordinates in logical buffer space.
-- Samples left and right margins vertically (25%, 50%, 75%) to avoid both
-- top status bars / headers and bottom footers.
local function getEdgeSampleCoords(bb_w, bb_h)
    local lx = min(2, bb_w - 1)
    local rx = max(0, bb_w - 3)
    local y25 = floor(bb_h * 0.25)
    local y50 = floor(bb_h * 0.50)
    local y75 = floor(bb_h * 0.75)
    return lx, y25, rx, y25, lx, y50, rx, y50, lx, y75
end

--- Compute physical byte offset and logical step deltas for TYPE_BB8.
-- Matches Blitbuffer:getPhysicalCoordinates(x, y) in ffi/blitbuffer.lua:
--   rot 0: px = x,            py = y
--   rot 1: px = bb.w - y - 1, py = x
--   rot 2: px = bb.w - x - 1, py = bb.h - y - 1
--   rot 3: px = y,            py = bb.h - x - 1
local function getBB8Traversal(rot, pw, ph, stride, x, y)
    if rot == 0 then
        return y * stride + x, 1, stride
    elseif rot == 1 then
        return x * stride + (pw - y - 1), stride, -1
    elseif rot == 2 then
        return (ph - y - 1) * stride + (pw - x - 1), -1, -stride
    else -- rot == 3
        return (ph - x - 1) * stride + y, -stride, 1
    end
end

--- Compute physical byte offset and logical step deltas for RGB24 (bpp=3) and RGB32 (bpp=4).
-- Matches Blitbuffer:getPhysicalCoordinates(x, y) in ffi/blitbuffer.lua.
local function getRGBTraversal(rot, pw, ph, stride, bpp, x, y)
    if rot == 0 then
        return y * stride + x * bpp, bpp, stride
    elseif rot == 1 then
        return x * stride + (pw - y - 1) * bpp, stride, -bpp
    elseif rot == 2 then
        return (ph - y - 1) * stride + (pw - x - 1) * bpp, -bpp, -stride
    else -- rot == 3
        return (ph - x - 1) * stride + y * bpp, -stride, bpp
    end
end

--- Return pointer alignment modulo 4 safely on both 32-bit and 64-bit platforms.
local function getPtrAlign4(ptr)
    return band(tonumber(ffi.cast(uint32_t, ffi.cast(uintptr_t, ptr))), 3)
end

--- Return bytes-per-pixel (3 or 4) when bb supports direct RGB24/RGB32 FFI access, else nil.
local function getFastRGBBpp(bb)
    if bb.data == nil then return nil end
    local bb_type = bb:getType()
    if bb_type == TYPE_BBRGB32 then
        return 4
    elseif bb_type == TYPE_BBRGB24 then
        return 3
    end
    return nil
end

--- Return true when raw physical memory is light/un-inverted and hardware/blit inverts it on display.
-- Covers both Android night mode (getInverse() == 1 and canUseCbb()) and HW-inverted e-ink night mode
-- (Device:canHWInvert() == true, Screen.night_mode == true, bb:getInverse() == 0).
local function isHWInverted(bb, opts)
    return (bb:getInverse() == 1 and bb:canUseCbb())
        or (opts ~= nil and opts.hw_night_mode == true)
end

--- Return true when an RGB32 buffer is little-endian and 4-byte aligned for int32_t* word access.
local function canUseRGB32WordPath(data, stride, bpp)
    return bpp == 4 and IS_LE and getPtrAlign4(data) == 0 and band(stride, 3) == 0
end

--- Exact ColorRGB24/ColorRGB32:getColor8() luminance formula from ffi/blitbuffer.lua.
local function rgbLuminance(r, g, b)
    return rshift(4898 * r + 9618 * g + 1869 * b, 14)
end

local function sampleBB8Pixel(data, rot, pw, ph, stride, x, y)
    local idx = getBB8Traversal(rot, pw, ph, stride, x, y)
    return data[idx]
end

local function sampleRGBPixel(data, rot, pw, ph, stride, bpp, x, y)
    local idx = getRGBTraversal(rot, pw, ph, stride, bpp, x, y)
    return data[idx], data[idx + 1], data[idx + 2]
end

--- Detect background luminance in raw BB8 memory space from 5 edge pixels.
local function detectBackgroundBB8(data, rot, pw, ph, stride, bb_w, bb_h)
    local x1, y1, x2, y2, x3, y3, x4, y4, x5, y5 = getEdgeSampleCoords(bb_w, bb_h)
    local v1 = sampleBB8Pixel(data, rot, pw, ph, stride, x1, y1)
    local v2 = sampleBB8Pixel(data, rot, pw, ph, stride, x2, y2)
    local v3 = sampleBB8Pixel(data, rot, pw, ph, stride, x3, y3)
    local v4 = sampleBB8Pixel(data, rot, pw, ph, stride, x4, y4)
    local v5 = sampleBB8Pixel(data, rot, pw, ph, stride, x5, y5)
    return median5(v1, v2, v3, v4, v5)
end

--- Detect background luminance and RGB channels in raw physical RGB24/RGB32 memory from 5 edge pixels.
local function detectBackgroundRGBRaw(data, rot, pw, ph, stride, bpp, bb_w, bb_h)
    local x1, y1, x2, y2, x3, y3, x4, y4, x5, y5 = getEdgeSampleCoords(bb_w, bb_h)
    local r1, g1, b1 = sampleRGBPixel(data, rot, pw, ph, stride, bpp, x1, y1)
    local r2, g2, b2 = sampleRGBPixel(data, rot, pw, ph, stride, bpp, x2, y2)
    local r3, g3, b3 = sampleRGBPixel(data, rot, pw, ph, stride, bpp, x3, y3)
    local r4, g4, b4 = sampleRGBPixel(data, rot, pw, ph, stride, bpp, x4, y4)
    local r5, g5, b5 = sampleRGBPixel(data, rot, pw, ph, stride, bpp, x5, y5)

    local lum = median5(
        rgbLuminance(r1, g1, b1),
        rgbLuminance(r2, g2, b2),
        rgbLuminance(r3, g3, b3),
        rgbLuminance(r4, g4, b4),
        rgbLuminance(r5, g5, b5)
    )
    local bg_r = median5(r1, r2, r3, r4, r5)
    local bg_g = median5(g1, g2, g3, g4, g5)
    local bg_b = median5(b1, b2, b3, b4, b5)
    return lum, bg_r, bg_g, bg_b
end

--- Detect background luminance (and RGB channels) in logical getPixel space from 5 edge pixels.
local function detectBackgroundGeneric(bb, bb_w, bb_h, is_rgb)
    local x1, y1, x2, y2, x3, y3, x4, y4, x5, y5 = getEdgeSampleCoords(bb_w, bb_h)
    local c1 = bb:getPixel(x1, y1)
    local c2 = bb:getPixel(x2, y2)
    local c3 = bb:getPixel(x3, y3)
    local c4 = bb:getPixel(x4, y4)
    local c5 = bb:getPixel(x5, y5)

    local lum = median5(
        c1:getColor8().a,
        c2:getColor8().a,
        c3:getColor8().a,
        c4:getColor8().a,
        c5:getColor8().a
    )
    if not is_rgb then
        return lum
    end
    local bg_r = median5(c1:getR(), c2:getR(), c3:getR(), c4:getR(), c5:getR())
    local bg_g = median5(c1:getG(), c2:getG(), c3:getG(), c4:getG(), c5:getG())
    local bg_b = median5(c1:getB(), c2:getB(), c3:getB(), c4:getB(), c5:getB())
    return lum, bg_r, bg_g, bg_b
end

--- Clamp a box to [0, bb_w - 1] x [0, bb_h - 1], optionally expanding right edge by +1px.
local function clampBox(box, bb_w, bb_h, expand_right)
    if type(box) ~= "table" then return nil end
    local bx, by, bw, bh = box.x, box.y, box.w, box.h
    if not bx or not by or not bw or not bh then return nil end
    if bw <= 0 or bh <= 0 then return nil end

    local x0 = floor(bx)
    local y0 = floor(by)
    local x1 = ceil(bx + bw) - 1
    local y1 = ceil(by + bh) - 1

    if expand_right then
        x1 = x1 + 1
    end

    if x0 < 0 then x0 = 0 end
    if y0 < 0 then y0 = 0 end
    if x1 >= bb_w then x1 = bb_w - 1 end
    if y1 >= bb_h then y1 = bb_h - 1 end

    if x0 > x1 or y0 > y1 then return nil end
    return x0, y0, x1, y1
end

--- Fast TYPE_BB8 embolden path using direct uint8_t* access and precomputed LUTs.
local function emboldenBB8(bb, boxes, strength, bb_w, bb_h, opts)
    if bb.data == nil then return end
    local data = ffi.cast(uint8pt, bb.data)
    local rot = bb:getRotation()
    local pw = tonumber(bb.w)
    local ph = tonumber(bb.h)
    local stride = tonumber(bb.stride)

    local bg = detectBackgroundBB8(data, rot, pw, ph, stride, bb_w, bb_h)
    local luts = getEmboldenLUTs(strength, bg, opts)
    local self_lut = luts.self_lut
    local shift_lut = luts.shift_lut
    local is_dark = luts.is_dark

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, true)
        if x0 then
            local box_w = x1 - x0 + 1
            local box_h = y1 - y0 + 1
            local row_base, step_x, step_y = getBB8Traversal(rot, pw, ph, stride, x1, y0)

            if not is_dark then
                -- Light / sepia mode: combine via min (darker wins) with left-pixel carry
                for _ = 1, box_h do
                    local idx = row_base
                    local cur = data[idx]
                    for _ = box_w - 1, 1, -1 do
                        local lidx = idx - step_x
                        local left = data[lidx]
                        if cur ~= bg or left ~= bg then
                            local s = self_lut[cur]
                            local sh = shift_lut[left]
                            local nv = sh < s and sh or s
                            if nv ~= cur then
                                data[idx] = nv
                            end
                        end
                        idx = lidx
                        cur = left
                    end
                    -- Leftmost column x == x0: self-darkening only (no left neighbor in box)
                    if cur ~= bg then
                        local nv0 = self_lut[cur]
                        if nv0 ~= cur then
                            data[idx] = nv0
                        end
                    end
                    row_base = row_base + step_y
                end
            else
                -- Dark mode: combine via max (brighter wins) with left-pixel carry
                for _ = 1, box_h do
                    local idx = row_base
                    local cur = data[idx]
                    for _ = box_w - 1, 1, -1 do
                        local lidx = idx - step_x
                        local left = data[lidx]
                        if cur ~= bg or left ~= bg then
                            local s = self_lut[cur]
                            local sh = shift_lut[left]
                            local nv = sh > s and sh or s
                            if nv ~= cur then
                                data[idx] = nv
                            end
                        end
                        idx = lidx
                        cur = left
                    end
                    -- Leftmost column x == x0
                    if cur ~= bg then
                        local nv0 = self_lut[cur]
                        if nv0 ~= cur then
                            data[idx] = nv0
                        end
                    end
                    row_base = row_base + step_y
                end
            end
        end
    end
end

--- Generic fallback embolden path for BB4, BB8A, RGB16, RGB24, and RGB32 via getPixel/setPixel.
local function emboldenGeneric(bb, boxes, strength, bb_w, bb_h, opts)
    local is_rgb = bb:isRGB()
    local bb_type = bb:getType()

    if not is_rgb then
        -- Grayscale non-BB8 (BB4, BB8A): reuse 256-entry LUTs
        local bg = detectBackgroundGeneric(bb, bb_w, bb_h, false)
        local luts = getEmboldenLUTs(strength, bg, opts)
        local self_lut = luts.self_lut
        local shift_lut = luts.shift_lut
        local is_dark = luts.is_dark
        local has_alpha = (bb_type == TYPE_BB8A)

        for i = 1, #boxes do
            local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, true)
            if x0 then
                for y = y0, y1 do
                    for x = x1, x0, -1 do
                        local cur_c = bb:getPixel(x, y)
                        local cur = cur_c:getColor8().a
                        local nv = self_lut[cur]
                        if x > x0 then
                            local left = bb:getPixel(x - 1, y):getColor8().a
                            local sh = shift_lut[left]
                            if is_dark then
                                if sh > nv then nv = sh end
                            else
                                if sh < nv then nv = sh end
                            end
                        end
                        if nv ~= cur then
                            if has_alpha then
                                bb:setPixel(x, y, Color8A(nv, cur_c:getAlpha()))
                            else
                                bb:setPixel(x, y, Color8(nv))
                            end
                        end
                    end
                end
            end
        end
        return
    end

    -- RGB buffers (RGB16, RGB24, RGB32): preserve sepia/tinted backgrounds per-channel
    local bg_lum, bg_r, bg_g, bg_b = detectBackgroundGeneric(bb, bb_w, bb_h, true)
    local is_dark = bg_lum < 128
    local gain, shift = resolveEmboldenParams(strength, opts)
    local has_alpha = (bb_type == TYPE_BBRGB32)

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, true)
        if x0 then
            for y = y0, y1 do
                for x = x1, x0, -1 do
                    local cur_c = bb:getPixel(x, y)
                    local cr, cg, cb = cur_c:getR(), cur_c:getG(), cur_c:getB()
                    local clum = cur_c:getColor8().a

                    local nr, ng, nb = cr, cg, cb
                    local changed = false

                    if not is_dark then
                        -- Light / sepia mode
                        if bg_lum - clum >= NOISE_FLOOR then
                            nr = max(0, min(255, bg_r - floor((bg_r - cr) * gain + 0.5)))
                            ng = max(0, min(255, bg_g - floor((bg_g - cg) * gain + 0.5)))
                            nb = max(0, min(255, bg_b - floor((bg_b - cb) * gain + 0.5)))
                            changed = true
                        end
                        if x > x0 then
                            local left_c = bb:getPixel(x - 1, y)
                            local llum = left_c:getColor8().a
                            if bg_lum - llum >= NOISE_FLOOR then
                                local sr = max(0, min(255, bg_r - floor((bg_r - left_c:getR()) * shift + 0.5)))
                                local sg = max(0, min(255, bg_g - floor((bg_g - left_c:getG()) * shift + 0.5)))
                                local sb = max(0, min(255, bg_b - floor((bg_b - left_c:getB()) * shift + 0.5)))
                                if sr < nr then nr = sr; changed = true end
                                if sg < ng then ng = sg; changed = true end
                                if sb < nb then nb = sb; changed = true end
                            end
                        end
                    else
                        -- Dark mode
                        if clum - bg_lum >= NOISE_FLOOR then
                            nr = max(0, min(255, bg_r + floor((cr - bg_r) * gain + 0.5)))
                            ng = max(0, min(255, bg_g + floor((cg - bg_g) * gain + 0.5)))
                            nb = max(0, min(255, bg_b + floor((cb - bg_b) * gain + 0.5)))
                            changed = true
                        end
                        if x > x0 then
                            local left_c = bb:getPixel(x - 1, y)
                            local llum = left_c:getColor8().a
                            if llum - bg_lum >= NOISE_FLOOR then
                                local sr = max(0, min(255, bg_r + floor((left_c:getR() - bg_r) * shift + 0.5)))
                                local sg = max(0, min(255, bg_g + floor((left_c:getG() - bg_g) * shift + 0.5)))
                                local sb = max(0, min(255, bg_b + floor((left_c:getB() - bg_b) * shift + 0.5)))
                                if sr > nr then nr = sr; changed = true end
                                if sg > ng then ng = sg; changed = true end
                                if sb > nb then nb = sb; changed = true end
                            end
                        end
                    end

                    if changed and (nr ~= cr or ng ~= cg or nb ~= cb) then
                        if has_alpha then
                            bb:setPixel(x, y, ColorRGB32(nr, ng, nb, cur_c:getAlpha()))
                        else
                            bb:setPixel(x, y, ColorRGB24(nr, ng, nb))
                        end
                    end
                end
            end
        end
    end
end

--- Fast direct FFI RGB24/RGB32 embolden path across all 4 rotations.
-- Scans right-to-left carrying each pixel from the previous iteration's left neighbor
-- so every pixel is loaded once and pure-background pixels are skipped in one check.
local function emboldenRGBFast(bb, boxes, strength, bb_w, bb_h, opts, bpp)
    local data = ffi.cast(uint8pt, bb.data)
    local rot = bb:getRotation()
    local pw = tonumber(bb.w)
    local ph = tonumber(bb.h)
    local stride = tonumber(bb.stride)

    local bg_lum, bg_r, bg_g, bg_b = detectBackgroundRGBRaw(data, rot, pw, ph, stride, bpp, bb_w, bb_h)
    local raw_is_dark = bg_lum < 128
    local gain, shift = resolveEmboldenParams(strength, opts)

    if canUseRGB32WordPath(data, stride, bpp) then
        local data32 = ffi.cast(int32pt, data)
        local bg_rgb24 = bor(bg_r, lshift(bg_g, 8), lshift(bg_b, 16))
        for i = 1, #boxes do
            local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, true)
            if x0 then
                local box_w = x1 - x0 + 1
                local box_h = y1 - y0 + 1
                local row_base, step_x, step_y = getRGBTraversal(rot, pw, ph, stride, 4, x1, y0)
                local row_p = row_base / 4
                local pstep_x = step_x / 4
                local pstep_y = step_y / 4

                for _ = 1, box_h do
                    local pidx = row_p
                    local px = data32[pidx]
                    local cur_bg = (band(px, 0x00FFFFFF) == bg_rgb24)
                    local cr, cg, cb = bg_r, bg_g, bg_b
                    local cur_dist = 0
                    if not cur_bg then
                        cr = band(px, 0xFF)
                        cg = band(rshift(px, 8), 0xFF)
                        cb = band(rshift(px, 16), 0xFF)
                        local clum = rshift(4898 * cr + 9618 * cg + 1869 * cb, 14)
                        cur_dist = raw_is_dark and (clum - bg_lum) or (bg_lum - clum)
                    end

                    for _ = box_w - 1, 1, -1 do
                        local lpx = data32[pidx - pstep_x]
                        local left_bg = (band(lpx, 0x00FFFFFF) == bg_rgb24)
                        local lr, lg, lb = bg_r, bg_g, bg_b
                        local left_dist = 0
                        if not left_bg then
                            lr = band(lpx, 0xFF)
                            lg = band(rshift(lpx, 8), 0xFF)
                            lb = band(rshift(lpx, 16), 0xFF)
                            local llum = rshift(4898 * lr + 9618 * lg + 1869 * lb, 14)
                            left_dist = raw_is_dark and (llum - bg_lum) or (bg_lum - llum)
                        end

                        if cur_dist >= NOISE_FLOOR or left_dist >= NOISE_FLOOR then
                            local nr, ng, nb = cr, cg, cb
                            if not raw_is_dark then
                                if cur_dist >= NOISE_FLOOR then
                                    nr = bg_r - floor((bg_r - cr) * gain + 0.5)
                                    ng = bg_g - floor((bg_g - cg) * gain + 0.5)
                                    nb = bg_b - floor((bg_b - cb) * gain + 0.5)
                                    if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                                    if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                                    if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                                end
                                if left_dist >= NOISE_FLOOR then
                                    local sr = bg_r - floor((bg_r - lr) * shift + 0.5)
                                    local sg = bg_g - floor((bg_g - lg) * shift + 0.5)
                                    local sb = bg_b - floor((bg_b - lb) * shift + 0.5)
                                    if sr < 0 then sr = 0 elseif sr > 255 then sr = 255 end
                                    if sg < 0 then sg = 0 elseif sg > 255 then sg = 255 end
                                    if sb < 0 then sb = 0 elseif sb > 255 then sb = 255 end
                                    if sr < nr then nr = sr end
                                    if sg < ng then ng = sg end
                                    if sb < nb then nb = sb end
                                end
                            else
                                if cur_dist >= NOISE_FLOOR then
                                    nr = bg_r + floor((cr - bg_r) * gain + 0.5)
                                    ng = bg_g + floor((cg - bg_g) * gain + 0.5)
                                    nb = bg_b + floor((cb - bg_b) * gain + 0.5)
                                    if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                                    if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                                    if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                                end
                                if left_dist >= NOISE_FLOOR then
                                    local sr = bg_r + floor((lr - bg_r) * shift + 0.5)
                                    local sg = bg_g + floor((lg - bg_g) * shift + 0.5)
                                    local sb = bg_b + floor((lb - bg_b) * shift + 0.5)
                                    if sr < 0 then sr = 0 elseif sr > 255 then sr = 255 end
                                    if sg < 0 then sg = 0 elseif sg > 255 then sg = 255 end
                                    if sb < 0 then sb = 0 elseif sb > 255 then sb = 255 end
                                    if sr > nr then nr = sr end
                                    if sg > ng then ng = sg end
                                    if sb > nb then nb = sb end
                                end
                            end
                            if nr ~= cr or ng ~= cg or nb ~= cb then
                                data32[pidx] = bor(band(px, 0xFF000000), nr, lshift(ng, 8), lshift(nb, 16))
                            end
                        end

                        pidx = pidx - pstep_x
                        px = lpx
                        cr, cg, cb = lr, lg, lb
                        cur_dist = left_dist
                    end

                    -- Leftmost column x == x0: self-gain only
                    if cur_dist >= NOISE_FLOOR then
                        local nr, ng, nb
                        if not raw_is_dark then
                            nr = bg_r - floor((bg_r - cr) * gain + 0.5)
                            ng = bg_g - floor((bg_g - cg) * gain + 0.5)
                            nb = bg_b - floor((bg_b - cb) * gain + 0.5)
                        else
                            nr = bg_r + floor((cr - bg_r) * gain + 0.5)
                            ng = bg_g + floor((cg - bg_g) * gain + 0.5)
                            nb = bg_b + floor((cb - bg_b) * gain + 0.5)
                        end
                        if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                        if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                        if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                        if nr ~= cr or ng ~= cg or nb ~= cb then
                            data32[pidx] = bor(band(px, 0xFF000000), nr, lshift(ng, 8), lshift(nb, 16))
                        end
                    end

                    row_p = row_p + pstep_y
                end
            end
        end
        return
    end

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, true)
        if x0 then
            local box_w = x1 - x0 + 1
            local box_h = y1 - y0 + 1
            local row_base, step_x, step_y = getRGBTraversal(rot, pw, ph, stride, bpp, x1, y0)

            for _ = 1, box_h do
                local idx = row_base
                local cr, cg, cb = data[idx], data[idx + 1], data[idx + 2]
                local cur_dist = 0
                if cr ~= bg_r or cg ~= bg_g or cb ~= bg_b then
                    local clum = rshift(4898 * cr + 9618 * cg + 1869 * cb, 14)
                    cur_dist = raw_is_dark and (clum - bg_lum) or (bg_lum - clum)
                end

                for _ = box_w - 1, 1, -1 do
                    local lidx = idx - step_x
                    local lr, lg, lb = data[lidx], data[lidx + 1], data[lidx + 2]
                    local left_dist = 0
                    if lr ~= bg_r or lg ~= bg_g or lb ~= bg_b then
                        local llum = rshift(4898 * lr + 9618 * lg + 1869 * lb, 14)
                        left_dist = raw_is_dark and (llum - bg_lum) or (bg_lum - llum)
                    end

                    if cur_dist >= NOISE_FLOOR or left_dist >= NOISE_FLOOR then
                        local nr, ng, nb = cr, cg, cb
                        if not raw_is_dark then
                            if cur_dist >= NOISE_FLOOR then
                                nr = bg_r - floor((bg_r - cr) * gain + 0.5)
                                ng = bg_g - floor((bg_g - cg) * gain + 0.5)
                                nb = bg_b - floor((bg_b - cb) * gain + 0.5)
                                if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                                if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                                if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                            end
                            if left_dist >= NOISE_FLOOR then
                                local sr = bg_r - floor((bg_r - lr) * shift + 0.5)
                                local sg = bg_g - floor((bg_g - lg) * shift + 0.5)
                                local sb = bg_b - floor((bg_b - lb) * shift + 0.5)
                                if sr < 0 then sr = 0 elseif sr > 255 then sr = 255 end
                                if sg < 0 then sg = 0 elseif sg > 255 then sg = 255 end
                                if sb < 0 then sb = 0 elseif sb > 255 then sb = 255 end
                                if sr < nr then nr = sr end
                                if sg < ng then ng = sg end
                                if sb < nb then nb = sb end
                            end
                        else
                            if cur_dist >= NOISE_FLOOR then
                                nr = bg_r + floor((cr - bg_r) * gain + 0.5)
                                ng = bg_g + floor((cg - bg_g) * gain + 0.5)
                                nb = bg_b + floor((cb - bg_b) * gain + 0.5)
                                if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                                if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                                if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                            end
                            if left_dist >= NOISE_FLOOR then
                                local sr = bg_r + floor((lr - bg_r) * shift + 0.5)
                                local sg = bg_g + floor((lg - bg_g) * shift + 0.5)
                                local sb = bg_b + floor((lb - bg_b) * shift + 0.5)
                                if sr < 0 then sr = 0 elseif sr > 255 then sr = 255 end
                                if sg < 0 then sg = 0 elseif sg > 255 then sg = 255 end
                                if sb < 0 then sb = 0 elseif sb > 255 then sb = 255 end
                                if sr > nr then nr = sr end
                                if sg > ng then ng = sg end
                                if sb > nb then nb = sb end
                            end
                        end
                        if nr ~= cr or ng ~= cg or nb ~= cb then
                            data[idx] = nr
                            data[idx + 1] = ng
                            data[idx + 2] = nb
                        end
                    end

                    idx = lidx
                    cr, cg, cb = lr, lg, lb
                    cur_dist = left_dist
                end

                -- Leftmost column x == x0
                if cur_dist >= NOISE_FLOOR then
                    local nr, ng, nb
                    if not raw_is_dark then
                        nr = bg_r - floor((bg_r - cr) * gain + 0.5)
                        ng = bg_g - floor((bg_g - cg) * gain + 0.5)
                        nb = bg_b - floor((bg_b - cb) * gain + 0.5)
                    else
                        nr = bg_r + floor((cr - bg_r) * gain + 0.5)
                        ng = bg_g + floor((cg - bg_g) * gain + 0.5)
                        nb = bg_b + floor((cb - bg_b) * gain + 0.5)
                    end
                    if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                    if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                    if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                    if nr ~= cr or ng ~= cg or nb ~= cb then
                        data[idx] = nr
                        data[idx + 1] = ng
                        data[idx + 2] = nb
                    end
                end

                row_base = row_base + step_y
            end
        end
    end
end

local function renderEmbolden(bb, boxes, strength, bb_w, bb_h, opts)
    if bb:getType() == TYPE_BB8 then
        emboldenBB8(bb, boxes, strength, bb_w, bb_h, opts)
    else
        local bpp = getFastRGBBpp(bb)
        if bpp then
            emboldenRGBFast(bb, boxes, strength, bb_w, bb_h, opts, bpp)
        else
            emboldenGeneric(bb, boxes, strength, bb_w, bb_h, opts)
        end
    end
end

--- Fast direct FFI RGB24/RGB32 text color tinting across all 4 rotations.
-- Operates directly on raw physical memory:
--   - Normal (getInverse() == 0): raw == visible.
--   - Android night mode (getInverse() == 1 and canUseCbb()): raw is light and inverted
--     at blit time by invertblitFrom, so visible_is_dark = not raw_is_dark and target RGB
--     is pre-inverted (255 - c) in raw memory.
--   - Non-Android SW-invert RGB night mode (getInverse() == 1 and not canUseCbb()): raw is
--     already dark and displayed directly, so visible_is_dark = raw_is_dark with no inversion.
local function tintRGBFast(bb, boxes, strength, bb_w, bb_h, opts, bpp)
    local data = ffi.cast(uint8pt, bb.data)
    local rot = bb:getRotation()
    local pw = tonumber(bb.w)
    local ph = tonumber(bb.h)
    local stride = tonumber(bb.stride)

    local bg_lum, bg_r, bg_g, bg_b = detectBackgroundRGBRaw(data, rot, pw, ph, stride, bpp, bb_w, bb_h)
    local raw_is_dark = bg_lum < 128
    local max_ink = raw_is_dark and max(255 - bg_lum, 1) or max(bg_lum, 1)
    local inv_max_ink = 1.0 / max_ink

    local hw_inv = isHWInverted(bb, opts)
    local visible_is_dark = hw_inv and (not raw_is_dark) or raw_is_dark

    local preset = resolveColorPreset(opts)
    local rgb = visible_is_dark and preset.dark or preset.light
    local tr, tg, tb = rgb[1], rgb[2], rgb[3]
    if hw_inv then
        tr, tg, tb = 255 - tr, 255 - tg, 255 - tb
    end
    local tint_mix = resolveTintMix(strength, opts)

    local dr_bg = tr - bg_r
    local dg_bg = tg - bg_g
    local db_bg = tb - bg_b

    if canUseRGB32WordPath(data, stride, bpp) then
        local data32 = ffi.cast(int32pt, data)
        local bg_rgb24 = bor(bg_r, lshift(bg_g, 8), lshift(bg_b, 16))
        for i = 1, #boxes do
            local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
            if x0 then
                local box_w = x1 - x0 + 1
                local box_h = y1 - y0 + 1
                local row_base, step_x, step_y = getRGBTraversal(rot, pw, ph, stride, 4, x0, y0)
                local row_p = row_base / 4
                local pstep_x = step_x / 4
                local pstep_y = step_y / 4
                for _ = 1, box_h do
                    local pidx = row_p
                    for _ = 1, box_w do
                        local px = data32[pidx]
                        if band(px, 0x00FFFFFF) ~= bg_rgb24 then
                            local cr = band(px, 0xFF)
                            local cg = band(rshift(px, 8), 0xFF)
                            local cb = band(rshift(px, 16), 0xFF)
                            local clum = rshift(4898 * cr + 9618 * cg + 1869 * cb, 14)
                            local ink_dist = raw_is_dark and (clum - bg_lum) or (bg_lum - clum)
                            if ink_dist >= NOISE_FLOOR then
                                local alpha = ink_dist * inv_max_ink
                                if alpha > 1.0 then alpha = 1.0 end

                                local ir = bg_r + dr_bg * alpha
                                local ig = bg_g + dg_bg * alpha
                                local ib = bg_b + db_bg * alpha

                                local nr = floor(cr + (ir - cr) * tint_mix + 0.5)
                                local ng = floor(cg + (ig - cg) * tint_mix + 0.5)
                                local nb = floor(cb + (ib - cb) * tint_mix + 0.5)
                                if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                                if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                                if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end

                                if nr ~= cr or ng ~= cg or nb ~= cb then
                                    data32[pidx] = bor(band(px, 0xFF000000), nr, lshift(ng, 8), lshift(nb, 16))
                                end
                            end
                        end
                        pidx = pidx + pstep_x
                    end
                    row_p = row_p + pstep_y
                end
            end
        end
        return
    end

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
        if x0 then
            local box_w = x1 - x0 + 1
            local box_h = y1 - y0 + 1
            local row_base, step_x, step_y = getRGBTraversal(rot, pw, ph, stride, bpp, x0, y0)
            for _ = 1, box_h do
                local idx = row_base
                for _ = 1, box_w do
                    local cr = data[idx]
                    local cg = data[idx + 1]
                    local cb = data[idx + 2]
                    if cr ~= bg_r or cg ~= bg_g or cb ~= bg_b then
                        local clum = rshift(4898 * cr + 9618 * cg + 1869 * cb, 14)
                        local ink_dist = raw_is_dark and (clum - bg_lum) or (bg_lum - clum)
                        if ink_dist >= NOISE_FLOOR then
                            local alpha = ink_dist * inv_max_ink
                            if alpha > 1.0 then alpha = 1.0 end

                            local ir = bg_r + dr_bg * alpha
                            local ig = bg_g + dg_bg * alpha
                            local ib = bg_b + db_bg * alpha

                            local nr = floor(cr + (ir - cr) * tint_mix + 0.5)
                            local ng = floor(cg + (ig - cg) * tint_mix + 0.5)
                            local nb = floor(cb + (ib - cb) * tint_mix + 0.5)
                            if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                            if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                            if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end

                            if nr ~= cr or ng ~= cg or nb ~= cb then
                                data[idx] = nr
                                data[idx + 1] = ng
                                data[idx + 2] = nb
                            end
                        end
                    end
                    idx = idx + step_x
                end
                row_base = row_base + step_y
            end
        end
    end
end

--- Render RGB text color tinting, preserving anti-aliasing against the detected background.
-- Falls back to embolden on non-RGB buffers.
local function renderTint(bb, boxes, strength, bb_w, bb_h, opts)
    if not bb:isRGB() then
        renderEmbolden(bb, boxes, strength, bb_w, bb_h, opts)
        return
    end

    local bpp = getFastRGBBpp(bb)
    if bpp then
        tintRGBFast(bb, boxes, strength, bb_w, bb_h, opts, bpp)
        return
    end

    local bg_lum, bg_r, bg_g, bg_b = detectBackgroundGeneric(bb, bb_w, bb_h, true)
    local is_dark = bg_lum < 128
    local max_ink = is_dark and max(255 - bg_lum, 1) or max(bg_lum, 1)
    local inv_max_ink = 1.0 / max_ink

    -- On non-Android SW-invert RGB devices (getInverse() == 1, canUseCbb() == false),
    -- getPixel/setPixel invert relative to raw display memory, so flip visible-dark
    -- selection and pre-invert the target RGB in getPixel/setPixel space.
    local sw_inv = (bb:getInverse() == 1 and not bb:canUseCbb())
    local hw_night = (opts ~= nil and opts.hw_night_mode == true)
    local inv_target = sw_inv or hw_night
    local visible_is_dark = inv_target and (not is_dark) or is_dark

    local preset = resolveColorPreset(opts)
    local rgb = visible_is_dark and preset.dark or preset.light
    local tr, tg, tb = rgb[1], rgb[2], rgb[3]
    if inv_target then
        tr, tg, tb = 255 - tr, 255 - tg, 255 - tb
    end
    local tint_mix = resolveTintMix(strength, opts)
    local has_alpha = (bb:getType() == TYPE_BBRGB32)

    local dr_bg = tr - bg_r
    local dg_bg = tg - bg_g
    local db_bg = tb - bg_b

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
        if x0 then
            for y = y0, y1 do
                for x = x0, x1 do
                    local cur_c = bb:getPixel(x, y)
                    local clum = cur_c:getColor8().a
                    local ink_dist = is_dark and (clum - bg_lum) or (bg_lum - clum)
                    if ink_dist >= NOISE_FLOOR then
                        local alpha = ink_dist * inv_max_ink
                        if alpha > 1.0 then alpha = 1.0 end

                        local cr, cg, cb = cur_c:getR(), cur_c:getG(), cur_c:getB()
                        local ir = bg_r + dr_bg * alpha
                        local ig = bg_g + dg_bg * alpha
                        local ib = bg_b + db_bg * alpha

                        local nr = max(0, min(255, floor(cr + (ir - cr) * tint_mix + 0.5)))
                        local ng = max(0, min(255, floor(cg + (ig - cg) * tint_mix + 0.5)))
                        local nb = max(0, min(255, floor(cb + (ib - cb) * tint_mix + 0.5)))

                        if nr ~= cr or ng ~= cg or nb ~= cb then
                            if has_alpha then
                                bb:setPixel(x, y, ColorRGB32(nr, ng, nb, cur_c:getAlpha()))
                            else
                                bb:setPixel(x, y, ColorRGB24(nr, ng, nb))
                            end
                        end
                    end
                end
            end
        end
    end
end

--- Fast direct FFI RGB24/RGB32 combined tint and embolden across all 4 rotations.
-- Scans right-to-left carrying each pixel from the previous iteration's left neighbor
-- so every pixel is loaded and luminance-evaluated once.
local function tintEmboldenRGBFast(bb, boxes, strength, bb_w, bb_h, opts, bpp)
    local data = ffi.cast(uint8pt, bb.data)
    local rot = bb:getRotation()
    local pw = tonumber(bb.w)
    local ph = tonumber(bb.h)
    local stride = tonumber(bb.stride)

    local bg_lum, bg_r, bg_g, bg_b = detectBackgroundRGBRaw(data, rot, pw, ph, stride, bpp, bb_w, bb_h)
    local raw_is_dark = bg_lum < 128
    local max_ink = raw_is_dark and max(255 - bg_lum, 1) or max(bg_lum, 1)
    local inv_max_ink = 1.0 / max_ink

    local hw_inv = isHWInverted(bb, opts)
    local visible_is_dark = hw_inv and (not raw_is_dark) or raw_is_dark

    local gain, shift = resolveEmboldenParams(strength, opts)
    local tint_mix = resolveTintMix(strength, opts)
    local preset = resolveColorPreset(opts)
    local rgb = visible_is_dark and preset.dark or preset.light
    local pr, pg, pb = rgb[1], rgb[2], rgb[3]
    if hw_inv then
        pr, pg, pb = 255 - pr, 255 - pg, 255 - pb
    end

    -- Effective full-ink target blends raw neutral ink (0 or 255) toward preset by tint_mix
    local neutral = raw_is_dark and 255 or 0
    local target_r = neutral + (pr - neutral) * tint_mix
    local target_g = neutral + (pg - neutral) * tint_mix
    local target_b = neutral + (pb - neutral) * tint_mix

    local dr_bg = target_r - bg_r
    local dg_bg = target_g - bg_g
    local db_bg = target_b - bg_b

    if canUseRGB32WordPath(data, stride, bpp) then
        local data32 = ffi.cast(int32pt, data)
        local bg_rgb24 = bor(bg_r, lshift(bg_g, 8), lshift(bg_b, 16))
        for i = 1, #boxes do
            local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, true)
            if x0 then
                local box_w = x1 - x0 + 1
                local box_h = y1 - y0 + 1
                local row_base, step_x, step_y = getRGBTraversal(rot, pw, ph, stride, 4, x1, y0)
                local row_p = row_base / 4
                local pstep_x = step_x / 4
                local pstep_y = step_y / 4

                for _ = 1, box_h do
                    local pidx = row_p
                    local px = data32[pidx]
                    local cur_dist = 0
                    if band(px, 0x00FFFFFF) ~= bg_rgb24 then
                        local clum = rshift(
                            4898 * band(px, 0xFF)
                                + 9618 * band(rshift(px, 8), 0xFF)
                                + 1869 * band(rshift(px, 16), 0xFF),
                            14
                        )
                        cur_dist = raw_is_dark and (clum - bg_lum) or (bg_lum - clum)
                    end

                    for _ = box_w - 1, 1, -1 do
                        local lpx = data32[pidx - pstep_x]
                        local left_dist = 0
                        if band(lpx, 0x00FFFFFF) ~= bg_rgb24 then
                            local llum = rshift(
                                4898 * band(lpx, 0xFF)
                                    + 9618 * band(rshift(lpx, 8), 0xFF)
                                    + 1869 * band(rshift(lpx, 16), 0xFF),
                                14
                            )
                            left_dist = raw_is_dark and (llum - bg_lum) or (bg_lum - llum)
                        end

                        local eff_dist = 0
                        if cur_dist >= NOISE_FLOOR then
                            eff_dist = cur_dist * gain
                        end
                        if left_dist >= NOISE_FLOOR then
                            local sh_dist = left_dist * shift
                            if sh_dist > eff_dist then
                                eff_dist = sh_dist
                            end
                        end

                        if eff_dist > 0 then
                            local alpha = eff_dist * inv_max_ink
                            if alpha > 1.0 then alpha = 1.0 end

                            local nr = floor(bg_r + dr_bg * alpha + 0.5)
                            local ng = floor(bg_g + dg_bg * alpha + 0.5)
                            local nb = floor(bg_b + db_bg * alpha + 0.5)
                            if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                            if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                            if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end

                            local new_rgb24 = bor(nr, lshift(ng, 8), lshift(nb, 16))
                            if new_rgb24 ~= band(px, 0x00FFFFFF) then
                                data32[pidx] = bor(band(px, 0xFF000000), new_rgb24)
                            end
                        end

                        pidx = pidx - pstep_x
                        px = lpx
                        cur_dist = left_dist
                    end

                    -- Leftmost column x == x0: self-gain only (no left neighbor in box)
                    if cur_dist >= NOISE_FLOOR then
                        local alpha = (cur_dist * gain) * inv_max_ink
                        if alpha > 1.0 then alpha = 1.0 end

                        local nr = floor(bg_r + dr_bg * alpha + 0.5)
                        local ng = floor(bg_g + dg_bg * alpha + 0.5)
                        local nb = floor(bg_b + db_bg * alpha + 0.5)
                        if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                        if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                        if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end

                        local new_rgb24 = bor(nr, lshift(ng, 8), lshift(nb, 16))
                        if new_rgb24 ~= band(px, 0x00FFFFFF) then
                            data32[pidx] = bor(band(px, 0xFF000000), new_rgb24)
                        end
                    end

                    row_p = row_p + pstep_y
                end
            end
        end
        return
    end

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, true)
        if x0 then
            local box_w = x1 - x0 + 1
            local box_h = y1 - y0 + 1
            local row_base, step_x, step_y = getRGBTraversal(rot, pw, ph, stride, bpp, x1, y0)

            for _ = 1, box_h do
                local idx = row_base
                local cr = data[idx]
                local cg = data[idx + 1]
                local cb = data[idx + 2]
                local cur_dist = 0
                if cr ~= bg_r or cg ~= bg_g or cb ~= bg_b then
                    local clum = rshift(4898 * cr + 9618 * cg + 1869 * cb, 14)
                    cur_dist = raw_is_dark and (clum - bg_lum) or (bg_lum - clum)
                end

                for _ = box_w - 1, 1, -1 do
                    local lidx = idx - step_x
                    local lr = data[lidx]
                    local lg = data[lidx + 1]
                    local lb = data[lidx + 2]
                    local left_dist = 0
                    if lr ~= bg_r or lg ~= bg_g or lb ~= bg_b then
                        local llum = rshift(4898 * lr + 9618 * lg + 1869 * lb, 14)
                        left_dist = raw_is_dark and (llum - bg_lum) or (bg_lum - llum)
                    end

                    local eff_dist = 0
                    if cur_dist >= NOISE_FLOOR then
                        eff_dist = cur_dist * gain
                    end
                    if left_dist >= NOISE_FLOOR then
                        local sh_dist = left_dist * shift
                        if sh_dist > eff_dist then
                            eff_dist = sh_dist
                        end
                    end

                    if eff_dist > 0 then
                        local alpha = eff_dist * inv_max_ink
                        if alpha > 1.0 then alpha = 1.0 end

                        local nr = floor(bg_r + dr_bg * alpha + 0.5)
                        local ng = floor(bg_g + dg_bg * alpha + 0.5)
                        local nb = floor(bg_b + db_bg * alpha + 0.5)
                        if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                        if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                        if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end

                        if nr ~= cr or ng ~= cg or nb ~= cb then
                            data[idx] = nr
                            data[idx + 1] = ng
                            data[idx + 2] = nb
                        end
                    end

                    idx = lidx
                    cr, cg, cb = lr, lg, lb
                    cur_dist = left_dist
                end

                -- Leftmost column x == x0: self-gain only
                if cur_dist >= NOISE_FLOOR then
                    local alpha = (cur_dist * gain) * inv_max_ink
                    if alpha > 1.0 then alpha = 1.0 end

                    local nr = floor(bg_r + dr_bg * alpha + 0.5)
                    local ng = floor(bg_g + dg_bg * alpha + 0.5)
                    local nb = floor(bg_b + db_bg * alpha + 0.5)
                    if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                    if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                    if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end

                    if nr ~= cr or ng ~= cg or nb ~= cb then
                        data[idx] = nr
                        data[idx + 1] = ng
                        data[idx + 2] = nb
                    end
                end

                row_base = row_base + step_y
            end
        end
    end
end

--- Render combined RGB text color tinting and emboldening in a single pass.
-- Falls back to embolden on non-RGB buffers.
local function renderTintEmbolden(bb, boxes, strength, bb_w, bb_h, opts)
    if not bb:isRGB() then
        renderEmbolden(bb, boxes, strength, bb_w, bb_h, opts)
        return
    end

    local bpp = getFastRGBBpp(bb)
    if bpp then
        tintEmboldenRGBFast(bb, boxes, strength, bb_w, bb_h, opts, bpp)
        return
    end

    local bg_lum, bg_r, bg_g, bg_b = detectBackgroundGeneric(bb, bb_w, bb_h, true)
    local is_dark = bg_lum < 128
    local max_ink = is_dark and max(255 - bg_lum, 1) or max(bg_lum, 1)
    local inv_max_ink = 1.0 / max_ink

    local sw_inv = (bb:getInverse() == 1 and not bb:canUseCbb())
    local hw_night = (opts ~= nil and opts.hw_night_mode == true)
    local inv_target = sw_inv or hw_night
    local visible_is_dark = inv_target and (not is_dark) or is_dark

    local gain, shift = resolveEmboldenParams(strength, opts)
    local tint_mix = resolveTintMix(strength, opts)
    local preset = resolveColorPreset(opts)
    local rgb = visible_is_dark and preset.dark or preset.light
    local pr, pg, pb = rgb[1], rgb[2], rgb[3]
    if inv_target then
        pr, pg, pb = 255 - pr, 255 - pg, 255 - pb
    end
    local has_alpha = (bb:getType() == TYPE_BBRGB32)

    -- Effective full-ink target blends neutral ink (0 or 255) toward preset by tint_mix
    local neutral = is_dark and 255 or 0
    local target_r = neutral + (pr - neutral) * tint_mix
    local target_g = neutral + (pg - neutral) * tint_mix
    local target_b = neutral + (pb - neutral) * tint_mix

    local dr_bg = target_r - bg_r
    local dg_bg = target_g - bg_g
    local db_bg = target_b - bg_b

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, true)
        if x0 then
            for y = y0, y1 do
                for x = x1, x0, -1 do
                    local cur_c = bb:getPixel(x, y)
                    local clum = cur_c:getColor8().a
                    local cur_dist = is_dark and (clum - bg_lum) or (bg_lum - clum)

                    local eff_dist = 0
                    if cur_dist >= NOISE_FLOOR then
                        eff_dist = cur_dist * gain
                    end
                    if x > x0 then
                        local left_c = bb:getPixel(x - 1, y)
                        local llum = left_c:getColor8().a
                        local left_dist = is_dark and (llum - bg_lum) or (bg_lum - llum)
                        if left_dist >= NOISE_FLOOR then
                            local sh_dist = left_dist * shift
                            if sh_dist > eff_dist then
                                eff_dist = sh_dist
                            end
                        end
                    end

                    if eff_dist > 0 then
                        local alpha = eff_dist * inv_max_ink
                        if alpha > 1.0 then alpha = 1.0 end

                        local cr, cg, cb = cur_c:getR(), cur_c:getG(), cur_c:getB()
                        local nr = max(0, min(255, floor(bg_r + dr_bg * alpha + 0.5)))
                        local ng = max(0, min(255, floor(bg_g + dg_bg * alpha + 0.5)))
                        local nb = max(0, min(255, floor(bg_b + db_bg * alpha + 0.5)))

                        if nr ~= cr or ng ~= cg or nb ~= cb then
                            if has_alpha then
                                bb:setPixel(x, y, ColorRGB32(nr, ng, nb, cur_c:getAlpha()))
                            else
                                bb:setPixel(x, y, ColorRGB24(nr, ng, nb))
                            end
                        end
                    end
                end
            end
        end
    end
end

--- Detect whether drawing operations (darkenRect/lightenRect/paintRect) see a dark background.
-- Handles Android night mode where canUseCbb() is true despite getInverse() == 1
-- (CBB operates directly on physical memory without inverting, unlike getPixel()).
local function detectEffectiveIsDark(bb, bb_w, bb_h)
    local bg_lum = detectBackgroundGeneric(bb, bb_w, bb_h, false)
    if bb:canUseCbb() and bb:getInverse() == 1 then
        bg_lum = 255 - bg_lum
    end
    return bg_lum < 128
end

--- Detect whether the visibly displayed background on screen is dark.
-- Distinct from detectEffectiveIsDark() when getInverse() == 1: on Android night mode
-- (canUseCbb() == true) the raw buffer is white and inverted at blit time, whereas on
-- non-Android SW-invert RGB devices (canUseCbb() == false) raw memory is black and
-- getPixel() returns white.
local function detectVisibleIsDark(bb, bb_w, bb_h)
    local bg_lum = detectBackgroundGeneric(bb, bb_w, bb_h, false)
    if bb:getInverse() == 1 and not bb:canUseCbb() then
        return bg_lum >= 128
    end
    return bg_lum < 128
end

--- Render subtle/medium/strong background shading over each box.
local function renderShade(bb, boxes, strength, bb_w, bb_h, opts)
    local is_rgb = bb:isRGB()

    if is_rgb and bb.blendRectRGB32 then
        local hw_night = (opts ~= nil and opts.hw_night_mode == true)
        local visible_is_dark = detectVisibleIsDark(bb, bb_w, bb_h)
        if hw_night then
            visible_is_dark = not visible_is_dark
        end
        local preset = resolveColorPreset(opts)
        local rgb = visible_is_dark and preset.dark or preset.light
        local r, g, b = rgb[1], rgb[2], rgb[3]
        if bb:getInverse() == 1 or hw_night then
            r, g, b = 255 - r, 255 - g, 255 - b
        end
        local alpha = resolveShadeAlpha(strength, opts, true)
        local shade_color = ColorRGB32(r, g, b, floor(alpha * 255 + 0.5))

        for i = 1, #boxes do
            local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
            if x0 then
                bb:blendRectRGB32(x0, y0, x1 - x0 + 1, y1 - y0 + 1, shade_color)
            end
        end
        return
    end

    local is_dark = detectEffectiveIsDark(bb, bb_w, bb_h)
    local alpha = resolveShadeAlpha(strength, opts, false)
    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
        if x0 then
            local w = x1 - x0 + 1
            local h = y1 - y0 + 1
            if is_dark then
                bb:lightenRect(x0, y0, w, h, alpha)
            else
                bb:darkenRect(x0, y0, w, h, alpha)
            end
        end
    end
end

--- Render subtle/medium/strong underline along the bottom of each box.
local function renderUnderline(bb, boxes, strength, bb_w, bb_h, opts)
    local params = resolveUnderlineParams(strength, opts)
    local thickness = params.thickness
    local use_rgb = bb:isRGB() and bb.paintRectRGB32 ~= nil
    local color
    if use_rgb then
        local hw_night = (opts ~= nil and opts.hw_night_mode == true)
        local visible_is_dark = detectVisibleIsDark(bb, bb_w, bb_h)
        if hw_night then
            visible_is_dark = not visible_is_dark
        end
        local preset = resolveColorPreset(opts)
        local rgb = visible_is_dark and preset.dark or preset.light
        local r, g, b = rgb[1], rgb[2], rgb[3]
        if bb:getInverse() == 1 or hw_night then
            r, g, b = 255 - r, 255 - g, 255 - b
        end
        color = ColorRGB32(r, g, b, 0xFF)
    else
        local is_dark = detectEffectiveIsDark(bb, bb_w, bb_h)
        color = is_dark and params.dark_color or params.light_color
    end

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
        if x0 then
            local w = x1 - x0 + 1
            local uy = y1 - thickness + 1
            if uy < y0 then uy = y0 end
            if uy < 0 then uy = 0 end
            local uh = min(thickness, bb_h - uy)
            if uh > 0 then
                if use_rgb then
                    bb:paintRectRGB32(x0, uy, w, uh, color)
                else
                    bb:paintRect(x0, uy, w, uh, color)
                end
            end
        end
    end
end

--- Resolve the content region [cx0..cx1] x [cy0..cy1] for dim_narration.
local function resolveContentRect(opts, boxes, bb_w, bb_h)
    local rect = opts and opts.content_rect
    if rect then
        return clampBox(rect, bb_w, bb_h, false)
    end

    -- Safe default margins avoiding typical header/footer and screen edges
    local cx0 = floor(bb_w * 0.04)
    local cx1 = bb_w - 1 - floor(bb_w * 0.04)
    local cy0 = floor(bb_h * 0.05)
    local cy1 = bb_h - 1 - floor(bb_h * 0.06)

    -- Ensure all dialogue boxes fit inside the inferred content region
    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
        if x0 then
            if x0 < cx0 then cx0 = x0 end
            if y0 < cy0 then cy0 = y0 end
            if x1 > cx1 then cx1 = x1 end
            if y1 > cy1 then cy1 = y1 end
        end
    end

    if cx0 < 0 then cx0 = 0 end
    if cy0 < 0 then cy0 = 0 end
    if cx1 >= bb_w then cx1 = bb_w - 1 end
    if cy1 >= bb_h then cy1 = bb_h - 1 end
    if cx0 > cx1 or cy0 > cy1 then return nil end
    return cx0, cy0, cx1, cy1
end

--- Collect clamped protected rectangles (dialogue boxes + opts.protect_boxes)
-- that intersect the content region [cx0..cx1] x [cy0..cy1].
local function collectProtectedBoxes(boxes, protect_boxes, cx0, cy0, cx1, cy1, bb_w, bb_h)
    local px0, py0, px1, py1 = {}, {}, {}, {}
    local count = 0
    local min_y = cy1 + 1
    local max_y = cy0 - 1

    local function appendList(list)
        if type(list) ~= "table" then return end
        for i = 1, #list do
            local x0, y0, x1, y1 = clampBox(list[i], bb_w, bb_h, false)
            if x0 then
                if x0 < cx0 then x0 = cx0 end
                if y0 < cy0 then y0 = cy0 end
                if x1 > cx1 then x1 = cx1 end
                if y1 > cy1 then y1 = cy1 end
                if x0 <= x1 and y0 <= y1 then
                    count = count + 1
                    px0[count] = x0
                    py0[count] = y0
                    px1[count] = x1
                    py1[count] = y1
                    if y0 < min_y then min_y = y0 end
                    if y1 > max_y then max_y = y1 end
                end
            end
        end
    end

    appendList(boxes)
    appendList(protect_boxes)
    return count, px0, py0, px1, py1, min_y, max_y
end

--- Populate sorted protected X-intervals on scanline y into scratch arrays seg_x0, seg_x1.
local function collectRowIntervals(y, p_count, px0, py0, px1, py1, seg_x0, seg_x1)
    local n = 0
    for i = 1, p_count do
        if py0[i] <= y and y <= py1[i] then
            local sx0 = px0[i]
            local sx1 = px1[i]
            -- Insertion sort by sx0 (typically 1-4 intervals per text line)
            local j = n
            while j >= 1 and seg_x0[j] > sx0 do
                seg_x0[j + 1] = seg_x0[j]
                seg_x1[j + 1] = seg_x1[j]
                j = j - 1
            end
            seg_x0[j + 1] = sx0
            seg_x1[j + 1] = sx1
            n = n + 1
        end
    end
    return n
end

--- Dim a contiguous forward byte span [start_idx .. start_idx + len - 1] in TYPE_BB8.
-- Advances byte-by-byte until 4-byte aligned (safe on strict-alignment ARMv7), then skips
-- 4 pure-background pixels per signed int32_t load (avoiding uint32->double on 32-bit ARM)
-- before handling any trailing <4 bytes.
local function dimBB8ContiguousSpan(data, base_align, start_idx, len, bg, bg_i32, dim_lut)
    local idx = start_idx
    local rem = len

    while rem > 0 and band(base_align + idx, 3) ~= 0 do
        local cur = data[idx]
        if cur ~= bg then
            local nv = dim_lut[cur]
            if nv ~= cur then
                data[idx] = nv
            end
        end
        idx = idx + 1
        rem = rem - 1
    end

    local words = rshift(rem, 2)
    if words > 0 then
        local p32 = ffi.cast(int32pt, data + idx)
        if IS_LE then
            for w = 0, words - 1 do
                local w32 = p32[w]
                if w32 ~= bg_i32 then
                    local b = idx + lshift(w, 2)
                    local c0 = band(w32, 0xFF)
                    if c0 ~= bg then
                        local nv = dim_lut[c0]
                        if nv ~= c0 then data[b] = nv end
                    end
                    local c1 = band(rshift(w32, 8), 0xFF)
                    if c1 ~= bg then
                        local nv = dim_lut[c1]
                        if nv ~= c1 then data[b + 1] = nv end
                    end
                    local c2 = band(rshift(w32, 16), 0xFF)
                    if c2 ~= bg then
                        local nv = dim_lut[c2]
                        if nv ~= c2 then data[b + 2] = nv end
                    end
                    local c3 = band(rshift(w32, 24), 0xFF)
                    if c3 ~= bg then
                        local nv = dim_lut[c3]
                        if nv ~= c3 then data[b + 3] = nv end
                    end
                end
            end
        else
            for w = 0, words - 1 do
                if p32[w] ~= bg_i32 then
                    local b = idx + lshift(w, 2)
                    local c0 = data[b]
                    if c0 ~= bg then
                        local nv = dim_lut[c0]
                        if nv ~= c0 then data[b] = nv end
                    end
                    local c1 = data[b + 1]
                    if c1 ~= bg then
                        local nv = dim_lut[c1]
                        if nv ~= c1 then data[b + 1] = nv end
                    end
                    local c2 = data[b + 2]
                    if c2 ~= bg then
                        local nv = dim_lut[c2]
                        if nv ~= c2 then data[b + 2] = nv end
                    end
                    local c3 = data[b + 3]
                    if c3 ~= bg then
                        local nv = dim_lut[c3]
                        if nv ~= c3 then data[b + 3] = nv end
                    end
                end
            end
        end
        local done = lshift(words, 2)
        idx = idx + done
        rem = rem - done
    end

    while rem > 0 do
        local cur = data[idx]
        if cur ~= bg then
            local nv = dim_lut[cur]
            if nv ~= cur then
                data[idx] = nv
            end
        end
        idx = idx + 1
        rem = rem - 1
    end
end

--- Dim a strided (rot 1 / rot 3) byte span in TYPE_BB8 with explicit background early-skip.
local function dimBB8StridedSpan(data, start_idx, step_x, len, bg, dim_lut)
    local idx = start_idx
    for _ = 1, len do
        local cur = data[idx]
        if cur ~= bg then
            local nv = dim_lut[cur]
            if nv ~= cur then
                data[idx] = nv
            end
        end
        idx = idx + step_x
    end
end

local function dimBB8RowSpan(data, base_align, row_base, cx0, step_x, contiguous, x_start, x_end, bg, bg_i32, dim_lut)
    local len = x_end - x_start + 1
    local idx = row_base + (x_start - cx0) * step_x
    if contiguous then
        if step_x == -1 then
            idx = idx - len + 1
        end
        dimBB8ContiguousSpan(data, base_align, idx, len, bg, bg_i32, dim_lut)
    else
        dimBB8StridedSpan(data, idx, step_x, len, bg, dim_lut)
    end
end

--- Fast TYPE_BB8 dim_narration path with all 4 rotations, 4-byte int32_t background skip,
-- and scanline interval skipping.
local function dimNarrationBB8(bb, boxes, strength, bb_w, bb_h, opts, cx0, cy0, cx1, cy1)
    if bb.data == nil then return end
    local data = ffi.cast(uint8pt, bb.data)
    local rot = bb:getRotation()
    local pw = tonumber(bb.w)
    local ph = tonumber(bb.h)
    local stride = tonumber(bb.stride)

    local bg = detectBackgroundBB8(data, rot, pw, ph, stride, bb_w, bb_h)
    local dim_lut = getDimLUT(strength, bg, opts)

    local p_count, px0, py0, px1, py1, min_py, max_py = collectProtectedBoxes(
        boxes, opts and opts.protect_boxes, cx0, cy0, cx1, cy1, bb_w, bb_h
    )

    local row_base, step_x, step_y = getBB8Traversal(rot, pw, ph, stride, cx0, cy0)
    local base_align = getPtrAlign4(data)
    -- Signed 32-bit packed bg matching int32_t* reads in LuaJIT without double conversion
    local bg_i32 = tobit(bg * 0x01010101)
    local contiguous = (step_x == 1 or step_x == -1)
    local seg_x0, seg_x1 = {}, {}

    for y = cy0, cy1 do
        local seg_n = 0
        if y >= min_py and y <= max_py then
            seg_n = collectRowIntervals(y, p_count, px0, py0, px1, py1, seg_x0, seg_x1)
        end

        if seg_n == 0 then
            dimBB8RowSpan(data, base_align, row_base, cx0, step_x, contiguous, cx0, cx1, bg, bg_i32, dim_lut)
        else
            local cursor = cx0
            for k = 1, seg_n do
                local sx0 = seg_x0[k]
                local sx1 = seg_x1[k]
                if sx0 > cursor then
                    dimBB8RowSpan(data, base_align, row_base, cx0, step_x, contiguous, cursor, sx0 - 1, bg, bg_i32, dim_lut)
                end
                if sx1 + 1 > cursor then
                    cursor = sx1 + 1
                end
            end
            if cursor <= cx1 then
                dimBB8RowSpan(data, base_align, row_base, cx0, step_x, contiguous, cursor, cx1, bg, bg_i32, dim_lut)
            end
        end

        row_base = row_base + step_y
    end
end

local function dimRGB32RowSpan(data32, row_p, cx0, pstep_x, x_start, x_end, bg_rgb24, bg_lum, bg_r, bg_g, bg_b, raw_is_dark, keep)
    local pidx = row_p + (x_start - cx0) * pstep_x
    for _ = x_start, x_end do
        local px = data32[pidx]
        if band(px, 0x00FFFFFF) ~= bg_rgb24 then
            local cr = band(px, 0xFF)
            local cg = band(rshift(px, 8), 0xFF)
            local cb = band(rshift(px, 16), 0xFF)
            local clum = rshift(4898 * cr + 9618 * cg + 1869 * cb, 14)
            local d = raw_is_dark and (clum - bg_lum) or (bg_lum - clum)
            if d >= NOISE_FLOOR then
                local nr = bg_r + floor((cr - bg_r) * keep + 0.5)
                local ng = bg_g + floor((cg - bg_g) * keep + 0.5)
                local nb = bg_b + floor((cb - bg_b) * keep + 0.5)
                if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                if nr ~= cr or ng ~= cg or nb ~= cb then
                    data32[pidx] = bor(band(px, 0xFF000000), nr, lshift(ng, 8), lshift(nb, 16))
                end
            end
        end
        pidx = pidx + pstep_x
    end
end

local function dimRGBByteRowSpan(data, row_base, cx0, step_x, x_start, x_end, bg_lum, bg_r, bg_g, bg_b, raw_is_dark, keep)
    local idx = row_base + (x_start - cx0) * step_x
    for _ = x_start, x_end do
        local cr = data[idx]
        local cg = data[idx + 1]
        local cb = data[idx + 2]
        if cr ~= bg_r or cg ~= bg_g or cb ~= bg_b then
            local clum = rshift(4898 * cr + 9618 * cg + 1869 * cb, 14)
            local d = raw_is_dark and (clum - bg_lum) or (bg_lum - clum)
            if d >= NOISE_FLOOR then
                local nr = bg_r + floor((cr - bg_r) * keep + 0.5)
                local ng = bg_g + floor((cg - bg_g) * keep + 0.5)
                local nb = bg_b + floor((cb - bg_b) * keep + 0.5)
                if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                if nr ~= cr or ng ~= cg or nb ~= cb then
                    data[idx] = nr
                    data[idx + 1] = ng
                    data[idx + 2] = nb
                end
            end
        end
        idx = idx + step_x
    end
end

--- Fast direct FFI RGB24/RGB32 dim_narration path across all 4 rotations.
-- Linear interpolation bg + (c - bg) * keep commutes with 255 - x, so raw physical
-- memory dimming produces identical visible results in normal, Android night mode,
-- and SW-invert RGB night mode.
local function dimNarrationRGBFast(bb, boxes, strength, bb_w, bb_h, opts, cx0, cy0, cx1, cy1, bpp)
    local data = ffi.cast(uint8pt, bb.data)
    local rot = bb:getRotation()
    local pw = tonumber(bb.w)
    local ph = tonumber(bb.h)
    local stride = tonumber(bb.stride)

    local bg_lum, bg_r, bg_g, bg_b = detectBackgroundRGBRaw(data, rot, pw, ph, stride, bpp, bb_w, bb_h)
    local raw_is_dark = bg_lum < 128
    local keep = 1.0 - resolveDimFactor(strength, opts)

    local p_count, px0, py0, px1, py1, min_py, max_py = collectProtectedBoxes(
        boxes, opts and opts.protect_boxes, cx0, cy0, cx1, cy1, bb_w, bb_h
    )

    local row_base, step_x, step_y = getRGBTraversal(rot, pw, ph, stride, bpp, cx0, cy0)
    local seg_x0, seg_x1 = {}, {}

    if canUseRGB32WordPath(data, stride, bpp) then
        local data32 = ffi.cast(int32pt, data)
        local bg_rgb24 = bor(bg_r, lshift(bg_g, 8), lshift(bg_b, 16))
        local row_p = row_base / 4
        local pstep_x = step_x / 4
        local pstep_y = step_y / 4

        for y = cy0, cy1 do
            local seg_n = 0
            if y >= min_py and y <= max_py then
                seg_n = collectRowIntervals(y, p_count, px0, py0, px1, py1, seg_x0, seg_x1)
            end
            if seg_n == 0 then
                dimRGB32RowSpan(data32, row_p, cx0, pstep_x, cx0, cx1, bg_rgb24, bg_lum, bg_r, bg_g, bg_b, raw_is_dark, keep)
            else
                local cursor = cx0
                for k = 1, seg_n do
                    local sx0 = seg_x0[k]
                    local sx1 = seg_x1[k]
                    if sx0 > cursor then
                        dimRGB32RowSpan(data32, row_p, cx0, pstep_x, cursor, sx0 - 1, bg_rgb24, bg_lum, bg_r, bg_g, bg_b, raw_is_dark, keep)
                    end
                    if sx1 + 1 > cursor then
                        cursor = sx1 + 1
                    end
                end
                if cursor <= cx1 then
                    dimRGB32RowSpan(data32, row_p, cx0, pstep_x, cursor, cx1, bg_rgb24, bg_lum, bg_r, bg_g, bg_b, raw_is_dark, keep)
                end
            end
            row_p = row_p + pstep_y
        end
        return
    end

    for y = cy0, cy1 do
        local seg_n = 0
        if y >= min_py and y <= max_py then
            seg_n = collectRowIntervals(y, p_count, px0, py0, px1, py1, seg_x0, seg_x1)
        end
        if seg_n == 0 then
            dimRGBByteRowSpan(data, row_base, cx0, step_x, cx0, cx1, bg_lum, bg_r, bg_g, bg_b, raw_is_dark, keep)
        else
            local cursor = cx0
            for k = 1, seg_n do
                local sx0 = seg_x0[k]
                local sx1 = seg_x1[k]
                if sx0 > cursor then
                    dimRGBByteRowSpan(data, row_base, cx0, step_x, cursor, sx0 - 1, bg_lum, bg_r, bg_g, bg_b, raw_is_dark, keep)
                end
                if sx1 + 1 > cursor then
                    cursor = sx1 + 1
                end
            end
            if cursor <= cx1 then
                dimRGBByteRowSpan(data, row_base, cx0, step_x, cursor, cx1, bg_lum, bg_r, bg_g, bg_b, raw_is_dark, keep)
            end
        end
        row_base = row_base + step_y
    end
end

--- Generic dim_narration path for BB4, BB8A, and RGB buffers.
local function dimNarrationGeneric(bb, boxes, strength, bb_w, bb_h, opts, cx0, cy0, cx1, cy1)
    local is_rgb = bb:isRGB()
    local bb_type = bb:getType()

    local p_count, px0, py0, px1, py1, min_py, max_py = collectProtectedBoxes(
        boxes, opts and opts.protect_boxes, cx0, cy0, cx1, cy1, bb_w, bb_h
    )
    local seg_x0, seg_x1 = {}, {}

    if not is_rgb then
        local bg = detectBackgroundGeneric(bb, bb_w, bb_h, false)
        local dim_lut = getDimLUT(strength, bg, opts)
        local has_alpha = (bb_type == TYPE_BB8A)

        local function dimGraySpan(y, x_start, x_end)
            for x = x_start, x_end do
                local cur_c = bb:getPixel(x, y)
                local cur = cur_c:getColor8().a
                local nv = dim_lut[cur]
                if nv ~= cur then
                    if has_alpha then
                        bb:setPixel(x, y, Color8A(nv, cur_c:getAlpha()))
                    else
                        bb:setPixel(x, y, Color8(nv))
                    end
                end
            end
        end

        for y = cy0, cy1 do
            local seg_n = 0
            if y >= min_py and y <= max_py then
                seg_n = collectRowIntervals(y, p_count, px0, py0, px1, py1, seg_x0, seg_x1)
            end
            if seg_n == 0 then
                dimGraySpan(y, cx0, cx1)
            else
                local cursor = cx0
                for k = 1, seg_n do
                    local sx0 = seg_x0[k]
                    local sx1 = seg_x1[k]
                    if sx0 > cursor then
                        dimGraySpan(y, cursor, sx0 - 1)
                    end
                    if sx1 + 1 > cursor then
                        cursor = sx1 + 1
                    end
                end
                if cursor <= cx1 then
                    dimGraySpan(y, cursor, cx1)
                end
            end
        end
        return
    end

    -- RGB buffers (RGB16, RGB24, RGB32): blend ink channels toward detected background RGB
    local bg_lum, bg_r, bg_g, bg_b = detectBackgroundGeneric(bb, bb_w, bb_h, true)
    local is_dark = bg_lum < 128
    local keep = 1.0 - resolveDimFactor(strength, opts)
    local has_alpha = (bb_type == TYPE_BBRGB32)

    local function dimRGBSpan(y, x_start, x_end)
        for x = x_start, x_end do
            local cur_c = bb:getPixel(x, y)
            local clum = cur_c:getColor8().a
            local d = is_dark and (clum - bg_lum) or (bg_lum - clum)
            if d >= NOISE_FLOOR then
                local cr, cg, cb = cur_c:getR(), cur_c:getG(), cur_c:getB()
                local nr = max(0, min(255, bg_r + floor((cr - bg_r) * keep + 0.5)))
                local ng = max(0, min(255, bg_g + floor((cg - bg_g) * keep + 0.5)))
                local nb = max(0, min(255, bg_b + floor((cb - bg_b) * keep + 0.5)))
                if nr ~= cr or ng ~= cg or nb ~= cb then
                    if has_alpha then
                        bb:setPixel(x, y, ColorRGB32(nr, ng, nb, cur_c:getAlpha()))
                    else
                        bb:setPixel(x, y, ColorRGB24(nr, ng, nb))
                    end
                end
            end
        end
    end

    for y = cy0, cy1 do
        local seg_n = 0
        if y >= min_py and y <= max_py then
            seg_n = collectRowIntervals(y, p_count, px0, py0, px1, py1, seg_x0, seg_x1)
        end
        if seg_n == 0 then
            dimRGBSpan(y, cx0, cx1)
        else
            local cursor = cx0
            for k = 1, seg_n do
                local sx0 = seg_x0[k]
                local sx1 = seg_x1[k]
                if sx0 > cursor then
                    dimRGBSpan(y, cursor, sx0 - 1)
                end
                if sx1 + 1 > cursor then
                    cursor = sx1 + 1
                end
            end
            if cursor <= cx1 then
                dimRGBSpan(y, cursor, cx1)
            end
        end
    end
end

local function renderDimNarration(bb, boxes, strength, bb_w, bb_h, opts)
    local cx0, cy0, cx1, cy1 = resolveContentRect(opts, boxes, bb_w, bb_h)
    if not cx0 then return end

    if bb:getType() == TYPE_BB8 then
        dimNarrationBB8(bb, boxes, strength, bb_w, bb_h, opts, cx0, cy0, cx1, cy1)
    else
        local bpp = getFastRGBBpp(bb)
        if bpp then
            dimNarrationRGBFast(bb, boxes, strength, bb_w, bb_h, opts, cx0, cy0, cx1, cy1, bpp)
        else
            dimNarrationGeneric(bb, boxes, strength, bb_w, bb_h, opts, cx0, cy0, cx1, cy1)
        end
    end
end

--- Fast TYPE_BB8 dim_dialogue path: softens ink inside dialogue boxes toward background.
local function dimDialogueBB8(bb, boxes, strength, bb_w, bb_h, opts)
    if bb.data == nil then return end
    local data = ffi.cast(uint8pt, bb.data)
    local rot = bb:getRotation()
    local pw = tonumber(bb.w)
    local ph = tonumber(bb.h)
    local stride = tonumber(bb.stride)

    local bg = detectBackgroundBB8(data, rot, pw, ph, stride, bb_w, bb_h)
    local dim_lut = getDimLUT(strength, bg, opts)
    local base_align = getPtrAlign4(data)
    local bg_i32 = tobit(bg * 0x01010101)

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
        if x0 then
            local box_w = x1 - x0 + 1
            local box_h = y1 - y0 + 1
            local row_base, step_x, step_y = getBB8Traversal(rot, pw, ph, stride, x0, y0)
            local contiguous = (step_x == 1 or step_x == -1)
            if contiguous then
                for _ = 1, box_h do
                    local start_idx = step_x == -1 and (row_base - box_w + 1) or row_base
                    dimBB8ContiguousSpan(data, base_align, start_idx, box_w, bg, bg_i32, dim_lut)
                    row_base = row_base + step_y
                end
            else
                for _ = 1, box_h do
                    dimBB8StridedSpan(data, row_base, step_x, box_w, bg, dim_lut)
                    row_base = row_base + step_y
                end
            end
        end
    end
end

--- Fast direct FFI RGB24/RGB32 dim_dialogue path across all 4 rotations.
local function dimDialogueRGBFast(bb, boxes, strength, bb_w, bb_h, opts, bpp)
    local data = ffi.cast(uint8pt, bb.data)
    local rot = bb:getRotation()
    local pw = tonumber(bb.w)
    local ph = tonumber(bb.h)
    local stride = tonumber(bb.stride)

    local bg_lum, bg_r, bg_g, bg_b = detectBackgroundRGBRaw(data, rot, pw, ph, stride, bpp, bb_w, bb_h)
    local raw_is_dark = bg_lum < 128
    local keep = 1.0 - resolveDimFactor(strength, opts)

    if canUseRGB32WordPath(data, stride, bpp) then
        local data32 = ffi.cast(int32pt, data)
        local bg_rgb24 = bor(bg_r, lshift(bg_g, 8), lshift(bg_b, 16))
        for i = 1, #boxes do
            local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
            if x0 then
                local box_w = x1 - x0 + 1
                local box_h = y1 - y0 + 1
                local row_base, step_x, step_y = getRGBTraversal(rot, pw, ph, stride, 4, x0, y0)
                local row_p = row_base / 4
                local pstep_x = step_x / 4
                local pstep_y = step_y / 4
                for _ = 1, box_h do
                    local pidx = row_p
                    for _ = 1, box_w do
                        local px = data32[pidx]
                        if band(px, 0x00FFFFFF) ~= bg_rgb24 then
                            local cr = band(px, 0xFF)
                            local cg = band(rshift(px, 8), 0xFF)
                            local cb = band(rshift(px, 16), 0xFF)
                            local clum = rshift(4898 * cr + 9618 * cg + 1869 * cb, 14)
                            local d = raw_is_dark and (clum - bg_lum) or (bg_lum - clum)
                            if d >= NOISE_FLOOR then
                                local nr = bg_r + floor((cr - bg_r) * keep + 0.5)
                                local ng = bg_g + floor((cg - bg_g) * keep + 0.5)
                                local nb = bg_b + floor((cb - bg_b) * keep + 0.5)
                                if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                                if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                                if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                                if nr ~= cr or ng ~= cg or nb ~= cb then
                                    data32[pidx] = bor(band(px, 0xFF000000), nr, lshift(ng, 8), lshift(nb, 16))
                                end
                            end
                        end
                        pidx = pidx + pstep_x
                    end
                    row_p = row_p + pstep_y
                end
            end
        end
        return
    end

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
        if x0 then
            local box_w = x1 - x0 + 1
            local box_h = y1 - y0 + 1
            local row_base, step_x, step_y = getRGBTraversal(rot, pw, ph, stride, bpp, x0, y0)
            for _ = 1, box_h do
                local idx = row_base
                for _ = 1, box_w do
                    local cr = data[idx]
                    local cg = data[idx + 1]
                    local cb = data[idx + 2]
                    if cr ~= bg_r or cg ~= bg_g or cb ~= bg_b then
                        local clum = rshift(4898 * cr + 9618 * cg + 1869 * cb, 14)
                        local d = raw_is_dark and (clum - bg_lum) or (bg_lum - clum)
                        if d >= NOISE_FLOOR then
                            local nr = bg_r + floor((cr - bg_r) * keep + 0.5)
                            local ng = bg_g + floor((cg - bg_g) * keep + 0.5)
                            local nb = bg_b + floor((cb - bg_b) * keep + 0.5)
                            if nr < 0 then nr = 0 elseif nr > 255 then nr = 255 end
                            if ng < 0 then ng = 0 elseif ng > 255 then ng = 255 end
                            if nb < 0 then nb = 0 elseif nb > 255 then nb = 255 end
                            if nr ~= cr or ng ~= cg or nb ~= cb then
                                data[idx] = nr
                                data[idx + 1] = ng
                                data[idx + 2] = nb
                            end
                        end
                    end
                    idx = idx + step_x
                end
                row_base = row_base + step_y
            end
        end
    end
end

--- Generic dim_dialogue path for BB4, BB8A, and RGB buffers.
local function dimDialogueGeneric(bb, boxes, strength, bb_w, bb_h, opts)
    local is_rgb = bb:isRGB()
    local bb_type = bb:getType()

    if not is_rgb then
        local bg = detectBackgroundGeneric(bb, bb_w, bb_h, false)
        local dim_lut = getDimLUT(strength, bg, opts)
        local has_alpha = (bb_type == TYPE_BB8A)

        for i = 1, #boxes do
            local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
            if x0 then
                for y = y0, y1 do
                    for x = x0, x1 do
                        local cur_c = bb:getPixel(x, y)
                        local cur = cur_c:getColor8().a
                        local nv = dim_lut[cur]
                        if nv ~= cur then
                            if has_alpha then
                                bb:setPixel(x, y, Color8A(nv, cur_c:getAlpha()))
                            else
                                bb:setPixel(x, y, Color8(nv))
                            end
                        end
                    end
                end
            end
        end
        return
    end

    local bg_lum, bg_r, bg_g, bg_b = detectBackgroundGeneric(bb, bb_w, bb_h, true)
    local is_dark = bg_lum < 128
    local keep = 1.0 - resolveDimFactor(strength, opts)
    local has_alpha = (bb_type == TYPE_BBRGB32)

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
        if x0 then
            for y = y0, y1 do
                for x = x0, x1 do
                    local cur_c = bb:getPixel(x, y)
                    local clum = cur_c:getColor8().a
                    local d = is_dark and (clum - bg_lum) or (bg_lum - clum)
                    if d >= NOISE_FLOOR then
                        local cr, cg, cb = cur_c:getR(), cur_c:getG(), cur_c:getB()
                        local nr = max(0, min(255, bg_r + floor((cr - bg_r) * keep + 0.5)))
                        local ng = max(0, min(255, bg_g + floor((cg - bg_g) * keep + 0.5)))
                        local nb = max(0, min(255, bg_b + floor((cb - bg_b) * keep + 0.5)))
                        if nr ~= cr or ng ~= cg or nb ~= cb then
                            if has_alpha then
                                bb:setPixel(x, y, ColorRGB32(nr, ng, nb, cur_c:getAlpha()))
                            else
                                bb:setPixel(x, y, ColorRGB24(nr, ng, nb))
                            end
                        end
                    end
                end
            end
        end
    end
end

local function renderDimDialogue(bb, boxes, strength, bb_w, bb_h, opts)
    if bb:getType() == TYPE_BB8 then
        dimDialogueBB8(bb, boxes, strength, bb_w, bb_h, opts)
    else
        local bpp = getFastRGBBpp(bb)
        if bpp then
            dimDialogueRGBFast(bb, boxes, strength, bb_w, bb_h, opts, bpp)
        else
            dimDialogueGeneric(bb, boxes, strength, bb_w, bb_h, opts)
        end
    end
end

local DialogueRenderer = {
    COLOR_PRESETS = COLOR_PRESETS,
    EMBOLDEN_PARAMS = EMBOLDEN_PARAMS,
    STRENGTH_PRESETS = EMBOLDEN_PARAMS,
}

--- Render dialogue highlight boxes onto a KOReader Blitbuffer.
-- @param bb Blitbuffer target buffer
-- @param boxes table array of { x = number, y = number, w = number, h = number }
-- @param style string "embolden" | "tint" | "tint_embolden" | "shade" | "underline" | "dim_narration" | "dim_dialogue"
-- @param strength string "subtle" | "medium" | "strong" | "custom"
-- @param opts table|nil optional { color_preset, custom_gain, custom_shift, content_rect, protect_boxes }
function DialogueRenderer.renderBoxes(bb, boxes, style, strength, opts)
    if not bb or type(boxes) ~= "table" or #boxes == 0 then
        return
    end

    local bb_w = bb:getWidth()
    local bb_h = bb:getHeight()
    if not bb_w or not bb_h or bb_w <= 0 or bb_h <= 0 then
        return
    end

    style = style or "embolden"
    strength = normalizeStrength(strength)

    if style == "embolden" then
        renderEmbolden(bb, boxes, strength, bb_w, bb_h, opts)
    elseif style == "tint" then
        renderTint(bb, boxes, strength, bb_w, bb_h, opts)
    elseif style == "tint_embolden" then
        renderTintEmbolden(bb, boxes, strength, bb_w, bb_h, opts)
    elseif style == "shade" then
        renderShade(bb, boxes, strength, bb_w, bb_h, opts)
    elseif style == "underline" then
        renderUnderline(bb, boxes, strength, bb_w, bb_h, opts)
    elseif style == "dim_narration" then
        renderDimNarration(bb, boxes, strength, bb_w, bb_h, opts)
    elseif style == "dim_dialogue" then
        renderDimDialogue(bb, boxes, strength, bb_w, bb_h, opts)
    end
end

return DialogueRenderer
