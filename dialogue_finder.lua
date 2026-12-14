--[[--
DialogueFinder: locates quoted dialogue spans on the currently displayed
CREngine page(s) and returns merged screen-coordinate highlight boxes.

Calls `doc._document:findText(...)`, `doc._document:clearSelection()`, and
`doc._document:getWordBoxesFromPositions(...)` directly so CreDocument's
`add_buffer_trash` callCache wrappers are never triggered.
]]

local ok_logger, logger = pcall(require, "logger")
if not ok_logger then
    logger = {
        dbg = function() end,
        warn = function() end,
    }
end

local ok_um, UIManager = pcall(require, "ui/uimanager")
if not ok_um then
    UIManager = nil
end

local DialogueFinder = {}
DialogueFinder.__index = DialogueFinder

-- CREngine enhanced search flag: allow regex matches across inline HTML nodes
-- (e.g. <em>, <i>, <span> inside dialogue). Matches ReaderSearch's regex mode.
local SEARCH_FLAGS = 0x0001 -- MATCH_ACROSS_TEXT_NODES
local MAX_HITS = 256
local MAX_CACHED_PAGES = 64
local MAX_CARRYOVER_PAGES = 10
local SCROLL_TOP_MARGIN = 100

-- UTF-8 byte-escaped ECMAScript (SRELL) regex fragments for each quote style.
-- Curly single quotes allow internal apostrophes followed by non-whitespace,
-- non-closing punctuation (e.g. ‘I don’t think so,’ or ‘C’était l’été’)
-- without nested quantifiers that would trigger CREngine's checkEvilRegex.
-- Block-start-anchored styles (quotation_dash, multiparagraph_english) are
-- executed in a separate findText pass whose pattern begins with `^` so
-- CREngine's findRegex/findRegexRev guard (`searchPattern[0] == '^'`) keeps
-- `^` anchored to offset 0 of each rendered block instead of mid-paragraph.
local QUOTE_PATTERNS = {
    -- U+201C “ ... U+201D ”
    curly_double = "\226\128\156[^\226\128\156\226\128\157]+\226\128\157",
    -- U+0022 " ... U+0022 "
    straight_double = '"[^"]+"',
    -- U+00AB « ... U+00BB »
    guillemets = "\194\171[^\194\171\194\187]+\194\187",
    -- U+300C 「 ... U+300D 」 or U+300E 『 ... U+300F 』
    cjk_brackets = "\227\128\140[^\227\128\140\227\128\141]+\227\128\141|\227\128\142[^\227\128\142\227\128\143]+\227\128\143",
    -- U+2018 ‘ ... U+2019 ’ (tolerating contractions like don’t, C’était)
    curly_single = "\226\128\152(?:[^\226\128\152\226\128\153]|\226\128\153(?=[^\\s.,;:!?\\)\\]}\"\194\187\226\128\157\226\128\166\226\128\148\226\128\147]))+\226\128\153",
    -- Paragraph-leading em-dash (U+2014 —) or horizontal bar (U+2015 ―) with text
    quotation_dash = "^[^\\S\\r\\n]*[\226\128\148\226\128\149][ \\t\194\160\226\128\137\226\128\175\226\128\148\226\128\149]*[^\\s\226\128\148\226\128\149][^\\r\\n]*$",
    -- Unclosed U+201C “ (paragraph-start or mid-paragraph, e.g. after a dialogue tag)
    -- or paragraph-opening straight " with no closing quote in that paragraph
    multiparagraph_english = '\226\128\156[^\226\128\156\226\128\157\\r\\n]+$|^[^\\S\\r\\n]*"[^"\\r\\n]+$',
    -- U+201E „ ... U+201C “ (German, Czech) or U+201D ” (Polish, Hungarian, Romanian)
    low_high = "\226\128\158[^\226\128\158\226\128\156\226\128\157]+[\226\128\156\226\128\157]",
    -- U+00BB » ... U+00AB « (German, Danish)
    reversed_guillemets = "\194\187[^\194\187\194\171]+\194\171",
    -- U+201D ” ... U+201D ” (Swedish, Finnish): symmetric like straight quotes
    same_double = "\226\128\157[^\226\128\157]+\226\128\157",
}

-- Split patterns for multiparagraph_english so the asymmetric curly opening quote
-- runs in the inline pass (matching both paragraph-start and mid-paragraph unclosed
-- quotes like “Hello,” she says. “Long speech...) while the symmetric straight quote
-- remains strictly ^-anchored at offset 0 of each rendered block.
local MULTIPARAGRAPH_CURLY_PATTERN = "\226\128\156[^\226\128\156\226\128\157\\r\\n]+$"
local MULTIPARAGRAPH_STRAIGHT_PATTERN = '^[^\\S\\r\\n]*"[^"\\r\\n]+$'

-- Opening/closing literal quote characters per inline style used for fast
-- visible-text pre-filtering before invoking CREngine's regex search.
-- Anchored styles (quotation_dash, straight multiparagraph_english) are gated
-- separately by line-start checks so inline em-dashes and closed straight quotes
-- never trigger full-document EOF scans.
local INLINE_OPEN_CHARS = {
    curly_double = { "\226\128\156" },
    straight_double = { '"' },
    guillemets = { "\194\171" },
    cjk_brackets = { "\227\128\140", "\227\128\142" },
    curly_single = { "\226\128\152" },
    multiparagraph_english = { "\226\128\156" },
    low_high = { "\226\128\158" },
    reversed_guillemets = { "\194\187" },
    same_double = { "\226\128\157" },
}

local INLINE_CLOSE_CHARS = {
    curly_double = { "\226\128\157" },
    straight_double = { '"' },
    guillemets = { "\194\187" },
    cjk_brackets = { "\227\128\141", "\227\128\143" },
    low_high = { "\226\128\156", "\226\128\157" },
    reversed_guillemets = { "\194\171" },
    same_double = { "\226\128\157" },
    -- curly_single closing U+2019 is checked via hasClosingCurlySingleQuote()
    -- so contractions like don’t / it’s never trigger wasted scans.
}

local QUOTE_KEYS = {
    "curly_double",
    "straight_double",
    "guillemets",
    "cjk_brackets",
    "curly_single",
    "quotation_dash",
    "multiparagraph_english",
    "low_high",
    "reversed_guillemets",
    "same_double",
}

local INLINE_QUOTE_KEYS = {
    "curly_double",
    "straight_double",
    "guillemets",
    "cjk_brackets",
    "curly_single",
    "multiparagraph_english",
    "low_high",
    "reversed_guillemets",
    "same_double",
}

DialogueFinder.QUOTE_KEYS = QUOTE_KEYS
DialogueFinder.QUOTE_PATTERNS = QUOTE_PATTERNS

function DialogueFinder:new(o)
    o = o or {}
    setmetatable(o, self)
    o:invalidate()
    return o
