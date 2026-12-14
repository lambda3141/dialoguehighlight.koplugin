--[[--
QuoteDetector: guesses which dialogue quote conventions a book uses by
sampling text from pages spread across the document and counting quote marks.

`analyzeText` is a pure function (string in, quote config out) so it can be
tested without CREngine. `sampleDocumentText` reads page text through the raw
CREngine document, like DialogueFinder, so KOReader's render buffer is never
invalidated.
]]

local QuoteDetector = {}

-- Minimum number of occurrences before a convention counts as present.
local MIN_HITS = 4
local DEFAULT_SAMPLE_PAGES = 20

local LDQUO = "\226\128\156" -- U+201C “
local RDQUO = "\226\128\157" -- U+201D ”
local BDQUO = "\226\128\158" -- U+201E „
local LSQUO = "\226\128\152" -- U+2018 ‘
local LAQUO = "\194\171"     -- U+00AB «
local RAQUO = "\194\187"     -- U+00BB »
local CJK_OPEN_1 = "\227\128\140" -- U+300C 「
local CJK_OPEN_2 = "\227\128\142" -- U+300E 『
local EMDASH = "\226\128\148" -- U+2014 —
local HORBAR = "\226\128\149" -- U+2015 ―

local function countPlain(s, needle)
    local n = 0
    local pos = 1
    while true do
        local a, b = s:find(needle, pos, true)
        if not a then
            return n
        end
        n = n + 1
        pos = b + 1
    end
end

--- Strip leading horizontal whitespace (ASCII, NBSP, U+2000..U+200A, U+202F, U+3000).
local function stripLeading(line)
    local pos = 1
    local len = #line
    while pos <= len do
        local b1 = line:byte(pos)
        if b1 == 32 or b1 == 9 then
            pos = pos + 1
        elseif b1 == 194 and line:byte(pos + 1) == 160 then
            pos = pos + 2
        elseif b1 == 226 and line:byte(pos + 1) == 128 then
            local b3 = line:byte(pos + 2)
            if b3 and ((b3 >= 128 and b3 <= 138) or b3 == 175) then
                pos = pos + 3
            else
                break
            end
        elseif b1 == 227 and line:byte(pos + 1) == 128 and line:byte(pos + 2) == 128 then
            pos = pos + 3
        else
            break
        end
    end
    return line:sub(pos)
end

