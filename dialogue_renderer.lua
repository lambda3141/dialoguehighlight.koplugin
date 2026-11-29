--[[--
Pixel-level dialogue highlight renderer for KOReader Blitbuffers.

Supports three visual styles ("embolden", "shade", "underline") at three
strengths ("subtle", "medium", "strong"):
  - "embolden": Fast LuaJIT FFI path for Blitbuffer.TYPE_BB8 (with all 4
    rotations, right-to-left row scan, +1px horizontal ink shift, 256-entry
    precomputed LUTs with noise floor d < 12, and 5-point edge background
    auto-detection for light, sepia, and dark modes) plus a generic
    getPixel/setPixel fallback for BB4, BB8A, RGB16, RGB24, and RGB32.
  - "shade": Subtle/medium/strong background shading via darkenRect/lightenRect.
  - "underline": Subtle/medium/strong bottom underline via paintRect.

@module dialogue_renderer
--]]

local ffi = require("ffi")
local Blitbuffer = require("ffi/blitbuffer")

local floor = math.floor
local ceil = math.ceil
local min = math.min
local max = math.max

local uint8pt = ffi.typeof("uint8_t*")

local TYPE_BB8 = Blitbuffer.TYPE_BB8
local TYPE_BB8A = Blitbuffer.TYPE_BB8A
local TYPE_BBRGB32 = Blitbuffer.TYPE_BBRGB32
local Color8 = Blitbuffer.Color8
local Color8A = Blitbuffer.Color8A
local ColorRGB24 = Blitbuffer.ColorRGB24
local ColorRGB32 = Blitbuffer.ColorRGB32

local NOISE_FLOOR = 12

-- Embolden parameters:
--   gain:  multiplier on existing ink distance from background
--   shift: fraction of left-neighbor ink distance shifted +1px right
local EMBOLDEN_PARAMS = {
    subtle = { gain = 1.15, shift = 0.35 },
    medium = { gain = 1.30, shift = 0.60 },
    strong = { gain = 1.50, shift = 0.85 },
}

