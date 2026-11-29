local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local LuaSettings = require("luasettings")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

local Screen = Device.screen

local DialogueFinder = require("dialogue_finder")
local DialogueRenderer = require("dialogue_renderer")

local VALID_STYLES = {
    embolden = true,
    shade = true,
    underline = true,
}

local VALID_STRENGTHS = {
    subtle = true,
    medium = true,
    strong = true,
}

local DEFAULT_QUOTES = {
    curly_double = true,
    straight_double = true,
    guillemets = true,
    cjk_brackets = true,
    curly_single = false,
}

local DialogueHighlight = WidgetContainer:extend{
    name = "dialoguehighlight",
    is_doc_only = true,
    settings_file = DataStorage:getSettingsDir() .. "/dialogue_highlight.lua",
}

function DialogueHighlight:isCreDocument()
    return self.ui ~= nil
        and self.ui.rolling ~= nil
        and self.ui.document ~= nil
        and self.ui.document.provider == "crengine"
end

function DialogueHighlight:init()
    self:loadSettings()
    self:onDispatcherRegisterActions()

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    if self:isCreDocument() and self.view then
        self.finder = DialogueFinder:new()
        self.view:registerViewModule("dialogue_highlight", self)
    end
end

function DialogueHighlight:loadSettings()
    self.settings = LuaSettings:open(self.settings_file)
    self.enabled = self.settings:nilOrTrue("enabled")

    local style = self.settings:readSetting("style", "embolden")
    self.style = VALID_STYLES[style] and style or "embolden"

    local strength = self.settings:readSetting("strength", "medium")
    self.strength = VALID_STRENGTHS[strength] and strength or "medium"

    local saved_quotes = self.settings:readSetting("quotes")
    self.quote_cfg = {}
    for key, default_val in pairs(DEFAULT_QUOTES) do
        if type(saved_quotes) == "table" and saved_quotes[key] ~= nil then
            self.quote_cfg[key] = saved_quotes[key] and true or false
        else
            self.quote_cfg[key] = default_val
        end
    end
end

function DialogueHighlight:saveSettings()
    if not self.settings then
        return
    end
    self.settings:saveSetting("enabled", self.enabled)
    self.settings:saveSetting("style", self.style)
    self.settings:saveSetting("strength", self.strength)
    self.settings:saveSetting("quotes", {
        curly_double = self.quote_cfg.curly_double,
        straight_double = self.quote_cfg.straight_double,
        guillemets = self.quote_cfg.guillemets,
        cjk_brackets = self.quote_cfg.cjk_brackets,
        curly_single = self.quote_cfg.curly_single,
    })
    self.settings:flush()
end

function DialogueHighlight:onFlushSettings()
    -- Settings are flushed immediately on user changes so disabling and
    -- deleting plugin settings will not recreate the settings file on close.
end

function DialogueHighlight:invalidateCache()
    if self.finder then
        self.finder:invalidate()
    end
end

function DialogueHighlight:refreshPage()
    if self.view and self.view.dialog then
        UIManager:setDirty(self.view.dialog, "ui")
    elseif self.ui then
        UIManager:setDirty(self.ui, "ui")
    end
end

function DialogueHighlight:onDispatcherRegisterActions()
    Dispatcher:registerAction("toggle_dialogue_highlight", {
        category = "none",
        event = "ToggleDialogueHighlight",
        title = _("Toggle dialogue highlight"),
        reader = true,
    })
end

function DialogueHighlight:onToggleDialogueHighlight()
    if not self:isCreDocument() then
        return
    end
    self.enabled = not self.enabled
    self:saveSettings()
    self:invalidateCache()
    self:refreshPage()
    UIManager:show(Notification:new{
        text = self.enabled and _("Dialogue highlight enabled") or _("Dialogue highlight disabled"),
    })
    return true
end

function DialogueHighlight:setStyle(style)
    if not VALID_STYLES[style] or self.style == style then
        return
    end
    self.style = style
    self:saveSettings()
    self:refreshPage()
end

function DialogueHighlight:setStrength(strength)
    if not VALID_STRENGTHS[strength] or self.strength == strength then
        return
    end
    self.strength = strength
    self:saveSettings()
    self:refreshPage()
