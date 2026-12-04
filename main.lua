local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local LuaSettings = require("luasettings")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local Screen = Device.screen

local DialogueFinder = require("dialogue_finder")
local DialogueRenderer = require("dialogue_renderer")

local VALID_STYLES = {
    embolden = true,
    tint = true,
    tint_embolden = true,
    shade = true,
    underline = true,
    dim_narration = true,
    dim_dialogue = true,
}

local STYLE_ORDER = {
    "embolden",
    "tint",
    "tint_embolden",
    "shade",
    "underline",
    "dim_narration",
    "dim_dialogue",
}

local STYLE_LABELS = {
    embolden = _("Embolden (e-ink)"),
    tint = _("Text tint (color)"),
    tint_embolden = _("Text tint + embolden"),
    shade = _("Background shade"),
    underline = _("Underline"),
    dim_narration = _("Dim narration"),
    dim_dialogue = _("Dim dialogue"),
}

local VALID_STRENGTHS = {
    subtle = true,
    medium = true,
    strong = true,
    custom = true,
}

local VALID_COLOR_PRESETS = {
    navy = true,
    warm_brown = true,
    forest_green = true,
    burgundy = true,
    slate = true,
    amber = true,
}

local COLOR_PRESET_LABELS = {
    navy = _("Navy"),
    warm_brown = _("Warm brown"),
    forest_green = _("Forest green"),
    burgundy = _("Burgundy"),
    slate = _("Slate"),
    amber = _("Amber"),
}

local STRENGTH_LABELS = {
    subtle = _("Subtle"),
    medium = _("Medium"),
    strong = _("Strong"),
    custom = _("Custom"),
}

local COLOR_STYLES = {
    tint = true,
    tint_embolden = true,
    shade = true,
    underline = true,
}

local DEFAULT_CUSTOM_GAIN = 1.30
local MIN_CUSTOM_GAIN = 1.00
local MAX_CUSTOM_GAIN = 2.00

local DEFAULT_CUSTOM_SHIFT = 0.60
local MIN_CUSTOM_SHIFT = 0.00
local MAX_CUSTOM_SHIFT = 1.00

local DEFAULT_QUOTES = {
    curly_double = true,
    straight_double = true,
    guillemets = true,
    cjk_brackets = true,
    curly_single = false,
    quotation_dash = false,
    multiparagraph_english = false,
}

local DOC_SETTING_ENABLED = "dialogue_highlight_enabled"
local DOC_SETTING_QUOTES = "dialogue_highlight_quotes"

local function clampNumber(val, min_v, max_v, fallback)
    local n = tonumber(val)
    if not n or n ~= n then
        return fallback
    end
    if n < min_v then
        return min_v
    end
    if n > max_v then
        return max_v
    end
    return n
end

local function normalizeQuoteCfg(saved, fallback)
    local cfg = {}
    local base = type(fallback) == "table" and fallback or DEFAULT_QUOTES
    for key, default_val in pairs(DEFAULT_QUOTES) do
        if type(saved) == "table" and saved[key] ~= nil then
            cfg[key] = saved[key] and true or false
        elseif base[key] ~= nil then
            cfg[key] = base[key] and true or false
        else
            cfg[key] = default_val
        end
    end
    return cfg
end

local function copyQuoteCfg(src)
    local out = {}
    for key, default_val in pairs(DEFAULT_QUOTES) do
        if type(src) == "table" and src[key] ~= nil then
            out[key] = src[key] and true or false
        else
            out[key] = default_val
        end
    end
    return out
end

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
    self.book_enabled_override = nil
    self.book_quote_cfg = nil

    self:loadSettings()
    self:onDispatcherRegisterActions()

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    if self:isCreDocument() and self.view then
        self.finder = DialogueFinder:new()
        self.view:registerViewModule("dialogue_highlight", self)
        self:_installKaleidoDitherHook()
    end
end