end

function DialogueFinder:invalidate()
    self._layout_key = nil
    self._cached_doc = nil
    self._page_boxes = {}
    self._page_order = {}
    self._scanned_pages = {}
    self._carryover = {}
    self._page_spans = {}
    self._prefetched = {}
    self._eof_from = {}
    self._prefetch_order = {}
    self._scroll_pos = nil
    self._scroll_boxes = nil
    self._scroll_spans = nil
    self._scroll_win_top = nil
    self._scroll_win_bottom = nil
    self._short_quote_cache = {}
end

local function buildPatternsAndKey(quote_cfg)
    if type(quote_cfg) ~= "table" then
        return nil, nil, nil, nil
    end
    local inline_parts = {}
    local dash_pattern = nil
    local mp_straight_pattern = nil
    local key_parts = {}
    for i = 1, #QUOTE_KEYS do
        local k = QUOTE_KEYS[i]
        if quote_cfg[k] then
            if k == "multiparagraph_english" then
                inline_parts[#inline_parts + 1] = MULTIPARAGRAPH_CURLY_PATTERN
                mp_straight_pattern = MULTIPARAGRAPH_STRAIGHT_PATTERN
            elseif k == "quotation_dash" then
                dash_pattern = QUOTE_PATTERNS[k]
            else
                inline_parts[#inline_parts + 1] = QUOTE_PATTERNS[k]
            end
            key_parts[i] = "1"
        else
            key_parts[i] = "0"
        end
    end
    if #inline_parts == 0 and not dash_pattern and not mp_straight_pattern then
        return nil, nil, nil, nil
    end
    local inline_pattern = #inline_parts > 0 and table.concat(inline_parts, "|") or nil
    return inline_pattern, dash_pattern, mp_straight_pattern, table.concat(key_parts)
end

local function hasWindowStack()
    return UIManager
        and UIManager.isWidgetShown
        and UIManager._window_stack
        and #UIManager._window_stack > 0
end

local function isDragSelectionActive(ui)
    local hl = ui.highlight
    if hl and (hl.hold_pos or hl.select_mode) then
        return true
    end
    -- D-pad / non-touch keyboard selection
    if ui.keyselection and ui.keyselection.isActive and ui.keyselection:isActive() then
        return true
    end
    return false
end

local function isSelectionOrSearchActive(ui)
    if isDragSelectionActive(ui) then
        return true
    end

    local hl = ui.highlight
    if hl and hl.selected_text then
        if hasWindowStack() then
            if hl.highlight_dialog and UIManager:isWidgetShown(hl.highlight_dialog) then
                return true
            end
            -- Dictionary lookup closes highlight_dialog with keep_highlight=true while
            -- leaving CREngine's selection alive behind the dictionary popup.
            if UIManager.getTopmostVisibleWidget
                and ui.view
                and ui.view.dialog
                and UIManager:getTopmostVisibleWidget() ~= ui.view.dialog
            then
                return true
            end
        else
            return true
        end
    end

    local search = ui.search
    if search then
        if search.search_dialog then
            -- ReaderSearch does not nil self.search_dialog on close, so check
            -- UIManager's window stack when running inside KOReader.
            if hasWindowStack() then
                if UIManager:isWidgetShown(search.search_dialog) then
                    return true
                end
            else
                return true
            end
        end
        -- Find-All gotoResultsItem displays a local navigation dialog over ReaderView
        -- while keeping the matched text selected in CREngine.
        if search.findall_results ~= nil
            and hasWindowStack()
            and UIManager.getTopmostVisibleWidget
            and ui.view
            and ui.view.dialog
            and UIManager:getTopmostVisibleWidget() ~= ui.view.dialog
        then
            return true
        end
    end
    return false
end

local INLINE_WRAPPER_TAGS = {
    a = true,
    b = true,
    cite = true,
    em = true,
    i = true,
    q = true,
    small = true,
    span = true,
    strong = true,
    sub = true,
    sup = true,
    u = true,
}

local function isMidParagraphStart(pos0)
    if type(pos0) ~= "string" or pos0 == "" then
        return true
    end
    local offset = pos0:match("%.([0-9]+)$")
    if offset and tonumber(offset) > 0 then
        return true
    end
    local text_idx = pos0:match("text%(%)%[(%d+)%]%.0$")
    if text_idx and tonumber(text_idx) > 1 then
        return true
    end
    local parent_tag = pos0:match("/([a-zA-Z]+)%[?%d*%]?/text%(%)%[?%d*%]?%.0$")
    if parent_tag and INLINE_WRAPPER_TAGS[parent_tag:lower()] then
        return true
    end
    return false
end

local function getVisiblePageText(raw_doc, ui, view)
    if not raw_doc.getTextFromPositions then
        return nil, nil -- cannot pre-filter; caller falls back conservatively
    end
    local w = (view and view.dimen and view.dimen.w) or (ui.dimen and ui.dimen.w) or 0
    local h = (view and view.dimen and view.dimen.h) or (ui.dimen and ui.dimen.h) or 0
    if w <= 0 or h <= 0 then
        return nil, nil
    end
    -- cre.cpp:getTextFromPositions unconditionally calls tv->selectRange(r) even when
    -- drawSelection=false, so always clearSelection() immediately afterward.
    local ok, text_range = pcall(raw_doc.getTextFromPositions, raw_doc, 0, 0, w, h, false, false)
    pcall(raw_doc.clearSelection, raw_doc)
    if not ok or type(text_range) ~= "table" or type(text_range.text) ~= "string" then
        return nil, nil
    end
    return text_range.text, text_range.pos0
end

local function skipLeadingHorizontalSpace(s, pos, limit)
    while pos <= limit do
        local b1 = s:byte(pos)
        if b1 == 32 or b1 == 9 then -- ' ', '\t'
            pos = pos + 1
        elseif b1 == 194 and pos + 1 <= limit and s:byte(pos + 1) == 160 then
            -- U+00A0 NBSP
            pos = pos + 2
        elseif b1 == 226 and pos + 2 <= limit and s:byte(pos + 1) == 128 then
            local b3 = s:byte(pos + 2)
            if (b3 >= 128 and b3 <= 138) or b3 == 175 then
                -- U+2000..U+200A, U+202F narrow NBSP
                pos = pos + 3
            else
                break
            end
        elseif b1 == 227 and pos + 2 <= limit
            and s:byte(pos + 1) == 128 and s:byte(pos + 2) == 128
        then
            -- U+3000 ideographic space
            pos = pos + 3
        elseif b1 == 239 and pos + 2 <= limit
            and s:byte(pos + 1) == 187 and s:byte(pos + 2) == 191
        then
            -- U+FEFF BOM
            pos = pos + 3
        else
            break
        end
    end
    return pos
end

local function hasQuotationDashLine(text)
    if not text:find("\226\128\148", 1, true) and not text:find("\226\128\149", 1, true) then
        return false
    end
    local len = #text
    local pos = 1
    while pos <= len do
        local nl = text:find("[\r\n]", pos)
        local line_end = nl and (nl - 1) or len
        local i = skipLeadingHorizontalSpace(text, pos, line_end)
        if i + 2 <= line_end then
            local b1, b2, b3 = text:byte(i, i + 2)
            if b1 == 226 and b2 == 128 and (b3 == 148 or b3 == 149) then
                -- Advance past any consecutive quotation dashes and horizontal spaces;
                -- reject bare dashes / scene breaks with no non-dash text after them.
                i = i + 3
                while i <= line_end do
                    i = skipLeadingHorizontalSpace(text, i, line_end)
                    if i + 2 <= line_end then
                        local d1, d2, d3 = text:byte(i, i + 2)
                        if d1 == 226 and d2 == 128 and (d3 == 148 or d3 == 149) then
                            i = i + 3
                        else
                            break
                        end
                    else
                        break
                    end
                end
                if i <= line_end then
                    return true
                end
            end
        end
        if not nl then
            break
        end
        pos = nl + 1
    end
    return false
end

local function hasUnclosedStraightQuoteLine(text)
    if not text:find('"', 1, true) then
        return false
    end
    local len = #text
    local pos = 1
    while pos <= len do
        local nl = text:find("[\r\n]", pos)
        local line_end = nl and (nl - 1) or len
        local i = skipLeadingHorizontalSpace(text, pos, line_end)
        if i < line_end and text:byte(i) == 34 then -- leading '"' with at least 1 char after
            local next_q = text:find('"', i + 1, true)
            if not next_q or next_q > line_end then
                return true
            end
        end
        if not nl then
            break
        end
        pos = nl + 1
    end
    return false
end

-- Check whether U+2019 (’) appears in a closing-quote position (followed by
-- end-of-string, whitespace, or closing punctuation) rather than inside a
-- contraction/apostrophe like don’t, it’s, O’Connor, or ’twas.
local function hasClosingCurlySingleQuote(text)
    local len = #text
    local search_from = 1
    while search_from <= len do
        local s, e = text:find("\226\128\153", search_from, true)
        if not s then
            return false
        end
        local nxt = e + 1
        if nxt > len then
            return true
        end
        local b1 = text:byte(nxt)
        -- Whitespace or ASCII closing punctuation: . , ; : ! ? ) ] } "
        if b1 == 32 or b1 == 9 or b1 == 10 or b1 == 13
            or b1 == 46 or b1 == 44 or b1 == 59 or b1 == 58
            or b1 == 33 or b1 == 63 or b1 == 41 or b1 == 93 or b1 == 125 or b1 == 34
        then
            return true
        end
        -- UTF-8 NBSP (U+00A0) or closing guillemet (»)
        if b1 == 194 and nxt + 1 <= len then
            local b2 = text:byte(nxt + 1)
            if b2 == 160 or b2 == 187 then
                return true
            end
        elseif b1 == 226 and nxt + 2 <= len and text:byte(nxt + 1) == 128 then
            local b3 = text:byte(nxt + 2)
            -- Unicode spaces U+2000..U+200A, U+202F; en-dash (–), em-dash (—),
            -- closing double quote (”), ellipsis (…)
            if (b3 >= 128 and b3 <= 138)
                or b3 == 147 or b3 == 148 or b3 == 157 or b3 == 166 or b3 == 175
            then
                return true
            end
        elseif b1 == 227 and nxt + 2 <= len
            and text:byte(nxt + 1) == 128 and text:byte(nxt + 2) == 128
        then
            -- U+3000 ideographic space
            return true
        end
        search_from = e + 1
    end
    return false
