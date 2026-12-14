#!/usr/bin/env python3
"""Runs the plugin's real Lua code (not Python re-implementations) under LuaJIT.

Covers quote-style detection (quote_detector.lua), the short-quote filter in
dialogue_finder.lua, and main.lua's style cycling, compatibility check and
detection wiring with KOReader's UI modules stubbed out.

Needs LuaJIT: either a `luajit` binary on PATH or the `lupa` Python package
(`pip install lupa`, which bundles LuaJIT). Skipped when neither is available.
"""

from __future__ import annotations

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ROOT_LUA = str(ROOT).replace("\\", "/")


def _make_runner():
    try:
        from lupa import luajit21  # type: ignore

        def run_lupa(code: str) -> str:
            rt = luajit21.LuaRuntime()
            return str(rt.execute(code))

        return run_lupa
    except Exception:
        pass
    luajit = shutil.which("luajit")
    if luajit:
        def run_bin(code: str) -> str:
            with tempfile.NamedTemporaryFile("w", suffix=".lua", delete=False, encoding="utf-8") as f:
                f.write("io.write(tostring((function()\n" + code + "\nend)()))")
                path = f.name
            proc = subprocess.run([luajit, path], capture_output=True, text=True, encoding="utf-8")
            Path(path).unlink(missing_ok=True)
            return proc.stdout if proc.returncode == 0 else "LUA ERROR: " + proc.stderr

        return run_bin
    return None


RUN_LUA = _make_runner()

# Common prelude: module path, a tiny assertion collector, and helpers.
PRELUDE = f"""
package.path = "{ROOT_LUA}/?.lua;" .. package.path
local failures = {{}}
local function check(cond, msg)
    if not cond then failures[#failures + 1] = msg end
end
local function result()
    if #failures == 0 then return "ok" end
    return table.concat(failures, "\\n")
end
local function enabled(cfg)
    local keys = {{}}
    for k, v in pairs(cfg or {{}}) do if v then keys[#keys + 1] = k end end
    table.sort(keys)
    return table.concat(keys, ",")
end
"""

# Stubs for the KOReader modules main.lua requires.
KOREADER_STUBS = """
COLOR_ENABLED = false
SHOWN = {}
SCHEDULED = {}
local function widget(name)
    return { new = function(self, o) o = o or {}; o._widget = name; return o end }
end
package.preload["datastorage"] = function() return { getSettingsDir = function() return "/nonexistent" end } end
package.preload["device"] = function()
    return {
        screen = { isColorEnabled = function() return COLOR_ENABLED end },
        hasKaleidoWfm = function() return false end,
    }
end
package.preload["dispatcher"] = function() return { registerAction = function() end } end
package.preload["ui/widget/infomessage"] = function() return widget("InfoMessage") end
package.preload["ui/widget/multiinputdialog"] = function() return widget("MultiInputDialog") end
package.preload["ui/widget/spinwidget"] = function() return widget("SpinWidget") end
package.preload["ui/widget/notification"] = function() return widget("Notification") end
package.preload["ui/uimanager"] = function()
    return {
        _window_stack = {},
        show = function(_, w) SHOWN[#SHOWN + 1] = w end,
        scheduleIn = function(_, _, fn) SCHEDULED[#SCHEDULED + 1] = fn end,
        setDirty = function() end,
        isWidgetShown = function() return false end,
        getTopmostVisibleWidget = function() return nil end,
    }
end
package.preload["ui/widget/container/widgetcontainer"] = function()
    local WC = {}
    function WC:extend(o)
        o = o or {}
        setmetatable(o, { __index = self })
        return o
    end
    function WC:new(o)
        o = o or {}
        setmetatable(o, { __index = self })
        if o.init then o:init() end
        return o
    end
    return WC
end
local function newSettings(store)
    store = store or {}
    local s = { data = store }
    function s:readSetting(k, default) if self.data[k] == nil then return default end return self.data[k] end
    function s:saveSetting(k, v) self.data[k] = v end
    function s:delSetting(k) self.data[k] = nil end
    function s:isTrue(k) return self.data[k] == true end
    function s:nilOrTrue(k) return self.data[k] == nil or self.data[k] == true end
    function s:flush() end
    return s
end
NEW_SETTINGS = newSettings
package.preload["luasettings"] = function() return { open = function() return newSettings() end } end
package.preload["logger"] = function()
    LOGGED = {}
    local function log(...) LOGGED[#LOGGED + 1] = table.concat({...}, " ") end
    return { err = log, warn = log, dbg = function() end, info = function() end }
end
package.preload["gettext"] = function() return function(s) return s end end
package.preload["ffi/util"] = function()
    return { template = function(s, ...)
        local args = { ... }
        return (s:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
    end }
end
package.preload["version"] = function() return { getCurrentRevision = function() return "v-test" end } end
package.preload["dialogue_renderer"] = function() return { renderBoxes = function() end } end
"""