function DialogueHighlight:_installKaleidoDitherHook()
    if not self.view or not Device or not Device.hasKaleidoWfm or not Device:hasKaleidoWfm() then
        return
    end
    if self.view._dialogue_highlight_kaleido_hooked then
        return
    end
    local orig_paintTo = self.view.paintTo
    if type(orig_paintTo) ~= "function" then
        return
    end
    local plugin = self
    self.view._dialogue_highlight_kaleido_hooked = true
    self.view.paintTo = function(view_self, bb, x, y)
        plugin._painted_color_this_frame = false
        orig_paintTo(view_self, bb, x, y)
        if plugin._painted_color_this_frame
            and view_self.dialog
            and Screen
            and Screen.isColorEnabled
            and Screen:isColorEnabled()
        then
            view_self.dialog.dithered = true
        end
        plugin._painted_color_this_frame = false
    end
end

function DialogueHighlight:loadSettings()
    self.settings = LuaSettings:open(self.settings_file)
    self.enabled = self.settings:nilOrTrue("enabled")

    local style = self.settings:readSetting("style", "embolden")
    self.style = VALID_STYLES[style] and style or "embolden"

    local strength = self.settings:readSetting("strength", "medium")
    self.strength = VALID_STRENGTHS[strength] and strength or "medium"

    local color_preset = self.settings:readSetting("color_preset", "navy")
    self.color_preset = VALID_COLOR_PRESETS[color_preset] and color_preset or "navy"

    self.custom_gain = clampNumber(
        self.settings:readSetting("custom_gain", DEFAULT_CUSTOM_GAIN),
        MIN_CUSTOM_GAIN,
        MAX_CUSTOM_GAIN,
        DEFAULT_CUSTOM_GAIN
    )
    self.custom_shift = clampNumber(
        self.settings:readSetting("custom_shift", DEFAULT_CUSTOM_SHIFT),
        MIN_CUSTOM_SHIFT,
        MAX_CUSTOM_SHIFT,
        DEFAULT_CUSTOM_SHIFT
    )

    local saved_quotes = self.settings:readSetting("quotes")
    self.quote_cfg = normalizeQuoteCfg(saved_quotes, DEFAULT_QUOTES)
end

function DialogueHighlight:saveSettings()
    if not self.settings then
        return
    end
    self.settings:saveSetting("enabled", self.enabled)
    self.settings:saveSetting("style", self.style)
    self.settings:saveSetting("strength", self.strength)
    self.settings:saveSetting("color_preset", self.color_preset)
    self.settings:saveSetting("custom_gain", self.custom_gain)
    self.settings:saveSetting("custom_shift", self.custom_shift)
    self.settings:saveSetting("quotes", copyQuoteCfg(self.quote_cfg))
    self.settings:flush()
end

function DialogueHighlight:onReadSettings(config)
    local doc_settings = config or (self.ui and self.ui.doc_settings)
    if not doc_settings then
        self.book_enabled_override = nil
        self.book_quote_cfg = nil
        return
    end

    local saved_enabled = doc_settings:readSetting(DOC_SETTING_ENABLED)
    if type(saved_enabled) == "boolean" then
        self.book_enabled_override = saved_enabled
    else
        self.book_enabled_override = nil
    end

    local saved_quotes = doc_settings:readSetting(DOC_SETTING_QUOTES)
    if type(saved_quotes) == "table" then
        self.book_quote_cfg = normalizeQuoteCfg(saved_quotes, self.quote_cfg)
    else
        self.book_quote_cfg = nil
    end

    self:invalidateCache()
end

