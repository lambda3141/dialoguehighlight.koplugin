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
local MAX_HITS = 2048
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
    curly_single = "\226\128\152(?:[^\226\128\152\226\128\153]|\226\128\153(?=[^\\s.,;:!?\\)\\]\226\128\166\226\128\148\226\128\147]))+\226\128\153",
    -- Paragraph-leading em-dash (U+2014 —) or horizontal bar (U+2015 ―) with text
    quotation_dash = "^[^\\S\\r\\n]*[\226\128\148\226\128\149][ \\t\194\160\226\128\137\226\128\175\226\128\148\226\128\149]*[^\\s\226\128\148\226\128\149][^\\r\\n]*$",
    -- Unclosed U+201C “ (paragraph-start or mid-paragraph, e.g. after a dialogue tag)
    -- or paragraph-opening straight " with no closing quote in that paragraph
    multiparagraph_english = '\226\128\156[^\226\128\156\226\128\157\\r\\n]+$|^[^\\S\\r\\n]*"[^"\\r\\n]+$',
}

-- Split patterns for multiparagraph_english so the asymmetric curly opening quote
-- runs in the inline pass (matching both paragraph-start and mid-paragraph unclosed
-- quotes like “Hello,” she says. “Long speech...) while the symmetric straight quote
-- remains strictly ^-anchored at offset 0 of each rendered block.
local MULTIPARAGRAPH_CURLY_PATTERN = "\226\128\156[^\226\128\156\226\128\157\\r\\n]+$"
local MULTIPARAGRAPH_STRAIGHT_PATTERN = '^[^\\S\\r\\n]*"[^"\\r\\n]+$'

-- Literal quote characters per style used for fast visible-text pre-filtering
-- before invoking CREngine's full-document regex search.
local QUOTE_CHARS = {
    curly_double = { "\226\128\156", "\226\128\157" },
    straight_double = { '"' },
    guillemets = { "\194\171", "\194\187" },
    cjk_brackets = { "\227\128\140", "\227\128\141", "\227\128\142", "\227\128\143" },
    curly_single = { "\226\128\152", "\226\128\153" },
    quotation_dash = { "\226\128\148", "\226\128\149" },
    multiparagraph_english = { "\226\128\156", '"' },
}

local QUOTE_KEYS = {
    "curly_double",
    "straight_double",
    "guillemets",
    "cjk_brackets",
    "curly_single",
    "quotation_dash",
    "multiparagraph_english",
}