@unittest.skipIf(RUN_LUA is None, "needs LuaJIT: install `lupa` (pip install lupa) or put `luajit` on PATH")
class TestPluginLua(unittest.TestCase):
    def run_lua(self, body: str, stubs: bool = False) -> None:
        code = PRELUDE + (KOREADER_STUBS if stubs else "") + body + "\nreturn result()"
        out = RUN_LUA(code)
        self.assertEqual(out, "ok", out)

    # ------------------------------------------------------------------
    # quote_detector.lua
    # ------------------------------------------------------------------
    def test_detector_conventions(self) -> None:
        self.run_lua(r'''
local D = require("quote_detector")
local function rep(s, n) local t = {} for i = 1, n do t[i] = s end return table.concat(t, "\n") end
local cases = {
    { "english curly", rep("“I’m here,” she said. “Don’t go.”", 6), "curly_double" },
    { "british single", rep("‘I’m here,’ she said. ‘Don’t go.’", 6), "curly_single" },
    { "straight", rep('"Here," she said. "Go."', 6), "straight_double" },
    { "german low", rep("„Komm her“, sagte er. „Jetzt!“", 6), "low_high" },
    { "polish low", rep("„Tak” – powiedział. „Nie.”", 6), "low_high" },
    { "german reversed", rep("»Komm her«, sagte er. »Jetzt!«", 6), "reversed_guillemets" },
    { "french", rep("« Viens ici », dit-il. « Maintenant ! »", 6), "guillemets" },
    { "swedish", rep("”Hej”, sa han. ”Kom hit.”", 6), "same_double" },
    { "spanish dash", rep("—¿Vienes? —preguntó ella.", 6), "quotation_dash" },
    { "cjk", rep("「行こう」と彼は言った。", 3), "cjk_brackets" },
    { "multi-paragraph", rep("“This speech goes on\n“and on, still open\n“until it closes.”", 4), "curly_double,multiparagraph_english" },
}
for _, c in ipairs(cases) do
    local cfg = D.analyzeText(c[2])
    check(cfg ~= nil, c[1] .. ": nothing detected")
    if cfg then
        check(enabled(cfg) == c[3], c[1] .. ": expected " .. c[3] .. " got " .. enabled(cfg))
    end
end
check(D.analyzeText("No dialogue at all here. Just narration, page after page.") == nil, "narration-only should be nil")
check(D.analyzeText("") == nil, "empty text should be nil")
check(D.analyzeText(rep("— — —", 10)) == nil, "scene-break dashes are not dialogue")
''')

    def test_detector_samples_spread_pages_and_clears_selection(self) -> None:
        self.run_lua(r'''
local D = require("quote_detector")
local requested, cleared = {}, false
local doc = {
    getPages = function() return 200 end,
    getPageXPointer = function(_, p) return "xp" .. p end,
    getTextFromXPointers = function(_, a, b, draw)
        check(draw == false, "must not draw a selection")
        local p = tonumber(a:sub(3))
        requested[#requested + 1] = p
        return "“Page " .. p .. ",” she said."
    end,
    clearSelection = function() cleared = true end,
}
local cfg = D.detect(doc, 20)
check(cfg and cfg.curly_double, "curly double detected from sampled pages")
check(#requested == 20, "expected 20 sampled pages, got " .. #requested)
check(requested[1] == 10 and requested[#requested] == 190, "sample spans 5%..95%: " .. requested[1] .. ".." .. requested[#requested])
check(cleared, "selection cleared after sampling")
check(D.detect({}, 20) == nil, "missing APIs -> nil")
''')

    # ------------------------------------------------------------------
    # dialogue_finder.lua short-quote filter
    # ------------------------------------------------------------------
    def test_short_quote_classifier(self) -> None:
        self.run_lua(r'''
package.preload["logger"] = function() return { dbg = function() end, warn = function() end } end
package.preload["ui/uimanager"] = function() return {} end
local F = require("dialogue_finder")
local short = F.isShortNonSpeechQuote
local drop = { "“so-called”", "“The Raven”", "\"big three\"", "‘Come here’", "«grand»", "„sogenannt“", "»sogenannt«" }
local keep = { "“No.”", "“Wait—”", "“Yes!”", "“Who?”", "“Well…”", "“I told you to come here”",
               "「短い」", "“Unclosed paragraph", "— Vamos", "“”", "plain words" }
for _, t in ipairs(drop) do check(short(t, 3) == true, "should drop " .. t) end
for _, t in ipairs(keep) do check(short(t, 3) == false, "should keep " .. t) end
check(short("“one two three”", 3) == true, "3 words <= 3")
check(short("“one two three four”", 3) == false, "4 words > 3")
check(short("“one two three four”", 4) == true, "4 words <= 4")
''')

    def test_finder_filters_short_quotes_from_ranges(self) -> None:
        self.run_lua(r'''
package.preload["logger"] = function() return { dbg = function() end, warn = function() end } end
package.preload["ui/uimanager"] = function() return {} end
local F = require("dialogue_finder")
local texts = { a = "“so-called”", b = "“No, stay here.”", c = "“The Raven”" }
local calls = 0
local doc = {
    getTextFromXPointers = function(_, s) calls = calls + 1; return texts[s] end,
    clearSelection = function() end,
}
local finder = F:new()
local ranges = { { start = "a", ["end"] = "a1" }, { start = "b", ["end"] = "b1" }, { start = "c", ["end"] = "c1" } }
local out = finder:_filterShortQuotes(doc, ranges, 3)
check(#out == 1 and out[1].start == "b", "only the real speech should remain, got " .. #out)
finder:_filterShortQuotes(doc, ranges, 3)
check(calls == 3, "span texts should be cached, got " .. calls .. " lookups")
check(#finder:_filterShortQuotes(doc, ranges, 0) == 3, "0 disables the filter")
''')

    # ------------------------------------------------------------------
    # dialogue_renderer.lua palette choice
    # ------------------------------------------------------------------
    def test_ink_preset_matches_visible_background(self) -> None:
        self.run_lua(r'''
package.preload["ffi/blitbuffer"] = function()
    local f = function(...) return { ... } end
    return {
        TYPE_BB8 = 1, TYPE_BB8A = 2, TYPE_BBRGB24 = 3, TYPE_BBRGB32 = 4,
        Color8 = f, Color8A = f, ColorRGB24 = f, ColorRGB32 = f,
        COLOR_GRAY_2 = 0, COLOR_GRAY_5 = 0, COLOR_GRAY_6 = 0, COLOR_GRAY_9 = 0,
        COLOR_GRAY_B = 0, COLOR_GRAY_E = 0,
    }
end
local R = require("dialogue_renderer")
local pick = R._resolveInkPresetRGB
local navy = R.COLOR_PRESETS.navy
local function same(t, r, g, b) return r == t[1] and g == t[2] and b == t[3] end
local function inv(t) return { 255 - t[1], 255 - t[2], 255 - t[3] } end
local opts = { color_preset = "navy" }
check(same(navy.light, pick(false, false, opts)), "light page, no inversion -> light palette")
check(same(navy.dark, pick(true, false, opts)), "dark page, no inversion -> dark palette")
check(same(inv(navy.dark), pick(false, true, opts)), "light buffer shown inverted -> dark palette, pre-inverted")
-- Regression: a dark buffer shown inverted is a light page and needs the light palette.
check(same(inv(navy.light), pick(true, true, opts)), "dark buffer shown inverted -> light palette, pre-inverted")
''')

    # ------------------------------------------------------------------
    # main.lua (KOReader UI stubbed)
    # ------------------------------------------------------------------
    def test_style_cycle_skips_color_only_styles_on_grayscale(self) -> None:
        self.run_lua(r'''
local DH = require("main")
local p = DH:new{}
check(p:getNextStyle("embolden", false) == "shade", "grayscale: embolden -> shade")
check(p:getNextStyle("embolden", true) == "tint", "color: embolden -> tint")
check(p:getNextStyle("tint", false) == "shade", "grayscale from a color-only style -> shade")
check(p:getNextStyle("dim_dialogue", false) == "embolden", "wraps around")
check(p:getNextStyle("bogus", false) == "embolden", "unknown style -> first usable")
local seen, s = {}, "embolden"
for _ = 1, 10 do s = p:getNextStyle(s, false); seen[s] = true end
check(not seen.tint and not seen.tint_embolden, "never cycles into tint on grayscale")

local items = {}
p:addToMainMenu(items)
local style_menu = items.dialogue_highlight.sub_item_table[2].sub_item_table
local tint_item = style_menu[2]
check(tint_item.text:find("color screens only", 1, true) ~= nil, "tint item is labelled")
COLOR_ENABLED = false
check(tint_item.enabled_func() == false, "tint disabled on grayscale")
COLOR_ENABLED = true
check(tint_item.enabled_func() == true, "tint enabled on color")
''', stubs=True)

    def test_compatibility_check(self) -> None:
        self.run_lua(r'''
local DH = require("main")
local p = DH:new{}
local raw = {
    findText = true, clearSelection = true, getWordBoxesFromPositions = true, getPageFromXPointer = true,
    getTextFromPositions = true, compareXPointers = true, getPosFromXPointer = true,
    getAndClearRegexSearchError = true, getTextFromXPointers = true, getPageXPointer = true,
}
local doc = { _document = raw, provider = "crengine" }
for _, m in ipairs({ "getDocumentRenderingHash", "getVisiblePageCount", "getVisiblePageNumberCount", "getPartialRerenderingsCount" }) do
    doc[m] = function() end
end
p.ui = { document = doc }
p.view = { registerViewModule = function() end, highlight = {} }
local req, opt = p:checkCompatibility()
check(#req == 0 and #opt == 0, "complete KOReader: nothing missing, got " .. #req .. "/" .. #opt)

raw.compareXPointers = nil
req, opt = p:checkCompatibility()
check(#req == 0 and #opt == 1 and opt[1]:find("compareXPointers", 1, true), "optional internal reported")

raw.findText = nil
req = p:checkCompatibility()
check(#req == 1 and req[1] == "cre.findText", "required internal reported")

-- reportCompatibility shows one message per KOReader version and signature
p.settings = NEW_SETTINGS()
p:reportCompatibility({ "cre.findText" }, {})
p:reportCompatibility({ "cre.findText" }, {})
check(#SCHEDULED == 1, "message scheduled once, got " .. #SCHEDULED)
''', stubs=True)

    def test_compatibility_check_flags_search_without_cross_tag_matching(self) -> None:
        self.run_lua(r'''
local DH = require("main")
local p = DH:new{}
local raw = {
    findText = true, clearSelection = true, getWordBoxesFromPositions = true, getPageFromXPointer = true,
    getTextFromPositions = true, compareXPointers = true, getPosFromXPointer = true,
    getAndClearRegexSearchError = true, getTextFromXPointers = true, getPageXPointer = true,
}
local doc = { _document = raw, provider = "crengine" }
for _, m in ipairs({ "getDocumentRenderingHash", "getVisiblePageCount", "getVisiblePageNumberCount", "getPartialRerenderingsCount" }) do
    doc[m] = function() end
end
p.ui = { document = doc }
p.view = { registerViewModule = function() end, highlight = {} }

-- Current KOReader: the wrapper forwards search_flags.
doc.findText = function(self, pattern, origin, direction, case_insensitive, page, regex, max_hits, search_flags) end
local req, opt, old = p:checkCompatibility()
check(#req == 0 and #opt == 0 and #old == 0, "search_flags wrapper: nothing flagged, got " .. #req .. "/" .. #opt .. "/" .. #old)

-- Older KOReader: the wrapper stops at max_hits, so cross-tag matching is unavailable.
doc.findText = function(self, pattern, origin, direction, case_insensitive, page, regex, max_hits) end
req, opt, old = p:checkCompatibility()
check(#req == 0 and #opt == 0, "old wrapper is not a missing internal")
check(#old == 1 and old[1]:find("search_flags", 1, true), "old wrapper flagged as outdated")

-- Unknown shape (varargs or C function): stay quiet rather than guess.
doc.findText = function(self, ...) end
req, opt, old = p:checkCompatibility()
check(#old == 0, "vararg wrapper not flagged")
doc.findText = string.len
req, opt, old = p:checkCompatibility()
check(#old == 0, "C function not flagged")

-- The outdated-only message tells the user to update KOReader, once.
p.settings = NEW_SETTINGS()
p:reportCompatibility({}, {}, { "CreDocument:findText search_flags: x" })
p:reportCompatibility({}, {}, { "CreDocument:findText search_flags: x" })
check(#SCHEDULED == 1, "message scheduled once, got " .. #SCHEDULED)
SCHEDULED[1]()
local msg = SHOWN[#SHOWN].text
check(msg:find("Update KOReader", 1, true) ~= nil, "message asks to update KOReader: " .. msg)
check(msg:find("report this", 1, true) == nil, "outdated-only message does not ask for a bug report")

-- Combined with a missing optional internal, both are mentioned.
p:reportCompatibility({}, { "cre.compareXPointers: overlap filtering" }, { "CreDocument:findText search_flags: x" })
check(#SCHEDULED == 2, "new signature shows a new message")
SCHEDULED[2]()
msg = SHOWN[#SHOWN].text
check(msg:find("compareXPointers", 1, true) and msg:find("Updating KOReader fixes that", 1, true), "combined message: " .. msg)
''', stubs=True)

    def test_detect_book_quote_styles_saves_override(self) -> None:
        self.run_lua(r'''
local DH = require("main")
local p = DH:new{}
local function rep(s, n) local t = {} for i = 1, n do t[i] = s end return table.concat(t, "\n") end
local raw = {
    getPages = function() return 50 end,
    getPageXPointer = function(_, pg) return "xp" .. pg end,
    getTextFromXPointers = function() return rep("„Komm her“, sagte er. „Jetzt!“", 2) end,
    clearSelection = function() end,
}
local doc_settings = NEW_SETTINGS()
p.ui = { document = { _document = raw, provider = "crengine" }, rolling = {}, doc_settings = doc_settings }
local ok = p:detectBookQuoteStyles(true)
check(ok == true, "detection applied")
check(p.book_quote_cfg and p.book_quote_cfg.low_high == true, "low_high enabled for the book")
check(p.book_quote_cfg.curly_double == false, "curly double disabled for the book")
local saved = doc_settings:readSetting("dialogue_highlight_quotes")
check(type(saved) == "table" and saved.low_high == true, "override saved to doc settings")
check(doc_settings:readSetting("dialogue_highlight_quotes_detected") == true, "detected marker saved")
check(SHOWN[#SHOWN]._widget == "InfoMessage", "interactive detection shows a result dialog")

-- nothing found: settings untouched
local p2 = DH:new{}
local ds2 = NEW_SETTINGS()
raw.getTextFromXPointers = function() return "Plain narration only." end
p2.ui = { document = { _document = raw, provider = "crengine" }, rolling = {}, doc_settings = ds2 }
check(p2:detectBookQuoteStyles(false) == false, "nothing detected")
check(p2.book_quote_cfg == nil and ds2:readSetting("dialogue_highlight_quotes") == nil, "no override when nothing found")
''', stubs=True)


if __name__ == "__main__":
    unittest.main()