function DialogueHighlight:syncBookSettings()
    local doc_settings = self.ui and self.ui.doc_settings
    if not doc_settings then
        return
    end

    if self.book_enabled_override ~= nil then
        doc_settings:saveSetting(DOC_SETTING_ENABLED, self.book_enabled_override)
    else
        doc_settings:delSetting(DOC_SETTING_ENABLED)
    end

    if type(self.book_quote_cfg) == "table" then
        doc_settings:saveSetting(DOC_SETTING_QUOTES, copyQuoteCfg(self.book_quote_cfg))
    else
        doc_settings:delSetting(DOC_SETTING_QUOTES)
    end
end

function DialogueHighlight:onSaveSettings()
    self:syncBookSettings()
end

function DialogueHighlight:onFlushSettings()
    -- Global settings are flushed immediately on user changes so disabling and
    -- deleting plugin settings will not recreate the settings file on close.
end

function DialogueHighlight:isEnabled()
    if self.book_enabled_override ~= nil then
        return self.book_enabled_override
    end
    return self.enabled
end

function DialogueHighlight:getEffectiveQuoteCfg()
    if type(self.book_quote_cfg) == "table" then
        return self.book_quote_cfg
    end
    return self.quote_cfg
end

function DialogueHighlight:hasBookOverrides()
    return self.book_enabled_override ~= nil or type(self.book_quote_cfg) == "table"
end

function DialogueHighlight:setBookEnabledOverride(val)
    if val ~= nil and type(val) ~= "boolean" then
        return
    end
    if self.book_enabled_override == val then
        return
    end
    self.book_enabled_override = val
    self:syncBookSettings()
    self:invalidateCache()
    self:refreshPage()
end

function DialogueHighlight:toggleBookQuoteOverride()
    if type(self.book_quote_cfg) == "table" then
        self.book_quote_cfg = nil
    else
        self.book_quote_cfg = copyQuoteCfg(self.quote_cfg)
    end
    self:syncBookSettings()
    self:invalidateCache()
    self:refreshPage()
end

function DialogueHighlight:resetBookOverrides()
    if not self:hasBookOverrides() then
        return
    end
    self.book_enabled_override = nil
    self.book_quote_cfg = nil
    self:syncBookSettings()
    self:invalidateCache()
    self:refreshPage()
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
    Dispatcher:registerAction("cycle_dialogue_highlight_style", {
        category = "none",
        event = "CycleDialogueHighlightStyle",
        title = _("Cycle dialogue highlight style"),
        reader = true,
    })
end

function DialogueHighlight:onToggleDialogueHighlight()
    if not self:isCreDocument() then
        return
    end
    if self.book_enabled_override ~= nil then
        self.book_enabled_override = not self.book_enabled_override
        self:syncBookSettings()
    else
        self.enabled = not self.enabled
        self:saveSettings()
    end
    self:invalidateCache()
    self:refreshPage()
    UIManager:show(Notification:new{
        text = self:isEnabled() and _("Dialogue highlight enabled") or _("Dialogue highlight disabled"),
    })
    return true
end