-- Shade opacity factors (passed to darkenRect / lightenRect)
local SHADE_ALPHA = {
    subtle = 0.08,
    medium = 0.15,
    strong = 0.24,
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

-- Cache of 256-entry LUT pairs keyed by [strength][bg] -> { self_lut, shift_lut, is_dark }
local lut_cache = {
    subtle = {},
    medium = {},
    strong = {},
}

local function normalizeStrength(strength)
    if EMBOLDEN_PARAMS[strength] then
        return strength
    end
    return "medium"
end

--- Build a 256-entry pair of uint8_t LUTs for a given strength and background luminance.
-- Below NOISE_FLOOR (d < 12), self_lut[v] = v and shift_lut[v] = identity element
-- (255 for min in light/sepia mode, 0 for max in dark mode), so background pixels
-- and dithering noise are never modified.
local function buildEmboldenLUTs(strength, bg)
    local params = EMBOLDEN_PARAMS[strength]
    local gain = params.gain
    local shift = params.shift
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

local function getEmboldenLUTs(strength, bg)
    local by_bg = lut_cache[strength]
    local entry = by_bg[bg]
    if not entry then
        entry = buildEmboldenLUTs(strength, bg)
        by_bg[bg] = entry
    end
    return entry
end

-- Precompute common pure-white (255) and pure-black (0) LUTs at module load
for strength_name in pairs(EMBOLDEN_PARAMS) do
    getEmboldenLUTs(strength_name, 255)
    getEmboldenLUTs(strength_name, 0)
end

--- Return the median of 5 numeric values without table allocation.
local function median5(a, b, c, d, e)
    -- Sorting network for 5 elements (partial, sufficient for median)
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

local function sampleBB8Pixel(data, rot, pw, ph, stride, x, y)
    local idx = getBB8Traversal(rot, pw, ph, stride, x, y)
    return data[idx]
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
local function emboldenBB8(bb, boxes, strength, bb_w, bb_h)
    if bb.data == nil then return end
    local data = ffi.cast(uint8pt, bb.data)
    local rot = bb:getRotation()
    local pw = tonumber(bb.w)
    local ph = tonumber(bb.h)
    local stride = tonumber(bb.stride)

    local bg = detectBackgroundBB8(data, rot, pw, ph, stride, bb_w, bb_h)
    local luts = getEmboldenLUTs(strength, bg)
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
                -- Light / sepia mode: combine via min (darker wins)
                for _ = 1, box_h do
                    local idx = row_base
                    for _ = box_w - 1, 1, -1 do
                        local cur = data[idx]
                        local left = data[idx - step_x]
                        local s = self_lut[cur]
                        local sh = shift_lut[left]
                        local nv = sh < s and sh or s
                        if nv ~= cur then
                            data[idx] = nv
                        end
                        idx = idx - step_x
                    end
                    -- Leftmost column x == x0: self-darkening only (no left neighbor in box)
                    local cur0 = data[idx]
                    local nv0 = self_lut[cur0]
                    if nv0 ~= cur0 then
                        data[idx] = nv0
                    end
                    row_base = row_base + step_y
                end
            else
                -- Dark mode: combine via max (brighter wins)
                for _ = 1, box_h do
                    local idx = row_base
                    for _ = box_w - 1, 1, -1 do
                        local cur = data[idx]
                        local left = data[idx - step_x]
                        local s = self_lut[cur]
                        local sh = shift_lut[left]
                        local nv = sh > s and sh or s
                        if nv ~= cur then
                            data[idx] = nv
                        end
                        idx = idx - step_x
                    end
                    -- Leftmost column x == x0
                    local cur0 = data[idx]
                    local nv0 = self_lut[cur0]
                    if nv0 ~= cur0 then
                        data[idx] = nv0
                    end
                    row_base = row_base + step_y
                end
            end
        end
    end
end

--- Generic fallback embolden path for BB4, BB8A, RGB16, RGB24, and RGB32 via getPixel/setPixel.
local function emboldenGeneric(bb, boxes, strength, bb_w, bb_h)
    local is_rgb = bb:isRGB()
    local bb_type = bb:getType()

    if not is_rgb then
        -- Grayscale non-BB8 (BB4, BB8A): reuse 256-entry LUTs
        local bg = detectBackgroundGeneric(bb, bb_w, bb_h, false)
        local luts = getEmboldenLUTs(strength, bg)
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
    local params = EMBOLDEN_PARAMS[strength]
    local gain = params.gain
    local shift = params.shift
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

--- Render subtle/medium/strong background shading over each box.
local function renderShade(bb, boxes, strength, bb_w, bb_h)
    local alpha = SHADE_ALPHA[strength]
    local is_dark = detectEffectiveIsDark(bb, bb_w, bb_h)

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
local function renderUnderline(bb, boxes, strength, bb_w, bb_h)
    local params = UNDERLINE_PARAMS[strength]
    local thickness = params.thickness
    local is_dark = detectEffectiveIsDark(bb, bb_w, bb_h)
    local color = is_dark and params.dark_color or params.light_color

    for i = 1, #boxes do
        local x0, y0, x1, y1 = clampBox(boxes[i], bb_w, bb_h, false)
        if x0 then
            local w = x1 - x0 + 1
            local uy = y1 - thickness + 1
            if uy < y0 then uy = y0 end
            if uy < 0 then uy = 0 end
            local uh = min(thickness, bb_h - uy)
            if uh > 0 then
                bb:paintRect(x0, uy, w, uh, color)
            end
        end
    end
end

local DialogueRenderer = {}

--- Render dialogue highlight boxes onto a KOReader Blitbuffer.
-- @param bb Blitbuffer target buffer
-- @param boxes table array of { x = number, y = number, w = number, h = number }
-- @param style string "embolden" | "shade" | "underline"
-- @param strength string "subtle" | "medium" | "strong"
function DialogueRenderer.renderBoxes(bb, boxes, style, strength)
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
        if bb:getType() == TYPE_BB8 then
            emboldenBB8(bb, boxes, strength, bb_w, bb_h)
        else
            emboldenGeneric(bb, boxes, strength, bb_w, bb_h)
        end
    elseif style == "shade" then
        renderShade(bb, boxes, strength, bb_w, bb_h)
    elseif style == "underline" then
        renderUnderline(bb, boxes, strength, bb_w, bb_h)
    end
end

return DialogueRenderer