end

function DialogueHighlight:toggleQuoteStyle(key)
    if DEFAULT_QUOTES[key] == nil then
        return
    end
    self.quote_cfg[key] = not self.quote_cfg[key]
    self:saveSettings()
    self:invalidateCache()
    self:refreshPage()
end

function DialogueHighlight:addToMainMenu(menu_items)
    local is_cre = function()
        return self:isCreDocument()
    end

    local style_items = {
        {
            text = _("Embolden (e-ink)"),
            radio = true,
            checked_func = function() return self.style == "embolden" end,
            callback = function() self:setStyle("embolden") end,
        },
        {
            text = _("Background shade"),
            radio = true,
            checked_func = function() return self.style == "shade" end,
            callback = function() self:setStyle("shade") end,
        },
        {
            text = _("Underline"),
            radio = true,
            checked_func = function() return self.style == "underline" end,
            callback = function() self:setStyle("underline") end,
        },
    }

    local strength_items = {
        {
            text = _("Subtle"),
            radio = true,
            checked_func = function() return self.strength == "subtle" end,
            callback = function() self:setStrength("subtle") end,
        },
        {
            text = _("Medium"),
            radio = true,
            checked_func = function() return self.strength == "medium" end,
            callback = function() self:setStrength("medium") end,
        },
        {
            text = _("Strong"),
            radio = true,
            checked_func = function() return self.strength == "strong" end,
            callback = function() self:setStrength("strong") end,
        },
    }

    local quote_items = {
        {
            text = _("Curly double (“…”)"),
            checked_func = function() return self.quote_cfg.curly_double end,
            callback = function() self:toggleQuoteStyle("curly_double") end,
        },
        {
            text = _("Straight double (\"…\")"),
            checked_func = function() return self.quote_cfg.straight_double end,
            callback = function() self:toggleQuoteStyle("straight_double") end,
        },
        {
            text = _("Guillemets («…»)"),
            checked_func = function() return self.quote_cfg.guillemets end,
            callback = function() self:toggleQuoteStyle("guillemets") end,
        },
        {
            text = _("CJK brackets (「…」 / 『…』)"),
            checked_func = function() return self.quote_cfg.cjk_brackets end,
            callback = function() self:toggleQuoteStyle("cjk_brackets") end,
        },
        {
            text = _("Curly single (‘…’)"),
            checked_func = function() return self.quote_cfg.curly_single end,
            callback = function() self:toggleQuoteStyle("curly_single") end,
        },
    }

    menu_items.dialogue_highlight = {
        text = _("Dialogue highlight"),
        sorting_hint = "tools",
        enabled_func = is_cre,
        sub_item_table = {
            {
                text = _("Enable"),
                checked_func = function() return self.enabled end,
                callback = function()
                    self.enabled = not self.enabled
                    self:saveSettings()
                    self:invalidateCache()
                    self:refreshPage()
                end,
            },
            {
                text = _("Style"),
                sub_item_table = style_items,
            },
            {
                text = _("Strength"),
                sub_item_table = strength_items,
            },
            {
                text = _("Quote styles"),
                sub_item_table = quote_items,
            },
        },
    }
end