function DialogueHighlight:onCycleDialogueHighlightStyle()
    if not self:isCreDocument() then
        return
    end
    local next_idx = 1
    for i = 1, #STYLE_ORDER do
        if STYLE_ORDER[i] == self.style then
            next_idx = (i % #STYLE_ORDER) + 1
            break
        end
    end
    local next_style = STYLE_ORDER[next_idx]
    self.style = next_style
    self:saveSettings()
    self:refreshPage()
    UIManager:show(Notification:new{
        text = T(_("Dialogue highlight style: %1"), STYLE_LABELS[next_style] or next_style),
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

function DialogueHighlight:setColorPreset(preset)
    if not VALID_COLOR_PRESETS[preset] or self.color_preset == preset then
        return
    end
    self.color_preset = preset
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

function DialogueHighlight:showCustomStrengthDialog(touchmenu_instance)
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Custom strength"),
        fields = {
            {
                description = T(_("Contrast gain (%1 – %2, default %3)"),
                    string.format("%.2f", MIN_CUSTOM_GAIN),
                    string.format("%.2f", MAX_CUSTOM_GAIN),
                    string.format("%.2f", DEFAULT_CUSTOM_GAIN)),
                input_type = "number",
                text = string.format("%.2f", self.custom_gain),
                hint = string.format("%.2f", DEFAULT_CUSTOM_GAIN),
            },
            {
                description = T(_("Stroke shift (%1 – %2, default %3)"),
                    string.format("%.2f", MIN_CUSTOM_SHIFT),
                    string.format("%.2f", MAX_CUSTOM_SHIFT),
                    string.format("%.2f", DEFAULT_CUSTOM_SHIFT)),
                input_type = "number",
                text = string.format("%.2f", self.custom_shift),
                hint = string.format("%.2f", DEFAULT_CUSTOM_SHIFT),
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Reset"),
                    callback = function()
                        self.custom_gain = DEFAULT_CUSTOM_GAIN
                        self.custom_shift = DEFAULT_CUSTOM_SHIFT
                        self.strength = "custom"
                        self:saveSettings()
                        self:refreshPage()
                        UIManager:close(dialog)
                        if touchmenu_instance then
                            touchmenu_instance:updateItems()
                        end
                    end,
                },
                {
                    text = _("Apply"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        local raw_gain = tonumber(fields[1])
                        local raw_shift = tonumber(fields[2])
                        if not raw_gain or not raw_shift then
                            UIManager:show(Notification:new{
                                text = _("Enter valid numbers for gain and shift."),
                            })
                            return
                        end
                        self.custom_gain = clampNumber(raw_gain, MIN_CUSTOM_GAIN, MAX_CUSTOM_GAIN, DEFAULT_CUSTOM_GAIN)
                        self.custom_shift = clampNumber(raw_shift, MIN_CUSTOM_SHIFT, MAX_CUSTOM_SHIFT, DEFAULT_CUSTOM_SHIFT)
                        self.strength = "custom"
                        self:saveSettings()
                        self:refreshPage()
                        UIManager:close(dialog)
                        if touchmenu_instance then
                            touchmenu_instance:updateItems()
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function DialogueHighlight:toggleQuoteStyle(key)
    if DEFAULT_QUOTES[key] == nil then
        return
    end
    if type(self.book_quote_cfg) == "table" then
        self.book_quote_cfg[key] = not self.book_quote_cfg[key]
        self:syncBookSettings()
    else
        self.quote_cfg[key] = not self.quote_cfg[key]
        self:saveSettings()
    end
    self:invalidateCache()
    self:refreshPage()
end

function DialogueHighlight:addToMainMenu(menu_items)
    local is_cre = function()
        return self:isCreDocument()
    end

    local style_items = {
        {
            text = STYLE_LABELS.embolden,
            radio = true,
            checked_func = function() return self.style == "embolden" end,
            callback = function() self:setStyle("embolden") end,
        },
        {
            text = STYLE_LABELS.tint,
            radio = true,
            checked_func = function() return self.style == "tint" end,
            callback = function() self:setStyle("tint") end,
        },
        {
            text = STYLE_LABELS.tint_embolden,
            radio = true,
            checked_func = function() return self.style == "tint_embolden" end,
            callback = function() self:setStyle("tint_embolden") end,
        },
        {
            text = STYLE_LABELS.shade,
            radio = true,
            checked_func = function() return self.style == "shade" end,
            callback = function() self:setStyle("shade") end,
        },
        {
            text = STYLE_LABELS.underline,
            radio = true,
            checked_func = function() return self.style == "underline" end,
            callback = function() self:setStyle("underline") end,
        },
        {
            text = STYLE_LABELS.dim_narration,
            radio = true,
            checked_func = function() return self.style == "dim_narration" end,
            callback = function() self:setStyle("dim_narration") end,
        },
        {
            text = STYLE_LABELS.dim_dialogue,
            radio = true,
            checked_func = function() return self.style == "dim_dialogue" end,
            callback = function() self:setStyle("dim_dialogue") end,
        },
    }

    local color_preset_items = {
        {
            text = _("Navy"),
            radio = true,
            checked_func = function() return self.color_preset == "navy" end,
            callback = function() self:setColorPreset("navy") end,
        },
        {
            text = _("Warm brown"),
            radio = true,
            checked_func = function() return self.color_preset == "warm_brown" end,
            callback = function() self:setColorPreset("warm_brown") end,
        },
        {
            text = _("Forest green"),
            radio = true,
            checked_func = function() return self.color_preset == "forest_green" end,
            callback = function() self:setColorPreset("forest_green") end,
        },
        {
            text = _("Burgundy"),
            radio = true,
            checked_func = function() return self.color_preset == "burgundy" end,
            callback = function() self:setColorPreset("burgundy") end,
        },
        {
            text = _("Slate"),
            radio = true,
            checked_func = function() return self.color_preset == "slate" end,
            callback = function() self:setColorPreset("slate") end,
        },
        {
            text = _("Amber"),
            radio = true,
            checked_func = function() return self.color_preset == "amber" end,
            callback = function() self:setColorPreset("amber") end,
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
        {
            text_func = function()
                return T(_("Custom… (gain %1, shift %2)"),
                    string.format("%.2f", self.custom_gain),
                    string.format("%.2f", self.custom_shift))
            end,
            radio = true,
            checked_func = function() return self.strength == "custom" end,
            check_callback_updates_menu = true,
            callback = function(touchmenu_instance)
                self:showCustomStrengthDialog(touchmenu_instance)
            end,
        },
    }

    local quote_items = {
        {
            text = _("Curly double (“…”)"),
            checked_func = function() return self:getEffectiveQuoteCfg().curly_double end,
            callback = function() self:toggleQuoteStyle("curly_double") end,
        },
        {
            text = _("Straight double (\"…\")"),
            checked_func = function() return self:getEffectiveQuoteCfg().straight_double end,
            callback = function() self:toggleQuoteStyle("straight_double") end,
        },
        {
            text = _("Guillemets («…»)"),
            checked_func = function() return self:getEffectiveQuoteCfg().guillemets end,
            callback = function() self:toggleQuoteStyle("guillemets") end,
        },
        {
            text = _("CJK brackets (「…」 / 『…』)"),
            checked_func = function() return self:getEffectiveQuoteCfg().cjk_brackets end,
            callback = function() self:toggleQuoteStyle("cjk_brackets") end,
        },
        {
            text = _("Curly single (‘…’)"),
            checked_func = function() return self:getEffectiveQuoteCfg().curly_single end,
            callback = function() self:toggleQuoteStyle("curly_single") end,
        },
        {
            text = _("Quotation dash (— / ―)"),
            checked_func = function() return self:getEffectiveQuoteCfg().quotation_dash end,
            callback = function() self:toggleQuoteStyle("quotation_dash") end,
        },
        {
            text = _("Multi-paragraph English (“…)"),
            checked_func = function() return self:getEffectiveQuoteCfg().multiparagraph_english end,
            callback = function() self:toggleQuoteStyle("multiparagraph_english") end,
        },
    }

    local book_override_items = {
        {
            text = _("Use global enabled setting"),
            radio = true,
            checked_func = function() return self.book_enabled_override == nil end,
            callback = function() self:setBookEnabledOverride(nil) end,
        },
        {
            text = _("Force on for this book"),
            radio = true,
            checked_func = function() return self.book_enabled_override == true end,
            callback = function() self:setBookEnabledOverride(true) end,
        },
        {
            text = _("Force off for this book"),
            radio = true,
            separator = true,
            checked_func = function() return self.book_enabled_override == false end,
            callback = function() self:setBookEnabledOverride(false) end,
        },
        {
            text = _("Override quote styles for this book"),
            separator = true,
            checked_func = function() return type(self.book_quote_cfg) == "table" end,
            check_callback_updates_menu = true,
            callback = function(touchmenu_instance)
                self:toggleBookQuoteOverride()
                if touchmenu_instance then
                    touchmenu_instance:updateItems()
                end
            end,
        },
        {
            text = _("Reset book overrides"),
            keep_menu_open = true,
            enabled_func = function() return self:hasBookOverrides() end,
            callback = function(touchmenu_instance)
                self:resetBookOverrides()
                if touchmenu_instance then
                    touchmenu_instance:updateItems()
                end
            end,
        },
    }

    menu_items.dialogue_highlight = {
        text = _("Dialogue highlight"),
        sorting_hint = "tools",
        enabled_func = is_cre,
        sub_item_table = {
            {
                text_func = function()
                    if self.book_enabled_override == true then
                        return _("Enable (forced on for this book)")
                    elseif self.book_enabled_override == false then
                        return _("Enable (forced off for this book)")
                    end
                    return _("Enable")
                end,
                checked_func = function() return self:isEnabled() end,
                check_callback_updates_menu = true,
                callback = function(touchmenu_instance)
                    if self.book_enabled_override ~= nil then
                        self.book_enabled_override = not self.book_enabled_override
                        self:syncBookSettings()
                    else
                        self.enabled = not self.enabled
                        self:saveSettings()
                    end
                    self:invalidateCache()
                    self:refreshPage()
                    if touchmenu_instance then
                        touchmenu_instance:updateItems()
                    end
                end,
            },
            {
                text_func = function()
                    return T(_("Style: %1"), STYLE_LABELS[self.style] or self.style)
                end,
                sub_item_table = style_items,
            },
            {
                text_func = function()
                    return T(_("Color preset: %1"), COLOR_PRESET_LABELS[self.color_preset] or self.color_preset)
                end,
                enabled_func = function()
                    return Screen ~= nil
                        and Screen.isColorEnabled ~= nil
                        and Screen:isColorEnabled()
                        and COLOR_STYLES[self.style] == true
                end,
                sub_item_table = color_preset_items,
            },
            {
                text_func = function()
                    return T(_("Strength: %1"), STRENGTH_LABELS[self.strength] or self.strength)
                end,
                sub_item_table = strength_items,
            },
            {
                text_func = function()
                    if type(self.book_quote_cfg) == "table" then
                        return _("Quote styles (this book)")
                    end
                    return _("Quote styles")
                end,
                sub_item_table = quote_items,
            },
            {
                text_func = function()
                    if self:hasBookOverrides() then
                        return _("This book (overridden)")
                    end
                    return _("This book")
                end,
                sub_item_table = book_override_items,
            },
        },
    }
end

local function collectProtectBoxes(hl_boxes, offset_x, offset_y, max_y)
    if not hl_boxes or #hl_boxes == 0 then
        return nil
    end
    local out = {}
    for j = 1, #hl_boxes do
        local hl = hl_boxes[j]
        local hr = hl and hl.rect
        if hr and hr.w and hr.h and hr.w > 0 and hr.h > 0 then
            local hx = hr.x + offset_x
            local hy = hr.y + offset_y
            local hw = hr.w
            local hh = hr.h
            if max_y and hy + hh > max_y then
                hh = max_y - hy
            end
            if hw > 0 and hh > 0 then
                out[#out + 1] = { x = hx, y = hy, w = hw, h = hh }
            end
        end
    end
    if #out == 0 then
        return nil
    end
    return out
end

local function computeContentRect(ui, view, bb_w, bb_h, offset_x, offset_y, max_y)
    local left = offset_x
    local top = offset_y
    local right = bb_w
    local bottom = max_y or bb_h

    local doc = ui and ui.document
    local is_scroll = (view and view.view_mode == "scroll")
        or (doc and doc._view_mode ~= nil and doc._view_mode == doc.SCROLL_VIEW_MODE)
    local is_page_mode = not is_scroll

    if doc then
        if doc.getPageMargins then
            local ok_m, margins = pcall(doc.getPageMargins, doc)
            if ok_m and type(margins) == "table" then
                if type(margins.left) == "number" and margins.left > 0 then
                    left = left + margins.left
                end
                if type(margins.right) == "number" and margins.right > 0 then
                    right = right - margins.right
                end
                if is_page_mode then
                    if type(margins.top) == "number" and margins.top > 0 then
                        top = top + margins.top
                    end
                    if type(margins.bottom) == "number" and margins.bottom > 0 then
                        local margin_bottom = bb_h - margins.bottom
                        if margin_bottom < bottom then
                            bottom = margin_bottom
                        end
                    end
                end
            end
        end
        if is_page_mode and doc.getHeaderHeight then
            local ok_h, hh = pcall(doc.getHeaderHeight, doc)
            if ok_h and type(hh) == "number" and hh > 0 then
                top = top + hh
            end
        end
    end

    if left < 0 then left = 0 end
    if top < 0 then top = 0 end
    if right > bb_w then right = bb_w end
    if bottom > bb_h then bottom = bb_h end

    local w = right - left
    local h = bottom - top
    if w <= 0 or h <= 0 then
        return { x = 0, y = 0, w = bb_w, h = max_y or bb_h }
    end
    return { x = left, y = top, w = w, h = h }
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
    if not self:isEnabled() or not self.finder or not bb then
        return
    end
    if not self:isCreDocument() then
        return
    end
    -- Skip offscreen thumbnails (ReaderThumbnail allocates full-screen buffers for CREngine)
    if Screen and Screen.bb and bb ~= Screen.bb then
        return
    end
    local bb_w = bb:getWidth()
    local bb_h = bb:getHeight()
    if self.ui and self.ui.dimen then
        if bb_w < self.ui.dimen.w or bb_h < self.ui.dimen.h then
            return
        end
    end

    local quote_cfg = self:getEffectiveQuoteCfg()
    local ok_find, boxes = pcall(self.finder.getBoxesForCurrentPage, self.finder, self.ui, self.view, quote_cfg)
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
            max_y = bb_h - fh
        end
    end

    local hl_boxes = self.view
        and self.view.highlight_visible ~= false
        and self.view.highlight
        and self.view.highlight.visible_boxes
    local protect_boxes = nil
    local content_rect = nil
    if self.style == "dim_narration" then
        protect_boxes = collectProtectBoxes(hl_boxes, offset_x, offset_y, max_y)
        content_rect = computeContentRect(self.ui, self.view, bb_w, bb_h, offset_x, offset_y, max_y)
    end

    -- For dim_narration, keep dialogue boxes intact and pass saved highlights in
    -- opts.protect_boxes so neither dialogue nor saved highlights get dimmed.
    local subtract_hl = self.style ~= "dim_narration" and hl_boxes or nil
    if offset_x ~= 0 or offset_y ~= 0 or max_y ~= nil or (subtract_hl and #subtract_hl > 0) then
        boxes = filterAndClipBoxes(boxes, offset_x, offset_y, max_y, subtract_hl)
        if #boxes == 0 then
            return
        end
    end

    local opts = {
        color_preset = self.color_preset,
        custom_gain = self.custom_gain,
        custom_shift = self.custom_shift,
        content_rect = content_rect,
        protect_boxes = protect_boxes,
        hw_night_mode = (Screen ~= nil and Screen.night_mode == true and bb:getInverse() == 0),
    }

    local ok_render, err = pcall(DialogueRenderer.renderBoxes, bb, boxes, self.style, self.strength, opts)
    if not ok_render then
        logger.err("DialogueHighlight: renderer failed:", err)
    elseif COLOR_STYLES[self.style] and bb:isRGB() then
        self._painted_color_this_frame = true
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