end

local function isInlineOverlapFree(quote_cfg, text)
    if type(text) == "string" then
        if quote_cfg.straight_double and text:find('"', 1, true) then
            return false
        end
        if quote_cfg.curly_single and text:find("\226\128\152", 1, true) then
            return false
        end
        -- Same-sided ”...” is symmetric, so offs++ yields overlapping matches.
        if quote_cfg.same_double and text:find("\226\128\157", 1, true) then
            return false
        end
        local groups = 0
        if (quote_cfg.curly_double or quote_cfg.multiparagraph_english)
            and text:find("\226\128\156", 1, true)
        then
            groups = groups + 1
        end
        if quote_cfg.guillemets and text:find("\194\171", 1, true) then
            groups = groups + 1
        end
        if quote_cfg.low_high and text:find("\226\128\158", 1, true) then
            groups = groups + 1
        end
        if quote_cfg.reversed_guillemets and text:find("\194\187", 1, true) then
            groups = groups + 1
        end
        if quote_cfg.cjk_brackets then
            if text:find("\227\128\140", 1, true) then
                groups = groups + 1
            end
            if text:find("\227\128\142", 1, true) then
                groups = groups + 1
            end
        end
        return groups <= 1
    end
    -- No visible text available: check conservatively from quote_cfg alone.
    if quote_cfg.straight_double or quote_cfg.curly_single or quote_cfg.same_double then
        return false
    end
    local groups = 0
    if quote_cfg.curly_double or quote_cfg.multiparagraph_english then
        groups = groups + 1
    end
    if quote_cfg.guillemets then
        groups = groups + 1
    end
    if quote_cfg.low_high then
        groups = groups + 1
    end
    if quote_cfg.reversed_guillemets then
        groups = groups + 1
    end
    if quote_cfg.cjk_brackets then
        -- 「...」 and 『...』 can nest inside one another
        groups = groups + 2
    end
    return groups <= 1
end

local function analyzeVisibleText(text, quote_cfg)
    if text == nil then
        return {
            inline_open = true,
            inline_close = true,
            dash_line = quote_cfg.quotation_dash and true or false,
            mp_straight_line = quote_cfg.multiparagraph_english and true or false,
            inline_overlap_free = isInlineOverlapFree(quote_cfg, nil),
        }
    end
    if text == "" then
        return {
            inline_open = false,
            inline_close = false,
            dash_line = false,
            mp_straight_line = false,
            inline_overlap_free = true,
        }
    end

    local inline_open = false
    local inline_close = false
    for i = 1, #INLINE_QUOTE_KEYS do
        local k = INLINE_QUOTE_KEYS[i]
        if quote_cfg[k] then
            if not inline_open then
                local opens = INLINE_OPEN_CHARS[k]
                if opens then
                    for j = 1, #opens do
                        if text:find(opens[j], 1, true) then
                            inline_open = true
                            break
                        end
                    end
                end
            end
            if not inline_close then
                local closes = INLINE_CLOSE_CHARS[k]
                if closes then
                    for j = 1, #closes do
                        if text:find(closes[j], 1, true) then
                            inline_close = true
                            break
                        end
                    end
                elseif k == "curly_single" and hasClosingCurlySingleQuote(text) then
                    inline_close = true
                end
            end
            if inline_open and inline_close then
                break
            end
        end
    end

    local dash_line = quote_cfg.quotation_dash and hasQuotationDashLine(text) or false
    local mp_straight_line = quote_cfg.multiparagraph_english and hasUnclosedStraightQuoteLine(text) or false

    return {
        inline_open = inline_open,
        inline_close = inline_close,
        dash_line = dash_line,
        mp_straight_line = mp_straight_line,
        inline_overlap_free = isInlineOverlapFree(quote_cfg, text),
    }