local function filterAndClipBoxes(boxes, offset_x, offset_y, max_y, hl_boxes)
    local out = {}
    for i = 1, #boxes do
        local b = boxes[i]
        local bx = b.x + offset_x
        local by = b.y + offset_y
        local bw = b.w
        local bh = b.h

        -- Clip bottom edge above ReaderFooter when visible
        if max_y and by + bh > max_y then
            bh = max_y - by
        end

        if bw > 0 and bh > 0 then
            local segments = { { x = bx, y = by, w = bw, h = bh } }
            if hl_boxes and #hl_boxes > 0 then
                for j = 1, #hl_boxes do
                    local hl = hl_boxes[j]
                    local hr = hl and hl.rect
                    if hr and hr.w and hr.h and hr.w > 0 and hr.h > 0 then
                        local hx0 = hr.x + offset_x
                        local hy0 = hr.y + offset_y
                        local hx1 = hx0 + hr.w
                        local hy1 = hy0 + hr.h
                        local next_segments = {}
                        for k = 1, #segments do
                            local s = segments[k]
                            local sx0, sy0 = s.x, s.y
                            local sx1, sy1 = sx0 + s.w, sy0 + s.h
                            if sy0 < hy1 and sy1 > hy0 and sx0 < hx1 and sx1 > hx0 then
                                -- Horizontally subtract the saved highlight region
                                if sx0 < hx0 then
                                    next_segments[#next_segments + 1] = {
                                        x = sx0,
                                        y = sy0,
                                        w = hx0 - sx0,
                                        h = s.h,
                                    }
                                end
                                if sx1 > hx1 then
                                    next_segments[#next_segments + 1] = {
                                        x = hx1,
                                        y = sy0,
                                        w = sx1 - hx1,
                                        h = s.h,
                                    }
                                end
                            else
                                next_segments[#next_segments + 1] = s
                            end
                        end
                        segments = next_segments
                        if #segments == 0 then
                            break
                        end
                    end
                end
            end
            for k = 1, #segments do
                out[#out + 1] = segments[k]
            end
        end
    end
    return out
end

function DialogueHighlight:paintTo(bb, x, y)
    if not self.enabled or not self.finder or not bb then
        return
    end
    if not self:isCreDocument() then
        return
    end
    -- Skip offscreen thumbnails (ReaderThumbnail allocates full-screen buffers for CREngine)
    if Screen and Screen.bb and bb ~= Screen.bb then
        return
    end
    if self.ui and self.ui.dimen then
        if bb:getWidth() < self.ui.dimen.w or bb:getHeight() < self.ui.dimen.h then
            return
        end
    end

    local ok_find, boxes = pcall(self.finder.getBoxesForCurrentPage, self.finder, self.ui, self.view, self.quote_cfg)
    if not ok_find then
        logger.err("DialogueHighlight: finder failed:", boxes)
        return
    end
    if type(boxes) ~= "table" or #boxes == 0 then
        return
    end

    local offset_x = x or 0
    local offset_y = y or 0
    local max_y = nil
    if self.view and self.view.footer_visible and self.view.footer and self.view.footer.getHeight then
        local fh = self.view.footer:getHeight()
        if fh and fh > 0 then
            max_y = bb:getHeight() - fh
        end
    end
    local hl_boxes = self.view and self.view.highlight and self.view.highlight.visible_boxes
    if offset_x ~= 0 or offset_y ~= 0 or max_y ~= nil or (hl_boxes and #hl_boxes > 0) then
        boxes = filterAndClipBoxes(boxes, offset_x, offset_y, max_y, hl_boxes)
        if #boxes == 0 then
            return
        end
    end

    local ok_render, err = pcall(DialogueRenderer.renderBoxes, bb, boxes, self.style, self.strength)
    if not ok_render then
        logger.err("DialogueHighlight: renderer failed:", err)
    end
end

-- Invalidate cached page boxes whenever layout, typography, view mode, or document changes.
function DialogueHighlight:onUpdatePos()
    self:invalidateCache()
end

function DialogueHighlight:onDocumentRerendered()
    self:invalidateCache()
end

function DialogueHighlight:onDocumentPartiallyRerendered()
    self:invalidateCache()
end

function DialogueHighlight:onSetDimensions()
    self:invalidateCache()
end

function DialogueHighlight:onRestoreDimensions()
    self:invalidateCache()
end

function DialogueHighlight:onSetVisiblePages()
    self:invalidateCache()
end

function DialogueHighlight:onSetStatusLine()
    self:invalidateCache()
end

function DialogueHighlight:onChangeViewMode()
    self:invalidateCache()
end

function DialogueHighlight:onRenderingModeUpdate()
    self:invalidateCache()
end

function DialogueHighlight:onColorRenderingUpdate()
    self:invalidateCache()
end

function DialogueHighlight:onToggleHideNonlinear()
    self:invalidateCache()
end

function DialogueHighlight:onCloseDocument()
    self:invalidateCache()
end

return DialogueHighlight