local function startsWith(s, prefix)
    return s:sub(1, #prefix) == prefix
end

--- Count quote marks and paragraph-level patterns in `text`.
-- @treturn table raw counts, exposed for tests and the result summary
function QuoteDetector.countEvidence(text)
    local ev = {
        ldquo = 0, rdquo = 0, bdquo = 0, lsquo = 0,
        laquo = 0, raquo = 0, straight = 0, cjk = 0,
        dash_lines = 0, guillemet_forward = 0, guillemet_reversed = 0,
        unclosed_curly = 0, unclosed_straight = 0,
    }
    if type(text) ~= "string" or text == "" then
        return ev
    end

    ev.ldquo = countPlain(text, LDQUO)
    ev.rdquo = countPlain(text, RDQUO)
    ev.bdquo = countPlain(text, BDQUO)
    ev.lsquo = countPlain(text, LSQUO)
    ev.laquo = countPlain(text, LAQUO)
    ev.raquo = countPlain(text, RAQUO)
    ev.straight = countPlain(text, '"')
    ev.cjk = countPlain(text, CJK_OPEN_1) + countPlain(text, CJK_OPEN_2)

    for raw_line in text:gmatch("[^\r\n]+") do
        local line = stripLeading(raw_line)
        if line ~= "" then
            -- Paragraph-leading quotation dash followed by text (not a bare scene break).
            if startsWith(line, EMDASH) or startsWith(line, HORBAR) then
                local rest = stripLeading(line:sub(4))
                if rest ~= "" and not startsWith(rest, EMDASH) and not startsWith(rest, HORBAR) then
                    ev.dash_lines = ev.dash_lines + 1
                end
            end

            -- Guillemet orientation: whichever guillemet opens the paragraph's first pair.
            local first_l = line:find(LAQUO, 1, true)
            local first_r = line:find(RAQUO, 1, true)
            if first_l and (not first_r or first_l < first_r) then
                ev.guillemet_forward = ev.guillemet_forward + 1
            elseif first_r and (not first_l or first_r < first_l) then
                -- A paragraph that starts »…« is reversed; a lone » after « is not.
                if line:find(LAQUO, first_r + 2, true) then
                    ev.guillemet_reversed = ev.guillemet_reversed + 1
                end
            end

            -- Paragraph whose last curly double quote is an unclosed opener.
            local last_open, last_close = nil, nil
            local p = 1
            while true do
                local a = line:find(LDQUO, p, true)
                if not a then break end
                last_open = a
                p = a + 3
            end
            p = 1
            while true do
                local a = line:find(RDQUO, p, true)
                if not a then break end
                last_close = a
                p = a + 3
            end
            if last_open and (not last_close or last_close < last_open) then
                ev.unclosed_curly = ev.unclosed_curly + 1
            end

            -- Paragraph that opens with a straight quote and has an odd number of them.
            if startsWith(line, '"') and countPlain(line, '"') % 2 == 1 then
                ev.unclosed_straight = ev.unclosed_straight + 1
            end
        end
    end
    return ev
end

--- Turn evidence counts into a quote config, or nil when there is too little to go on.
-- @treturn table|nil quote config with every key set to true/false
function QuoteDetector.decide(ev)
    local cfg = {
        curly_double = false,
        straight_double = false,
        guillemets = false,
        cjk_brackets = false,
        curly_single = false,
        quotation_dash = false,
        multiparagraph_english = false,
        low_high = false,
        reversed_guillemets = false,
        same_double = false,
    }
    local found = false
    local max_curly = math.max(ev.ldquo, ev.rdquo)

    if ev.bdquo >= MIN_HITS and ev.bdquo * 10 >= max_curly * 3 then
        -- German/Czech „…“ or Polish/Hungarian „…”: the curly marks are closers here.
        cfg.low_high = true
        found = true
    elseif ev.rdquo >= MIN_HITS and ev.ldquo * 10 <= ev.rdquo then
        -- Swedish/Finnish ”…”: almost no left double quotes at all.
        cfg.same_double = true
        found = true
    elseif ev.ldquo >= MIN_HITS and ev.rdquo >= MIN_HITS then
        cfg.curly_double = true
        found = true
        if ev.unclosed_curly >= 2 then
            cfg.multiparagraph_english = true
        end
    end

    if ev.laquo + ev.raquo >= MIN_HITS * 2 then
        if ev.guillemet_reversed > ev.guillemet_forward then
            cfg.reversed_guillemets = true
        else
            cfg.guillemets = true
        end
        found = true
    end

    if ev.straight >= MIN_HITS then
        cfg.straight_double = true
        found = true
        if ev.unclosed_straight >= 2 then
            cfg.multiparagraph_english = true
        end
    end

    -- British-style dialogue: opening single quotes outnumber opening doubles.
    if ev.lsquo >= MIN_HITS and ev.lsquo > ev.ldquo then
        cfg.curly_single = true
        found = true
    end

    if ev.cjk >= math.ceil(MIN_HITS / 2) then
        cfg.cjk_brackets = true
        found = true
    end

    if ev.dash_lines >= MIN_HITS then
        cfg.quotation_dash = true
        found = true
    end

    if not found then
        return nil
    end
    return cfg
end

--- Analyze a text sample and return a quote config (or nil) plus the evidence.
function QuoteDetector.analyzeText(text)
    local ev = QuoteDetector.countEvidence(text)
    return QuoteDetector.decide(ev), ev
end

--- Read text from up to `max_pages` pages spread across the book (5%–95%).
-- @param raw_doc CREngine document (`ui.document._document`)
-- @treturn string|nil concatenated sample text
function QuoteDetector.sampleDocumentText(raw_doc, max_pages)
    if not raw_doc
        or not raw_doc.getPages
        or not raw_doc.getPageXPointer
        or not raw_doc.getTextFromXPointers
    then
        return nil
    end
    local ok_n, page_count = pcall(raw_doc.getPages, raw_doc)
    if not ok_n or type(page_count) ~= "number" or page_count < 2 then
        return nil
    end
    max_pages = max_pages or DEFAULT_SAMPLE_PAGES

    local first = math.max(1, math.floor(page_count * 0.05))
    local last = math.max(first, math.min(page_count - 1, math.ceil(page_count * 0.95)))
    local span = last - first
    local n = math.min(max_pages, span + 1)

    local parts = {}
    local seen = {}
    for i = 0, n - 1 do
        local page = first + (n > 1 and math.floor(i * span / (n - 1) + 0.5) or 0)
        if not seen[page] then
            seen[page] = true
            local ok0, xp0 = pcall(raw_doc.getPageXPointer, raw_doc, page)
            local ok1, xp1 = pcall(raw_doc.getPageXPointer, raw_doc, page + 1)
            if ok0 and ok1 and xp0 and xp1 then
                local ok_t, text = pcall(raw_doc.getTextFromXPointers, raw_doc, xp0, xp1, false, false)
                if ok_t and type(text) == "string" and text ~= "" then
                    parts[#parts + 1] = text
                end
            end
        end
    end
    if raw_doc.clearSelection then
        pcall(raw_doc.clearSelection, raw_doc)
    end
    if #parts == 0 then
        return nil
    end
    return table.concat(parts, "\n")
end

--- Sample the document and return a detected quote config (or nil) plus evidence.
function QuoteDetector.detect(raw_doc, max_pages)
    local text = QuoteDetector.sampleDocumentText(raw_doc, max_pages)
    if not text then
        return nil, nil
    end
    return QuoteDetector.analyzeText(text)
end

QuoteDetector.MIN_HITS = MIN_HITS

return QuoteDetector