local ANCHORED_QUOTE_KEYS = {
    quotation_dash = true,
    multiparagraph_english = true,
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
    self._scroll_pos = nil
    self._scroll_boxes = nil
    self._scroll_spans = nil
    self._scroll_win_top = nil
    self._scroll_win_bottom = nil
end

local function buildPatternsAndKey(quote_cfg)
    if type(quote_cfg) ~= "table" then
        return nil, nil, nil
    end
    local inline_parts = {}
    local anchored_parts = {}
    local key_parts = {}
    for i = 1, #QUOTE_KEYS do
        local k = QUOTE_KEYS[i]
        if quote_cfg[k] then
            if k == "multiparagraph_english" then
                inline_parts[#inline_parts + 1] = MULTIPARAGRAPH_CURLY_PATTERN
                anchored_parts[#anchored_parts + 1] = MULTIPARAGRAPH_STRAIGHT_PATTERN
            elseif ANCHORED_QUOTE_KEYS[k] then
                anchored_parts[#anchored_parts + 1] = QUOTE_PATTERNS[k]
            else
                inline_parts[#inline_parts + 1] = QUOTE_PATTERNS[k]
            end
            key_parts[i] = "1"
        else
            key_parts[i] = "0"
        end
    end
    if #inline_parts == 0 and #anchored_parts == 0 then
        return nil, nil, nil
    end
    local inline_pattern = #inline_parts > 0 and table.concat(inline_parts, "|") or nil
    local anchored_pattern = nil
    if #anchored_parts == 1 then
        anchored_pattern = anchored_parts[1]
    elseif #anchored_parts > 1 then
        -- Hoist `^` to index 0 so CREngine's `searchPattern[0] == '^'` guard
        -- in lvtinydom.cpp (findRegex / findRegexRev) stays active.
        local bodies = {}
        for i = 1, #anchored_parts do
            bodies[i] = anchored_parts[i]:gsub("^%^", "")
        end
        anchored_pattern = "^(?:" .. table.concat(bodies, "|") .. ")"
    end
    return inline_pattern, anchored_pattern, table.concat(key_parts)
end

local function hasWindowStack()
    return UIManager
        and UIManager.isWidgetShown
        and UIManager._window_stack
        and #UIManager._window_stack > 0
end

local function isSelectionOrSearchActive(ui)
    local hl = ui.highlight
    if hl then
        if hl.hold_pos or hl.select_mode then
            return true
        end
        -- Tapping '...' on an existing highlight leaves hl.selected_text non-nil
        -- even after dismissal; only treat it as active while its dialog is shown.
        if hl.selected_text then
            if hasWindowStack() then
                if hl.highlight_dialog and UIManager:isWidgetShown(hl.highlight_dialog) then
                    return true
                end
            else
                return true
            end
        end
    end

    -- D-pad / non-touch keyboard selection
    if ui.keyselection and ui.keyselection.isActive and ui.keyselection:isActive() then
        return true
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

local function visibleScreenHasQuoteChar(raw_doc, ui, view, quote_cfg)
    if not raw_doc.getTextFromPositions then
        return true -- cannot pre-filter; fall back to scanning
    end
    local w = (view and view.dimen and view.dimen.w) or (ui.dimen and ui.dimen.w) or 0
    local h = (view and view.dimen and view.dimen.h) or (ui.dimen and ui.dimen.h) or 0
    if w <= 0 or h <= 0 then
        return true
    end
    -- drawSelection=false, drawSegmentedSelection=false leaves CREngine selection untouched
    local ok, text_range = pcall(raw_doc.getTextFromPositions, raw_doc, 0, 0, w, h, false, false)
    if not ok or type(text_range) ~= "table" or type(text_range.text) ~= "string" then
        return true
    end
    local text = text_range.text
    if text == "" then
        return false
    end
    for i = 1, #QUOTE_KEYS do
        local k = QUOTE_KEYS[i]
        if quote_cfg[k] then
            local chars = QUOTE_CHARS[k]
            for j = 1, #chars do
                if text:find(chars[j], 1, true) then
                    return true
                end
            end
        end
    end
    return false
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
    if raw_doc.getAndClearRegexSearchError then
        pcall(raw_doc.getAndClearRegexSearchError, raw_doc)
    end
    if not ok then
        logger.warn("DialogueFinder: raw findText failed:", res)
        return nil
    end
    return res
end

local function findPatterns(raw_doc, inline_pattern, anchored_pattern, origin, reverse, on_results)
    if inline_pattern then
        on_results(safeFindText(raw_doc, inline_pattern, origin, reverse))
    end
    if anchored_pattern then
        on_results(safeFindText(raw_doc, anchored_pattern, origin, reverse))
    end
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

function DialogueFinder:_storePageCache(page, boxes)
    if self._page_boxes[page] == nil then
        self._page_order[#self._page_order + 1] = page
        if #self._page_order > MAX_CACHED_PAGES then
            local evict = table.remove(self._page_order, 1)
            self._page_boxes[evict] = nil
            self._scanned_pages[evict] = nil
            self._carryover[evict] = nil
        end
    end
    self._page_boxes[page] = boxes
end

function DialogueFinder:getBoxesForCurrentPage(ui, view, quote_cfg)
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

    if isSelectionOrSearchActive(ui) then
        return {}
    end

    local inline_pattern, anchored_pattern, cfg_key = buildPatternsAndKey(quote_cfg)
    if not inline_pattern and not anchored_pattern then
        return {}
    end

    local view_mode = (view and view.view_mode)
        or (doc._view_mode == doc.SCROLL_VIEW_MODE and "scroll" or "page")
    local visible_pages = (doc.getVisiblePageCount and doc:getVisiblePageCount()) or 1
    local render_hash = (doc.getDocumentRenderingHash and doc:getDocumentRenderingHash(true)) or 0
    local partial_rerenders = (doc.getPartialRerenderingsCount and doc:getPartialRerenderingsCount()) or 0
    local layout_key = tostring(render_hash)
        .. "|" .. tostring(partial_rerenders)
        .. "|" .. tostring(view_mode)
        .. "|" .. tostring(visible_pages)
        .. "|" .. cfg_key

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
            if not visibleScreenHasQuoteChar(raw_doc, ui, view, quote_cfg) then
                self._scroll_pos = cur_pos
                self._scroll_boxes = {}
                return {}
            end

            local seen = {}
            local all_spans = {}
            local function collectRaw(results)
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

            findPatterns(raw_doc, inline_pattern, anchored_pattern, 0, false, collectRaw)
            findPatterns(raw_doc, inline_pattern, anchored_pattern, 1, true, collectRaw)

            self._scroll_spans = filterOverlappingRanges(raw_doc, all_spans)
            self._scroll_win_top = math.max(0, view_top - view_h)
            self._scroll_win_bottom = view_bottom + view_h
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

        local boxes = extractBoxesForRanges(raw_doc, visible_ranges)
        self._scroll_pos = cur_pos
        self._scroll_boxes = boxes
        return boxes
    end

    -- Page view mode (1-page or 2-page).
    if self._page_boxes[cur_page] ~= nil then
        return self._page_boxes[cur_page]
    end

    -- In 2-page mode with two.visible.as.one.page.number = 1, both halves share
    -- cur_page; getVisiblePageNumberCount() returns 1 rather than 2.
    local visible_page_nums = (doc.getVisiblePageNumberCount and doc:getVisiblePageNumberCount()) or 1
    local max_visible_page = cur_page + math.max(1, visible_page_nums) - 1

    local carried = self._carryover[cur_page]
    local has_carryover = carried and #carried > 0
    local screen_has_quotes = visibleScreenHasQuoteChar(raw_doc, ui, view, quote_cfg)

    -- Skip expensive whole-document regex search when the visible page has no
    -- enabled quote characters and no active cross-page carryover.
    if not screen_has_quotes and not has_carryover then
        for p = cur_page, max_visible_page do
            self._scanned_pages[p] = true
        end
        self:_storePageCache(cur_page, {})
        return {}
    end

    local seen = {}
    local candidate_ranges = {}

    local function collectRange(r_start, r_end, p0, p1)
        if not r_start or not r_end then
            return
        end
        if not p0 or not p1 then
            p0, p1 = getRangePages(raw_doc, r_start, r_end)
        end
        if not p0 or not p1 then
            return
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
            end
        end
    end

    local function collectResults(res)
        if not res then return end
        for i = 1, #res do
            local r = res[i]
            collectRange(r["start"], r["end"])
        end
    end

    -- 1. Forward scan starting on the current page (only when quote chars exist on screen).
    if screen_has_quotes then
        findPatterns(raw_doc, inline_pattern, anchored_pattern, 0, false, collectResults)
    end

    -- 2. Handle quotes that started on a previous page and continue onto cur_page.
    if cur_page > 1 then
        if self._scanned_pages[cur_page - 1] then
            if carried then
                for i = 1, #carried do
                    local span = carried[i]
                    collectRange(span.start, span["end"], span.start_page, span.end_page)
                end
            end
        elseif screen_has_quotes then
            findPatterns(raw_doc, inline_pattern, anchored_pattern, 1, true, collectResults)
        end
    end

    -- Filter out overlapping inter-quote matches from CREngine's offs++ loop
    local matched_ranges = filterOverlappingRanges(raw_doc, candidate_ranges)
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