end

local function safeFindText(raw_doc, pattern, origin, reverse)
    local ok, res = pcall(
        raw_doc.findText,
        raw_doc,
        pattern,
        origin,
        reverse,
        false, -- case_insensitive
        true,  -- regex
        MAX_HITS,
        SEARCH_FLAGS
    )
    -- Always clear CREngine's internal selection and regex error state
    -- immediately, bypassing CreDocument's add_buffer_trash wrapper.
    pcall(raw_doc.clearSelection, raw_doc)
    local regex_err = false
    if raw_doc.getAndClearRegexSearchError then
        local ok_err, code = pcall(raw_doc.getAndClearRegexSearchError, raw_doc)
        if ok_err and type(code) == "number" and code ~= 0 then
            regex_err = true
            logger.warn("DialogueFinder: regex search error code:", code)
        end
    end
    if not ok or regex_err then
        if not ok then
            logger.warn("DialogueFinder: raw findText failed:", res)
        end
        return nil, false
    end
    return res, true
end

--- Filter overlapping matches produced by CREngine's `offs++` regex loop.
-- In `crengine/src/lvtinydom.cpp`, `findTextEnhanced` advances by 1 character
-- after each match instead of jumping to `endpos`. For symmetric delimiters
-- like straight quotes `"..."`, `"Hello," she said. "Goodbye."` yields a
-- spurious middle match `" she said. "` starting at the first quote's closing
-- delimiter. Sorting in document order and dropping any range whose `start`
-- precedes the previous accepted range's `end` eliminates those overlaps while
-- keeping truly adjacent quotes `"A""B"` (`cur.start == prev.end`).
local function filterOverlappingRanges(raw_doc, ranges)
    if #ranges <= 1 or not raw_doc.compareXPointers then
        return ranges
    end

    -- CreDocument:compareXPointers(xp1, xp2) returns:
    --   1 if xp1 < xp2 (xp2 is after xp1)
    --  -1 if xp1 > xp2 (xp2 is before xp1)
    --   0 if equal
    local function compareXP(xp1, xp2)
        local ok, cmp = pcall(raw_doc.compareXPointers, raw_doc, xp1, xp2)
        if ok and cmp ~= nil then
            return cmp
        end
        return nil
    end

    table.sort(ranges, function(a, b)
        local cmp_s = compareXP(a.start, b.start)
        if cmp_s == 1 then
            return true
        elseif cmp_s == -1 then
            return false
        end
        -- Tie-break equal starts by longer span first (a.end > b.end => cmp == -1)
        local cmp_e = compareXP(a["end"], b["end"])
        if cmp_e == -1 then
            return true
        elseif cmp_e == 1 then
            return false
        end
        return a.start < b.start
    end)

    local accepted = { ranges[1] }
    local prev_end = ranges[1]["end"]
    for i = 2, #ranges do
        local cur = ranges[i]
        local cmp = compareXP(prev_end, cur.start)
        -- Keep when cur.start >= prev_end (cmp == 1 or cmp == 0), or if comparison failed
        if cmp == nil or cmp >= 0 then
            accepted[#accepted + 1] = cur
            prev_end = cur["end"]
        end
    end
    return accepted
end

local function getRangePages(raw_doc, r_start, r_end)
    if not r_start or not r_end then
        return nil, nil
    end
    local ok1, p0 = pcall(raw_doc.getPageFromXPointer, raw_doc, r_start)
    local ok2, p1 = pcall(raw_doc.getPageFromXPointer, raw_doc, r_end)
    if not ok1 or not ok2 or not p0 or not p1 then
        return nil, nil
    end
    if p0 > p1 then
        return p1, p0
    end
    return p0, p1
end

local function rangeOverlapsScrollView(raw_doc, r_start, r_end, view_top, view_bottom)
    local ok1, y0 = pcall(raw_doc.getPosFromXPointer, raw_doc, r_start)
    local ok2, y1 = pcall(raw_doc.getPosFromXPointer, raw_doc, r_end)
    if not ok1 or not ok2 or not y0 or not y1 then
        return false
    end
    if y0 > y1 then
        y0, y1 = y1, y0
    end
    -- Expand view_top slightly because getPosFromXPointer returns the line's top Y,
    -- which can be slightly above view_top while the lower half of the line is visible.
    local top_limit = math.max(0, view_top - SCROLL_TOP_MARGIN)
    return y0 <= view_bottom and y1 >= top_limit
end

local function mergeLineBoxes(boxes)
    if #boxes <= 1 then
        return boxes
    end

    -- Cluster boxes into visual lines based on vertical overlap (>= 50% of
    -- the shorter box's height), so slight baseline shifts (e.g. italics or
    -- superscripts) stay on the same line without mixing adjacent lines.
    table.sort(boxes, function(a, b)
        local cy_a = a.y + a.h * 0.5
        local cy_b = b.y + b.h * 0.5
        if cy_a ~= cy_b then
            return cy_a < cy_b
        end
        return a.x < b.x
    end)

    local lines = {}
    for i = 1, #boxes do
        local box = boxes[i]
        local placed = false
        for j = #lines, 1, -1 do
            local line = lines[j]
            local overlap_y = math.min(line.y1, box.y + box.h) - math.max(line.y0, box.y)
            local min_h = math.min(line.y1 - line.y0, box.h)
            if min_h > 0 and overlap_y >= min_h * 0.5 then
                line.boxes[#line.boxes + 1] = box
                if box.y < line.y0 then line.y0 = box.y end
                if box.y + box.h > line.y1 then line.y1 = box.y + box.h end
                placed = true
                break
            end
        end
        if not placed then
            lines[#lines + 1] = {
                y0 = box.y,
                y1 = box.y + box.h,
                boxes = { box },
            }
        end
    end

    local merged = {}
    for i = 1, #lines do
        local line_boxes = lines[i].boxes
        table.sort(line_boxes, function(a, b)
            return a.x < b.x
        end)

        local curr = {
            x = line_boxes[1].x,
            y = line_boxes[1].y,
            w = line_boxes[1].w,
            h = line_boxes[1].h,
        }
        for j = 2, #line_boxes do
            local nxt = line_boxes[j]
            local min_h = math.min(curr.h, nxt.h)
            local gap = nxt.x - (curr.x + curr.w)
            local max_gap = math.max(2, math.floor(min_h * 0.25))
            if gap <= max_gap then
                local x0 = math.min(curr.x, nxt.x)
                local y0 = math.min(curr.y, nxt.y)
                local x1 = math.max(curr.x + curr.w, nxt.x + nxt.w)
                local y1 = math.max(curr.y + curr.h, nxt.y + nxt.h)
                curr.x = x0
                curr.y = y0
                curr.w = x1 - x0
                curr.h = y1 - y0
            else
                merged[#merged + 1] = curr
                curr = {
                    x = nxt.x,
                    y = nxt.y,
                    w = nxt.w,
                    h = nxt.h,
                }
            end
        end
        merged[#merged + 1] = curr
    end

    table.sort(merged, function(a, b)
        if a.y ~= b.y then
            return a.y < b.y
        end
        return a.x < b.x
    end)

    return merged
end

-- Delimiters recognised by the optional short-quote filter. A span is only a
-- candidate when it both opens and closes with one of these, so paragraph-style
-- matches (quotation dash, unclosed multi-paragraph quotes) and CJK brackets
-- (which have no spaces to count words by) are never filtered.
local SHORT_QUOTE_OPENERS = {
    '"',
    "\226\128\156", -- “
    "\226\128\157", -- ”
    "\226\128\158", -- „
    "\226\128\152", -- ‘
    "\194\171",      -- «
    "\194\187",      -- »
}
local SHORT_QUOTE_CLOSERS = {
    '"',
    "\226\128\157", -- ”
    "\226\128\156", -- “
    "\226\128\153", -- ’
    "\194\187",      -- »
    "\194\171",      -- «
}
-- Punctuation that marks a quote as speech rather than a scare quote or title:
-- ASCII . , ! ? ; : plus ellipsis, em dash and en dash.
local SPEECH_PUNCT_UTF8 = { "\226\128\166", "\226\128\148", "\226\128\147" }
local SHORT_QUOTE_MAX_INNER_BYTES = 120

local function matchDelimiter(text, list, at_end)
    for i = 1, #list do
        local d = list[i]
        local n = #d
        if #text > n then
            if at_end then
                if text:sub(-n) == d then
                    return n
                end
            elseif text:sub(1, n) == d then
                return n
            end
        end
    end
    return nil
end

--- True when `text` is a delimited quote of at most `max_words` words that
-- contains no speech punctuation, e.g. a scare quote (“so-called”) or a title
-- (“The Raven”). Real short replies like “No.” or “Wait—” keep their
-- punctuation inside the quotes and are not matched.
local function isShortNonSpeechQuote(text, max_words)
    if type(text) ~= "string" or text == "" then
        return false
    end
    local open_len = matchDelimiter(text, SHORT_QUOTE_OPENERS, false)
    if not open_len then
        return false
    end
    local close_len = matchDelimiter(text, SHORT_QUOTE_CLOSERS, true)
    if not close_len or open_len + close_len >= #text then
        return false
    end
    local inner = text:sub(open_len + 1, #text - close_len)
    if #inner > SHORT_QUOTE_MAX_INNER_BYTES then
        return false
    end
    if inner:find("[%.,!%?;:]") then
        return false
    end
    for i = 1, #SPEECH_PUNCT_UTF8 do
        if inner:find(SPEECH_PUNCT_UTF8[i], 1, true) then
            return false
        end
    end
    local words = 0
    for _ in inner:gmatch("%S+") do
        words = words + 1
        if words > max_words then
            return false
        end
    end
    return words > 0
end

DialogueFinder.isShortNonSpeechQuote = isShortNonSpeechQuote

--- Drop short, punctuation-free quotes (scare quotes, titles) from `ranges`.
-- Results are cached per span for the current layout.
function DialogueFinder:_filterShortQuotes(raw_doc, ranges, max_words)
    if not max_words or max_words <= 0 or #ranges == 0 or not raw_doc.getTextFromXPointers then
        return ranges
    end
    local cache = self._short_quote_cache
    local out = {}
    for i = 1, #ranges do
        local r = ranges[i]
        local key = r.start .. "\0" .. r["end"]
        local drop = cache[key]
        if drop == nil then
            local ok, text = pcall(raw_doc.getTextFromXPointers, raw_doc, r.start, r["end"], false, false)
            drop = ok and isShortNonSpeechQuote(text, max_words) or false
            cache[key] = drop
        end
        if not drop then
            out[#out + 1] = r
        end
    end
    -- getTextFromXPointers may leave a CREngine selection behind.
    pcall(raw_doc.clearSelection, raw_doc)
    return out
end

local function extractBoxesForRanges(raw_doc, ranges)
    local raw_boxes = {}
    for i = 1, #ranges do
        local r = ranges[i]
        local ok, word_boxes = pcall(raw_doc.getWordBoxesFromPositions, raw_doc, r.start, r["end"], true)
        if ok and word_boxes then
            for j = 1, #word_boxes do
                local b = word_boxes[j]
                local w = b.x1 - b.x0
                local h = b.y1 - b.y0
                if w > 0 and h > 0 then
                    raw_boxes[#raw_boxes + 1] = {
                        x = b.x0,
                        y = b.y0,
                        w = w,
                        h = h,
                    }
                end
            end
        end
    end
    return mergeLineBoxes(raw_boxes)
end

function DialogueFinder:_recordCarryover(span, from_page)
    local end_page = span.end_page
    if not end_page or end_page <= from_page then
        return
    end
    local limit = math.min(end_page, from_page + MAX_CARRYOVER_PAGES)
    for p = from_page + 1, limit do
        local list = self._carryover[p]
        if not list then
            list = {}
            self._carryover[p] = list
        end
        local key = span.start .. "\0" .. span["end"]
        local dup = false
        for i = 1, #list do
            if list[i].start .. "\0" .. list[i]["end"] == key then
                dup = true
                break
            end
        end
        if not dup then
            list[#list + 1] = span
        end
    end
end

function DialogueFinder:_trackPrefetchPage(pass_id, page)
    local prefetched = self._prefetched[pass_id]
    if not prefetched then
        prefetched = {}
        self._prefetched[pass_id] = prefetched
    end
    if prefetched[page] then
        return
    end
    prefetched[page] = true
    local order = self._prefetch_order[pass_id]
    if not order then
        order = {}
        self._prefetch_order[pass_id] = order
    end
    order[#order + 1] = page
    if #order > MAX_CACHED_PAGES then
        local evict = table.remove(order, 1)
        prefetched[evict] = nil
        local spans_by_page = self._page_spans[pass_id]
        if spans_by_page then
            spans_by_page[evict] = nil
        end
    end
end

function DialogueFinder:_isPassPrefetched(pass_id, cur_page, max_visible_page)
    local eof_from = self._eof_from[pass_id]
    local prefetched = self._prefetched[pass_id]
    for p = cur_page, max_visible_page do
        if not (prefetched and prefetched[p]) and not (eof_from and p >= eof_from) then
            return false
        end
    end
    return true
end

function DialogueFinder:_recordLookahead(pass_id, parsed_spans, raw_count, ok, cur_page, max_visible_page, max_start_page)
    if not ok then
        return
    end
    -- Zero matches returned cleanly means CREngine scanned all the way to EOF
    -- with no hits from cur_page onward.
    if raw_count == 0 then
        local prev_eof = self._eof_from[pass_id]
        if not prev_eof or cur_page < prev_eof then
            self._eof_from[pass_id] = cur_page
        end
        return
    end
    -- If CREngine hit MAX_HITS, results may be truncated mid-page; never mark
    -- subsequent pages as completely prefetched.
    if raw_count >= MAX_HITS then
        return
    end
    -- CREngine processes blocks in document order and only stops forward
    -- findText after a match past searchHeightCheckStartY (rc.bottom + 1)
    -- pushes currentTextY > firstFoundTextY + 2 * pageHeight. Therefore every
    -- page strictly before max_start_page was completely scanned.
    if not max_start_page or max_start_page <= max_visible_page then
        return
    end
    local prefetch_end = math.min(max_start_page - 1, cur_page + MAX_CACHED_PAGES)
    if prefetch_end < cur_page then
        return
    end

    local spans_by_page = self._page_spans[pass_id]
    if not spans_by_page then
        spans_by_page = {}
        self._page_spans[pass_id] = spans_by_page
    end
    for p = cur_page, prefetch_end do
        spans_by_page[p] = nil
    end

    for i = 1, #parsed_spans do
        local span = parsed_spans[i]
        local p_from = math.max(cur_page, span.start_page)
        local p_to = math.min(span.end_page, span.start_page + MAX_CARRYOVER_PAGES, prefetch_end)
        for p = p_from, p_to do
            local list = spans_by_page[p]
            if not list then
                list = {}
                spans_by_page[p] = list
            end
            list[#list + 1] = span
        end
    end

    for p = cur_page, prefetch_end do
        self:_trackPrefetchPage(pass_id, p)
    end
end

function DialogueFinder:_storePageCache(page, boxes)
    if self._page_boxes[page] == nil then
        self._page_order[#self._page_order + 1] = page
        if #self._page_order > MAX_CACHED_PAGES then
            local evict = table.remove(self._page_order, 1)
            self._page_boxes[evict] = nil
            self._scanned_pages[evict] = nil
            self._carryover[evict] = nil
            if evict > 1 then
                self._scanned_pages[evict - 1] = nil
            end
        end
    end
    self._page_boxes[page] = boxes
end

--- Return merged screen boxes for dialogue on the current page or scroll view.
-- @param opts table|nil { short_quote_max_words = number|nil } (nil or 0 disables the filter)
function DialogueFinder:getBoxesForCurrentPage(ui, view, quote_cfg, opts)
    if not ui or not ui.document then
        return {}
    end
    local doc = ui.document
    local raw_doc = doc._document
    if not raw_doc
        or not raw_doc.findText
        or not raw_doc.clearSelection
        or not raw_doc.getWordBoxesFromPositions
    then
        return {}
    end

    if isDragSelectionActive(ui) then
        return {}
    end

    local inline_pattern, dash_pattern, mp_straight_pattern, cfg_key = buildPatternsAndKey(quote_cfg)
    if not inline_pattern and not dash_pattern and not mp_straight_pattern then
        return {}
    end

    local view_mode = (view and view.view_mode)
        or (doc._view_mode == doc.SCROLL_VIEW_MODE and "scroll" or "page")
    local visible_pages = (doc.getVisiblePageCount and doc:getVisiblePageCount()) or 1
    local render_hash = (doc.getDocumentRenderingHash and doc:getDocumentRenderingHash(true)) or 0
    local partial_rerenders = (doc.getPartialRerenderingsCount and doc:getPartialRerenderingsCount()) or 0
    local short_max_words = opts and tonumber(opts.short_quote_max_words) or 0
    local layout_key = tostring(render_hash)
        .. "|" .. tostring(partial_rerenders)
        .. "|" .. tostring(view_mode)
        .. "|" .. tostring(visible_pages)
        .. "|" .. cfg_key
        .. "|" .. tostring(short_max_words)

    if self._cached_doc ~= doc or self._layout_key ~= layout_key then
        self:invalidate()
        self._cached_doc = doc
        self._layout_key = layout_key
    end

    local cur_page = (raw_doc.getCurrentPage and raw_doc:getCurrentPage())
        or (doc.getCurrentPage and doc:getCurrentPage())
    if not cur_page then
        return {}
    end

    local is_scroll = (view_mode == "scroll")

    -- Scroll view mode: defer regex scans during active panning and reuse
    -- the ~3-page XPointer span window returned by CREngine's findText.
    if is_scroll then
        if UIManager and UIManager.currently_scrolling then
            return self._scroll_boxes or {}
        end

        local cur_pos = (raw_doc.getCurrentPos and raw_doc:getCurrentPos())
            or (doc.getCurrentPos and doc:getCurrentPos())
        if cur_pos and self._scroll_pos == cur_pos and self._scroll_boxes ~= nil then
            return self._scroll_boxes
        end

        local view_h = (view and view.dimen and view.dimen.h)
            or (ui.dimen and ui.dimen.h)
            or 0
        local view_top = cur_pos or 0
        local view_bottom = view_top + view_h

        local need_rescan = self._scroll_spans == nil
            or self._scroll_win_top == nil
            or self._scroll_win_bottom == nil
            or view_top < self._scroll_win_top
            or view_bottom > self._scroll_win_bottom

        if need_rescan then
            if isSelectionOrSearchActive(ui) then
                return self._scroll_boxes or {}
            end
            local page_text, page_pos0 = getVisiblePageText(raw_doc, ui, view)
            local info = analyzeVisibleText(page_text, quote_cfg)
            local mid_para = (page_text ~= nil and page_text ~= "" and isMidParagraphStart(page_pos0))
            local run_inline_fwd = inline_pattern ~= nil and (info.inline_open or info.inline_close)
            local run_inline_back = run_inline_fwd or (inline_pattern ~= nil and mid_para)
            local run_dash_fwd = dash_pattern ~= nil and info.dash_line
            local run_dash_back = run_dash_fwd or (dash_pattern ~= nil and mid_para)
            local run_mp_straight_fwd = mp_straight_pattern ~= nil and info.mp_straight_line
            local run_mp_straight_back = run_mp_straight_fwd or (mp_straight_pattern ~= nil and mid_para)

            if not run_inline_fwd and not run_inline_back
                and not run_dash_fwd and not run_dash_back
                and not run_mp_straight_fwd and not run_mp_straight_back
            then
                self._scroll_pos = cur_pos
                self._scroll_boxes = {}
                return {}
            end

            local seen = {}
            local all_spans = {}
            local all_passes_clean = true
            local function runScrollPass(pattern, origin, reverse)
                local results, ok = safeFindText(raw_doc, pattern, origin, reverse)
                if not ok or (results and #results >= MAX_HITS) then
                    all_passes_clean = false
                end
                if not results then return end
                for i = 1, #results do
                    local r = results[i]
                    local r_start, r_end = r["start"], r["end"]
                    if r_start and r_end then
                        local key = r_start .. "\0" .. r_end
                        if not seen[key] then
                            seen[key] = true
                            all_spans[#all_spans + 1] = {
                                start = r_start,
                                ["end"] = r_end,
                            }
                        end
                    end
                end
            end

            if inline_pattern ~= nil then
                if run_inline_fwd then
                    runScrollPass(inline_pattern, 0, false)
                else
                    all_passes_clean = false
                end
                if run_inline_back then
                    runScrollPass(inline_pattern, 1, true)
                else
                    all_passes_clean = false
                end
            end
            if dash_pattern ~= nil then
                if run_dash_fwd then
                    runScrollPass(dash_pattern, 0, false)
                else
                    all_passes_clean = false
                end
                if run_dash_back then
                    runScrollPass(dash_pattern, 1, true)
                else
                    all_passes_clean = false
                end
            end
            if mp_straight_pattern ~= nil then
                if run_mp_straight_fwd then
                    runScrollPass(mp_straight_pattern, 0, false)
                else
                    all_passes_clean = false
                end
                if run_mp_straight_back then
                    runScrollPass(mp_straight_pattern, 1, true)
                else
                    all_passes_clean = false
                end
            end

            self._scroll_spans = filterOverlappingRanges(raw_doc, all_spans)
            if all_passes_clean then
                self._scroll_win_top = math.max(0, view_top - view_h)
                self._scroll_win_bottom = view_bottom + view_h
            else
                self._scroll_win_top = view_top
                self._scroll_win_bottom = view_bottom
            end
        end

        local visible_ranges = {}
        local spans = self._scroll_spans or {}
        for i = 1, #spans do
            local r = spans[i]
            local overlaps
            if view_h > 0 and raw_doc.getPosFromXPointer then
                overlaps = rangeOverlapsScrollView(raw_doc, r.start, r["end"], view_top, view_bottom)
            else
                local p0, p1 = getRangePages(raw_doc, r.start, r["end"])
                overlaps = p0 and p1 and p0 <= cur_page and p1 >= cur_page
            end
            if overlaps then
                visible_ranges[#visible_ranges + 1] = r
            end
        end

        visible_ranges = self:_filterShortQuotes(raw_doc, visible_ranges, short_max_words)
        local boxes = extractBoxesForRanges(raw_doc, visible_ranges)
        self._scroll_pos = cur_pos
        self._scroll_boxes = boxes
        return boxes
    end

    -- Page view mode (1-page or 2-page).
    if self._page_boxes[cur_page] ~= nil then
        return self._page_boxes[cur_page]
    end

    if isSelectionOrSearchActive(ui) then
        return {}
    end

    -- In 2-page mode with two.visible.as.one.page.number = 1, both halves share
    -- cur_page; getVisiblePageNumberCount() returns 1 rather than 2.
    local visible_page_nums = (doc.getVisiblePageNumberCount and doc:getVisiblePageNumberCount()) or 1
    local max_visible_page = cur_page + math.max(1, visible_page_nums) - 1

    local carried = self._carryover[cur_page]
    local has_carryover = carried and #carried > 0

    local inline_prefetched = (inline_pattern == nil)
        or self:_isPassPrefetched("inline", cur_page, max_visible_page)
    local dash_prefetched = (dash_pattern == nil)
        or self:_isPassPrefetched("dash", cur_page, max_visible_page)
    local mp_straight_prefetched = (mp_straight_pattern == nil)
        or self:_isPassPrefetched("mp_straight", cur_page, max_visible_page)
    local need_backward_check = (cur_page > 1 and not self._scanned_pages[cur_page - 1])

    -- Only query visible page text when at least one enabled pass is not already
    -- prefetched or a backward scan may be needed (e.g. random page jump).
    local page_text = nil
    local page_pos0 = nil
    local info = nil
    if (not inline_prefetched)
        or (not dash_prefetched)
        or (not mp_straight_prefetched)
        or need_backward_check
    then
        page_text, page_pos0 = getVisiblePageText(raw_doc, ui, view)
        info = analyzeVisibleText(page_text, quote_cfg)
    end

    local seen = {}
    local candidate_ranges = {}
    local passes_with_matches = 0
    local single_pass_id = nil
    local used_carryover = false
    local ran_backward = false
    local ran_backward_inline = false
    local mid_para = (page_text ~= nil and page_text ~= "" and isMidParagraphStart(page_pos0))

    -- Prepare prefix spans entering cur_page from cur_page - 1 so overlapping
    -- symmetric quotes (e.g. straight "...") are filtered with the true opening
    -- span present before bucketing lookahead pages.
    local inline_prefix_spans = nil
    if cur_page > 1 and inline_pattern and not inline_prefetched then
        if self._scanned_pages[cur_page - 1] then
            if has_carryover then
                inline_prefix_spans = carried
            end
        elseif info and (info.inline_open or info.inline_close or mid_para) then
            local bwd_res = safeFindText(raw_doc, inline_pattern, 1, true)
            ran_backward_inline = true
            if bwd_res and #bwd_res > 0 then
                inline_prefix_spans = {}
                for i = 1, #bwd_res do
                    local r = bwd_res[i]
                    local r_start, r_end = r["start"], r["end"]
                    if r_start and r_end then
                        local p0, p1 = getRangePages(raw_doc, r_start, r_end)
                        if p0 and p1 and p0 <= max_visible_page and p1 >= cur_page then
                            inline_prefix_spans[#inline_prefix_spans + 1] = {
                                start = r_start,
                                ["end"] = r_end,
                                start_page = p0,
                                end_page = p1,
                            }
                            ran_backward = true
                        end
                    end
                end
            end
        end
    end

    local function collectRange(r_start, r_end, p0, p1)
        if not r_start or not r_end then
            return false
        end
        if not p0 or not p1 then
            p0, p1 = getRangePages(raw_doc, r_start, r_end)
        end
        if not p0 or not p1 then
            return false
        end
        if p0 <= max_visible_page and p1 >= cur_page then
            local key = r_start .. "\0" .. r_end
            if not seen[key] then
                seen[key] = true
                candidate_ranges[#candidate_ranges + 1] = {
                    start = r_start,
                    ["end"] = r_end,
                    start_page = p0,
                    end_page = p1,
                }
                return true
            end
        end
        return false
    end

    local function runOrReuseForwardPass(pass_id, pattern, is_prefetched, should_scan)
        if not pattern then
            return
        end
        local before = #candidate_ranges
        if is_prefetched then
            local spans_by_page = self._page_spans[pass_id]
            if spans_by_page then
                for p = cur_page, max_visible_page do
                    local list = spans_by_page[p]
                    if list then
                        for i = 1, #list do
                            local span = list[i]
                            collectRange(span.start, span["end"], span.start_page, span.end_page)
                        end
                    end
                end
            end
        elseif should_scan then
            local res, ok = safeFindText(raw_doc, pattern, 0, false)
            local raw_count = res and #res or 0
            local parsed_spans = {}
            local parsed_seen = {}
            local max_start_page = nil
            if res then
                for i = 1, raw_count do
                    local r = res[i]
                    local r_start, r_end = r["start"], r["end"]
                    if r_start and r_end then
                        local p0, p1 = getRangePages(raw_doc, r_start, r_end)
                        if p0 and p1 then
                            if not max_start_page or p0 > max_start_page then
                                max_start_page = p0
                            end
                            local key = r_start .. "\0" .. r_end
                            if not parsed_seen[key] then
                                parsed_seen[key] = true
                                local span = {
                                    start = r_start,
                                    ["end"] = r_end,
                                    start_page = p0,
                                    end_page = p1,
                                }
                                parsed_spans[#parsed_spans + 1] = span
                            end
                        end
                    end
                end
            end
            -- Filter overlapping offs++ / multi-style spans across the full lookahead
            -- window BEFORE bucketing into _page_spans, merging any carryover/backward
            -- spans entering cur_page first so mid-block straight-quote parity is preserved.
            local spans_to_cache = parsed_spans
            if pass_id == "inline" and #parsed_spans > 0 and not isInlineOverlapFree(quote_cfg, nil) then
                if inline_prefix_spans and #inline_prefix_spans > 0 then
                    local to_filter = {}
                    for i = 1, #inline_prefix_spans do
                        local sp = inline_prefix_spans[i]
                        local key = sp.start .. "\0" .. sp["end"]
                        if not parsed_seen[key] then
                            parsed_seen[key] = true
                            to_filter[#to_filter + 1] = sp
                        end
                    end
                    for i = 1, #parsed_spans do
                        to_filter[#to_filter + 1] = parsed_spans[i]
                    end
                    spans_to_cache = filterOverlappingRanges(raw_doc, to_filter)
                elseif #parsed_spans > 1 then
                    spans_to_cache = filterOverlappingRanges(raw_doc, parsed_spans)
                end
            end
            for i = 1, #spans_to_cache do
                local span = spans_to_cache[i]
                if span.start_page <= max_visible_page and span.end_page >= cur_page then
                    collectRange(span.start, span["end"], span.start_page, span.end_page)
                end
            end
            self:_recordLookahead(pass_id, spans_to_cache, raw_count, ok, cur_page, max_visible_page, max_start_page)
        end
        if #candidate_ranges > before then
            passes_with_matches = passes_with_matches + 1
            single_pass_id = pass_id
        end
    end

    -- 1. Forward scan (or prefetched lookahead reuse) per enabled pass.
    runOrReuseForwardPass("inline", inline_pattern, inline_prefetched, info and info.inline_open)
    runOrReuseForwardPass("dash", dash_pattern, dash_prefetched, info and info.dash_line)
    runOrReuseForwardPass("mp_straight", mp_straight_pattern, mp_straight_prefetched, info and info.mp_straight_line)

    -- 2. Handle quotes that started on a previous page and continue onto cur_page.
    if cur_page > 1 then
        if self._scanned_pages[cur_page - 1] then
            if has_carryover then
                for i = 1, #carried do
                    local span = carried[i]
                    if collectRange(span.start, span["end"], span.start_page, span.end_page) then
                        used_carryover = true
                    end
                end
            end
        elseif info then
            local function collectBackward(res)
                if not res then return end
                for i = 1, #res do
                    local r = res[i]
                    if collectRange(r["start"], r["end"]) then
                        ran_backward = true
                    end
                end
            end
            if ran_backward_inline then
                if inline_prefix_spans then
                    for i = 1, #inline_prefix_spans do
                        local span = inline_prefix_spans[i]
                        collectRange(span.start, span["end"], span.start_page, span.end_page)
                    end
                end
            elseif inline_pattern and (info.inline_open or info.inline_close or mid_para) then
                collectBackward(safeFindText(raw_doc, inline_pattern, 1, true))
            end
            if dash_pattern and (info.dash_line or mid_para) then
                collectBackward(safeFindText(raw_doc, dash_pattern, 1, true))
            end
            if mp_straight_pattern and (info.mp_straight_line or mid_para) then
                collectBackward(safeFindText(raw_doc, mp_straight_pattern, 1, true))
            end
        end
    end

    if #candidate_ranges == 0 then
        for p = cur_page, max_visible_page do
            self._scanned_pages[p] = true
        end
        self:_storePageCache(cur_page, {})
        return {}
    end

    -- Skip O(M log M) compareXPointers overlap filtering when provably impossible
    -- for candidate_ranges to overlap (single non-overlapping pass, no carryover,
    -- no backward scan, and no symmetric/multi-style nesting).
    local skip_overlap = (#candidate_ranges <= 1)
    if not skip_overlap and not used_carryover and not ran_backward and passes_with_matches <= 1 then
        if single_pass_id == "dash" or single_pass_id == "mp_straight" then
            skip_overlap = true
        elseif single_pass_id == "inline" then
            local overlap_free
            if info ~= nil then
                overlap_free = info.inline_overlap_free
            else
                overlap_free = isInlineOverlapFree(quote_cfg, nil)
            end
            if overlap_free then
                skip_overlap = true
            end
        end
    end

    local matched_ranges = skip_overlap and candidate_ranges
        or filterOverlappingRanges(raw_doc, candidate_ranges)
    -- Short-quote filtering runs after overlap filtering so quote pairing for
    -- symmetric delimiters is decided with every match present.
    matched_ranges = self:_filterShortQuotes(raw_doc, matched_ranges, short_max_words)
    for i = 1, #matched_ranges do
        local span = matched_ranges[i]
        if span.end_page and span.end_page > cur_page then
            self:_recordCarryover(span, cur_page)
        end
    end

    for p = cur_page, max_visible_page do
        self._scanned_pages[p] = true
    end

    local boxes = extractBoxesForRanges(raw_doc, matched_ranges)
    self:_storePageCache(cur_page, boxes)
    return boxes
end

return DialogueFinder
