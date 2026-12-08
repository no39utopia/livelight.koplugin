--[[--
LiveLight.

KOReader's own edge swipes change the light once, after the finger lifts: it
waits for the whole swipe, measures it, then jumps. This plugin listens to the
"pan" events KOReader sends while the finger is still moving, and nudges the
light on each one, so brightness (left edge) and warmth (right edge) follow
the finger the way they do in Kobo's own software.

It takes over a vertical slide that starts in an edge strip by registering
touch zones that are ordered ahead of the reader's and of the Gestures
plugin's. Nothing in those is changed; anything that is not such a slide is
passed on to them untouched, and turning this plugin off hands the edges back.

Outside a book that is not enough: the file browser, History, Collections and
other full-screen lists are all built on KOReader's Menu widget, which
swallows every pan before any touch zone sees it (and does nothing with it,
unless it came from a mouse wheel). So the plugin also wraps Menu's three
gesture handlers, and offers each pan to the same code first.

The top and bottom edges work the same way with a sideways slide: right for
more, left for less. Any edge can be set to any control.

An edge can also be set to change the font size of the book being read, or
its line spacing, font weight or word spacing. A
book has to be laid out again for every size, which is far too slow to do on
every step, so while the finger moves only the box changes: it shows the size
and, if wanted, a sample of the book's own font at that size. The new size is
applied once, when the finger lifts.

While sliding, a small box shows the level. The box and its number are drawn
in the screen's fast black-and-white mode, so they are there at once and keep
up with the finger; the number is redrawn a few times a second at most. The
word beside the number is added a moment later in the normal, smooth mode.
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local LeftContainer = require("ui/widget/container/leftcontainer")
local Math = require("optmath")
local Menu = require("ui/widget/menu")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

if not (Device:hasFrontlight() and Device:isTouchDevice()) then
    return { disabled = true }
end

local Screen = Device.screen

local SETTINGS_KEY = "livelight"
-- Width of each edge strip, as a share of the screen. Same as the strips
-- KOReader's own edge swipes use.
local EDGE = 1 / 8
-- Share of the screen height a finger travels to go from one end of the
-- range to the other.
local FULL_RANGE_TRAVEL = 0.7
-- The light itself changes on every step; only the box is held back, so
-- the e-ink screen is not asked to redraw faster than it can.
local DRAW_INTERVAL = 0.15
-- How long after the box appears its word is added. Long enough that the two
-- are separate screen updates: asked for together they would be merged into
-- one slow, smooth update of the whole box.
local WORD_AFTER = 0.1
local HIDE_AFTER = 1
-- A slide whose lift is never reported (a second finger joined, or the screen
-- underneath changed) is wound up after this long without news of it.
local GIVE_UP_AFTER = 5
-- KOReader's own list of font sizes, the one its font size buttons offer (and
-- that can be changed in its advanced settings). A slide covers the range from
-- the smallest to the largest of them; this is the list as KOReader ships it,
-- for when it cannot be read.
local FONT_SIZES = { 12, 16, 20, 22, 24, 26, 28, 30, 34, 38, 44 }
-- What the font size preview shows, in the book's font.
local SAMPLE_TEXT = "Aa"

local function settings()
    local stored = G_reader_settings:readSetting(SETTINGS_KEY)
    if type(stored) ~= "table" then stored = {} end
    if stored.enabled == nil then stored.enabled = true end
    if stored.show_level == nil then stored.show_level = true end
    if stored.show_font_preview == nil then stored.show_font_preview = true end
    -- The top and bottom edges are new, and start out off, so that nothing
    -- anyone has set there in the gesture manager changes unless asked.
    if stored.top_edge == nil then stored.top_edge = "off" end
    if stored.bottom_edge == nil then stored.bottom_edge = "off" end
    -- What each edge does: "brightness", "warmth" or "off". Before these
    -- existed there was only a swap_sides switch, which they start out from.
    if stored.left_edge == nil then
        stored.left_edge = stored.swap_sides and "warmth" or "brightness"
    end
    if stored.right_edge == nil then
        stored.right_edge = stored.swap_sides and "brightness" or "warmth"
    end
    return stored
end

local function saveSetting(key, value)
    local stored = settings()
    stored[key] = value
    G_reader_settings:saveSetting(SETTINGS_KEY, stored)
end

-- ── The things a slide can change ───────────────────────────────────────────
-- Each control works on a target it picks for itself: the light for the two
-- light controls, the open book for the font size. Controls with a "set" are
-- changed on every step of a slide; those with only an "apply" are changed
-- once, when it ends.

local function powerDevice() return Device:getPowerDevice() end

local function lightDone(powerd)
    -- As KOReader's own gesture does, so waking from sleep restores this state.
    powerd:updateResumeFrontlightState()
end

local brightness = {
    target = powerDevice,
    range = function(powerd) return powerd.fl_min, powerd.fl_max end,
    get = function(powerd) return powerd:frontlightIntensity() end,
    set = function(powerd, level)
        -- Same rule as KOReader's own gesture: zero means off.
        if level <= 0 then
            powerd:turnOffFrontlight()
        else
            powerd:setIntensity(level)
        end
    end,
    name = _("Brightness"),
    -- The device's own level, as KOReader itself shows it: 0 to 100 on a
    -- Kobo, 0 to 24 on a Kindle.
    value = function(powerd, level) return tostring(level) end,
    show_key = "show_level",
    done = lightDone,
}

-- Warmth is handled in the device's own steps (0 to 10 on a Clara BW), as
-- KOReader's gesture and light dialog do, so that every step is a real change.
local warmth = {
    target = powerDevice,
    range = function(powerd) return powerd.fl_warmth_min, powerd.fl_warmth_max end,
    get = function(powerd) return powerd:toNativeWarmth(powerd:frontlightWarmth()) end,
    set = function(powerd, level) powerd:setWarmth(powerd:fromNativeWarmth(level)) end,
    name = _("Warmth"),
    value = function(powerd, level) return tostring(level) end,
    show_key = "show_level",
    done = lightDone,
}

-- The font size of a book that KOReader lays out itself (EPUB, FB2, HTML and
-- the like); PDFs and other fixed pages have none, and nor does the file
-- browser, so there the edge is left to the gesture manager.
local function fontSizeOf(ui)
    return ui.font.configurable.font_size
end

local function formatFontSize(size)
    if size == math.floor(size) then return string.format("%d", size) end
    return string.format("%.1f", size)
end

-- The face the book's text is set in, at a given size, for the preview. Falls
-- back to KOReader's own content font if the book's cannot be found.
local function bookFace(ui)
    local filename, faceindex
    pcall(function()
        local cre = require("document/credocument"):engineInit()
        local name = ui.font.font_face
        filename, faceindex = cre.getFontFaceFilenameAndFaceIndex(name)
        if not filename then
            -- Some fonts only come in italic (script fonts, for one).
            filename, faceindex = cre.getFontFaceFilenameAndFaceIndex(name, nil, true)
        end
    end)
    return function(size)
        local face = filename and Font:getFace(filename, size, faceindex)
        return face or Font:getFace("cfont", size)
    end
end

-- The smallest and largest of KOReader's font sizes, in its own units.
local function fontSizeRange()
    local sizes
    if G_defaults then
        pcall(function() sizes = G_defaults:readSetting("DCREREADER_CONFIG_FONT_SIZES") end)
    end
    if type(sizes) ~= "table" or #sizes == 0 then sizes = FONT_SIZES end
    local min, max = math.huge, -math.huge
    for _, size in ipairs(sizes) do
        if type(size) == "number" then
            min, max = math.min(min, size), math.max(max, size)
        end
    end
    if min > max then return FONT_SIZES[1], FONT_SIZES[#FONT_SIZES] end
    return min, max
end

local font_size = {
    target = function(ui) return ui end,
    range = function(ui)
        local min, max = fontSizeRange()
        -- A size set outside the range (with the fine-tune buttons) is kept as
        -- an end of it, so that the slide does not jump the moment it starts.
        local size = fontSizeOf(ui)
        return math.min(min, size), math.max(max, size)
    end,
    get = fontSizeOf,
    name = _("Font size"),
    value = function(ui, size) return formatFontSize(size) end,
    widest = function() return "888.8" end,
    show_key = "show_font_preview",
    sample = bookFace,
    -- The level box goes as soon as the finger lifts, so that it is gone
    -- before the page is laid out again, and does not sit over KOReader's own
    -- note of the new size.
    hide_on_finish = true,
    done = function(ui, size, start)
        if size == start then return end
        -- On the next turn, so the box is cleared from the screen first.
        UIManager:nextTick(function()
            ui:handleEvent(Event:new("SetFontSize", size))
        end)
    end,
}

-- Book settings that KOReader offers as a row of buttons: line spacing, font
-- weight and word spacing. A slide steps through the same values the buttons
-- do. If the book is set to a value between them (with the fine-tune
-- controls), that value is kept as one more step, so the slide starts from it
-- without a jump. Like the font size, the book takes the new value on lift.

local function readDefault(name)
    local value
    if G_defaults then
        pcall(function() value = G_defaults:readSetting(name) end)
    end
    return value
end

-- KOReader's values as it ships them, for any it cannot give.
local LINE_SPACINGS = {
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_X_TINY", 70 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_TINY", 75 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_XX_SMALL", 80 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_X_SMALL", 85 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_SMALL", 90 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_L_SMALL", 95 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_MEDIUM", 100 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_L_MEDIUM", 105 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_XL_MEDIUM", 110 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_XXL_MEDIUM", 115 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_LARGE", 120 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_X_LARGE", 125 },
    { "DCREREADER_CONFIG_LINE_SPACE_PERCENT_XX_LARGE", 130 },
}
-- The font weight buttons' values are fixed in KOReader, not settings.
local FONT_WEIGHTS = { -1, -0.5, 0, 0.5, 1, 1.5, 3 }
local WORD_SPACINGS = {
    { "DCREREADER_CONFIG_WORD_SPACING_SMALL", { 75, 50 }, _("Small") },
    { "DCREREADER_CONFIG_WORD_SPACING_MEDIUM", { 95, 75 }, _("Medium") },
    { "DCREREADER_CONFIG_WORD_SPACING_LARGE", { 100, 90 }, _("Large") },
}
-- However few values there are, a step is never longer than this share of
-- the full travel, so that three word spacings do not need the whole screen.
local MIN_TRAVEL_STEPS = 8

local function makeBookControl(spec)
    -- The values to step through, in order, with the book's own if it is
    -- not one of them. Worked out once per slide, when it starts.
    local function steps(ui)
        local values = spec.values()
        local current = ui.font.configurable[spec.key]
        local found = false
        for _, v in ipairs(values) do
            if spec.same(v, current) then found = true break end
        end
        if not found and current ~= nil then
            table.insert(values, current)
        end
        table.sort(values, function(a, b) return spec.order(a) < spec.order(b) end)
        local index = 1
        for i, v in ipairs(values) do
            if spec.same(v, current) then index = i end
        end
        return values, index
    end
    return {
        target = function(ui)
            local values, index = steps(ui)
            return { ui = ui, values = values, index = index }
        end,
        range = function(t) return 1, #t.values end,
        travel_steps_for = function(t) return math.max(#t.values - 1, MIN_TRAVEL_STEPS) end,
        get = function(t) return t.index end,
        name = spec.name,
        value = function(t, level) return spec.label(t.values[level]) end,
        widest = function(t)
            local widest = ""
            for _, v in ipairs(t.values) do
                local label = spec.label(v)
                if #label > #widest then widest = label end
            end
            return widest
        end,
        show_key = "show_level",
        hide_on_finish = true,
        done = function(t, level, start)
            if level == start then return end
            local value = t.values[level]
            UIManager:nextTick(function()
                t.ui:handleEvent(Event:new(spec.event, value))
            end)
        end,
    }
end

local function same(a, b) return a == b end
local function itself(v) return v end

local line_spacing = makeBookControl{
    name = _("Line spacing"),
    key = "line_spacing",
    event = "SetLineSpace",
    values = function()
        local values, seen = {}, {}
        for _, entry in ipairs(LINE_SPACINGS) do
            local v = readDefault(entry[1])
            if type(v) ~= "number" then v = entry[2] end
            if not seen[v] then seen[v] = true; table.insert(values, v) end
        end
        return values
    end,
    same = same,
    order = itself,
    label = function(v) return string.format("%d%%", v) end,
}

local font_weight = makeBookControl{
    name = _("Font weight"),
    key = "font_base_weight",
    event = "SetFontBaseWeight",
    values = function()
        local values = {}
        for i, v in ipairs(FONT_WEIGHTS) do values[i] = v end
        return values
    end,
    same = same,
    order = itself,
    -- As KOReader writes them: -1, -0.5, 0, +0.5, +1 ...
    label = function(v)
        if v == 0 then return "0" end
        local text = (v == math.floor(v)) and string.format("%+d", v) or string.format("%+.2f", v)
        return (text:gsub("(%.%d-)0+$", "%1"))
    end,
}

local word_spacing = makeBookControl{
    name = _("Word spacing"),
    key = "word_spacing",
    event = "SetWordSpacing",
    values = function()
        local values = {}
        for _, entry in ipairs(WORD_SPACINGS) do
            local v = readDefault(entry[1])
            if type(v) ~= "table" or type(v[1]) ~= "number" or type(v[2]) ~= "number" then v = entry[2] end
            local duplicate = false
            for _, w in ipairs(values) do
                if w[1] == v[1] and w[2] == v[2] then duplicate = true end
            end
            if not duplicate then table.insert(values, { v[1], v[2] }) end
        end
        return values
    end,
    same = function(a, b)
        return type(a) == "table" and type(b) == "table" and a[1] == b[1] and a[2] == b[2]
    end,
    -- Wider spaces are more spacing; with equal widths, less room to shrink them is.
    order = function(v) return v[1] * 1000 - v[2] end,
    label = function(v)
        for _, entry in ipairs(WORD_SPACINGS) do
            local d = readDefault(entry[1])
            if type(d) ~= "table" then d = entry[2] end
            if d[1] == v[1] and d[2] == v[2] then
                return string.format("%s (%d%%, %d%%)", entry[3], v[1], v[2])
            end
        end
        return string.format("%d%%, %d%%", v[1], v[2])
    end,
}

-- A slide that is kept and changes nothing.
local nothing = {
    target = function() end,
    range = function() return 0, 0 end,
    travel_steps = 1,
    get = function() return 0 end,
    value = function() return "" end,
    done = function() end,
}

-- The controls that change a book's layout, by setting name.
local BOOK_CONTROLS = {
    font_size = font_size,
    line_spacing = line_spacing,
    font_weight = font_weight,
    word_spacing = word_spacing,
}

-- Which edge a touch starting at pos is on, for a slide in this direction:
-- up and down belong to the side edges, left and right to the top and
-- bottom. So in a corner, the direction decides.
local function edgeAt(pos, vertical)
    if vertical then
        local width = Screen:getWidth()
        if pos.x < width * EDGE then return "left_edge" end
        if pos.x >= width * (1 - EDGE) then return "right_edge" end
    else
        local height = Screen:getHeight()
        if pos.y < height * EDGE then return "top_edge" end
        if pos.y >= height * (1 - EDGE) then return "bottom_edge" end
    end
end

-- What a slide starting at pos and heading that way controls, if anything.
-- ui is the reader the touch reached, or nil outside one (the file browser,
-- a full-screen list).
local function controlAt(pos, vertical, ui)
    local edge = edgeAt(pos, vertical)
    if not edge then return end
    -- An edge that is off returns nothing, so its touches are passed on to
    -- whatever the gesture manager has there.
    local choice = settings()[edge]
    if choice == "brightness" then
        return brightness
    elseif choice == "warmth" and Device:hasNaturalLight() then
        return warmth
    elseif BOOK_CONTROLS[choice] then
        if ui and ui.document and ui.rolling and ui.font then return BOOK_CONTROLS[choice] end
        -- Nothing of the kind here (the file browser, a PDF, a list): the
        -- edge is still kept, so a swipe on it never sets off what the
        -- gesture manager has there. It just does nothing.
        return nothing
    end
end

-- ── Level box ───────────────────────────────────────────────────────────────

-- A plain container, not an input one, and a toast: it never takes input, so
-- the slide that is driving it carries on reaching the zones underneath.
local LevelBox = WidgetContainer:extend{
    name = "",
    value = "",
    widest_value = "",
    -- For the font size: a function giving the book's face at a size, the
    -- size to show it at now, and the largest it will be shown at.
    sample_face = nil,
    level = nil,
    sample_max = nil,
    toast = true,
}

function LevelBox:init()
    local face = Font:getFace("infofont")
    -- The word and the number each sit in a slot of fixed size, so that
    -- either can be drawn by itself without anything else in the box moving.
    local function slotFor(sample_text, widget)
        local sample = TextWidget:new{ text = sample_text, face = face }
        local size = sample:getSize()
        sample:free()
        return LeftContainer:new{
            dimen = Geom:new{ w = size.w, h = size.h },
            widget,
        }
    end
    self.word = TextWidget:new{ text = "", face = face }
    self.word_slot = slotFor(self.name, self.word)
    self.number = TextWidget:new{ text = self.value, face = face }
    self.number_slot = slotFor(self.widest_value, self.number)
    local content = HorizontalGroup:new{
        self.word_slot,
        HorizontalSpan:new{ width = Size.span.horizontal_default },
        self.number_slot,
    }
    if self.sample_face then
        -- A sample of the text at the size being chosen, in a slot as big as
        -- the largest size will need, so the box never changes size.
        local largest = TextWidget:new{ text = SAMPLE_TEXT, face = self.sample_face(self.sample_max) }
        local size = largest:getSize()
        largest:free()
        self.sample = TextWidget:new{ text = SAMPLE_TEXT, face = self.sample_face(self.level) }
        self.sample_slot = CenterContainer:new{
            dimen = Geom:new{ w = size.w, h = size.h },
            self.sample,
        }
        content = VerticalGroup:new{
            align = "center",
            content,
            VerticalSpan:new{ width = Size.padding.large },
            self.sample_slot,
        }
    end
    self.frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = Size.border.window,
        radius = Size.radius.window,
        margin = 0,
        padding = Size.padding.large,
        content,
    }
    self[1] = VerticalGroup:new{
        VerticalSpan:new{ width = math.floor(Screen:getHeight() / 8) },
        CenterContainer:new{
            dimen = Geom:new{ w = Screen:getWidth(), h = self.frame:getSize().h },
            self.frame,
        },
    }
    self.add_word = function() self:addWord() end
end

-- The fast mode is black and white only, with no gray to smooth the edges of
-- text, which is why the number looks rough. It is the price of keeping up.
function LevelBox:redrawNumber(value, level)
    self.number:setText(value)
    if self.sample and level ~= self.level then
        self.level = level
        self.sample:free()
        self.sample = TextWidget:new{ text = SAMPLE_TEXT, face = self.sample_face(level) }
        self.sample_slot[1] = self.sample
        -- The sample and the number together: everything below the word.
        UIManager:setDirty(self, function() return "fast", self.frame.dimen end)
        return
    end
    UIManager:setDirty(self, function() return "fast", self.number_slot.dimen end)
end

-- The smooth mode only drives pixels whose content has changed since the last
-- screen update. So the word cannot be drawn fast and then smoothed over
-- (nothing would change, and nothing would happen); it has to be left out of
-- the box's first, fast appearance and drawn for the first time here.
function LevelBox:addWord()
    self.word:setText(self.name)
    UIManager:setDirty(self, function() return "ui", self.word_slot.dimen end)
end

function LevelBox:onShow()
    UIManager:setDirty(self, function() return "fast", self.frame.dimen end)
    UIManager:scheduleIn(WORD_AFTER, self.add_word)
    return true
end

function LevelBox:onCloseWidget()
    UIManager:unschedule(self.add_word)
    if self.sample then self.sample:free() end
    UIManager:setDirty(nil, function() return "ui", self.frame.dimen end)
end

-- ── Slide state ─────────────────────────────────────────────────────────────
-- Shared by the file browser's and the reader's instance of the plugin.

-- A slide follows the finger along one axis: up the side edges, rightward
-- along the top and bottom. Its "position" is measured so that more is always
-- a bigger number: -y for the side edges, x for the others.
local slide = nil         -- { key, control, target, vertical, min, max, start, anchor, level }
local passed_on = nil     -- key of a touch that was looked at and left to others
local box = nil
-- What the box should show: { show_key, name, value, widest, level,
-- sample_face, sample_max }. Kept after a slide ends, until the box is drawn.
local box_spec = nil
local draw_held = false   -- a redraw happened less than DRAW_INTERVAL ago
local draw_wanted = false -- the level changed while redraws were held

local releaseDraw

local function hideBox()
    if box then
        UIManager:close(box)
        box = nil
    end
end

local function drawBox()
    if not (box_spec and box_spec.show_key and settings()[box_spec.show_key]) then return end
    UIManager:unschedule(hideBox)
    if box and box.name ~= box_spec.name then
        -- Left over from a slide on the other edge a moment ago.
        hideBox()
    end
    if box then
        box:redrawNumber(box_spec.value, box_spec.level)
    else
        box = LevelBox:new{
            name = box_spec.name,
            value = box_spec.value,
            widest_value = box_spec.widest,
            level = box_spec.level,
            sample_face = box_spec.sample_face,
            sample_max = box_spec.sample_max,
        }
        UIManager:show(box)
    end
end

local function drawBoxHeld()
    drawBox()
    draw_held = true
    UIManager:scheduleIn(DRAW_INTERVAL, releaseDraw)
end

releaseDraw = function()
    draw_held = false
    if draw_wanted then
        draw_wanted = false
        drawBoxHeld()
    end
end

local function drawBoxSoon()
    if draw_held then
        draw_wanted = true
        return
    end
    drawBoxHeld()
end

local finish

local function along(pos, vertical)
    if vertical then return -pos.y end
    return pos.x
end

local function begin(key, control, ui, vertical, pos)
    local target = control.target(ui)
    local min, max = control.range(target)
    local level = control.get(target)
    slide = {
        key = key,
        control = control,
        target = target,
        vertical = vertical,
        min = min,
        max = max,
        start = level,
        -- Measured from here rather than from where the finger landed, so the
        -- light does not jump by the distance it took to be seen as a slide.
        anchor = along(pos, vertical),
        level = level,
    }
    box_spec = {
        show_key = control.show_key,
        name = control.name,
        value = control.value(target, level),
        -- What the number's slot is sized for: this control's own top value.
        widest = control.widest and control.widest(target) or control.value(target, max),
        level = level,
    }
    if control.sample and control.show_key and settings()[control.show_key] then
        box_spec.sample_face = control.sample(target)
        box_spec.sample_max = max
    end
    drawBoxSoon()
end

local function moveTo(pos)
    local control = slide.control
    local steps = control.travel_steps
        or (control.travel_steps_for and control.travel_steps_for(slide.target))
        or (slide.max - slide.min)
    local length = slide.vertical and Screen:getHeight() or Screen:getWidth()
    local step = length * FULL_RANGE_TRAVEL / steps
    local p = along(pos, slide.vertical)
    -- Whole steps away from where it started, which need not be a whole number
    -- itself (a font size can be 22.5).
    local level = slide.start + Math.round((p - slide.anchor) / step)
    -- Past either end, drag the anchor along with the finger, so that
    -- turning back takes effect at once instead of after retracing the excess.
    if level > slide.max then
        level = slide.max
        slide.anchor = p - (level - slide.start) * step
    elseif level < slide.min then
        level = slide.min
        slide.anchor = p - (level - slide.start) * step
    end
    if level == slide.level then return end
    slide.level = level
    if slide.control.set then slide.control.set(slide.target, level) end
    box_spec.value = slide.control.value(slide.target, level)
    box_spec.level = level
    drawBoxSoon()
end

finish = function()
    UIManager:unschedule(finish)
    if not slide then return end
    local ended = slide
    slide = nil
    UIManager:unschedule(releaseDraw)
    draw_held, draw_wanted = false, false
    if ended.control.hide_on_finish then
        UIManager:unschedule(hideBox)
        hideBox()
    else
        -- The last change may still have been waiting its turn to be drawn.
        if not box or box.number.text ~= box_spec.value then
            drawBox()
        else
            UIManager:unschedule(hideBox)
        end
        UIManager:scheduleIn(HIDE_AFTER, hideBox)
    end
    ended.control.done(ended.target, ended.level, ended.start)
end

local function abandon()
    slide, passed_on = nil, nil
    UIManager:unschedule(finish)
    UIManager:unschedule(releaseDraw)
    UIManager:unschedule(hideBox)
    draw_held, draw_wanted = false, false
    hideBox()
end

-- ── Gesture handlers ────────────────────────────────────────────────────────
-- Each returns true to keep the gesture, or false to pass it on unchanged.

local function touchKey(pos)
    return pos.x .. ":" .. pos.y
end

local function onPan(ges, ui)
    if not settings().enabled then return false end
    local key = touchKey(ges.start_pos)
    if slide and slide.key ~= key then
        -- The previous slide's lift never arrived (a second finger joined).
        finish()
    end
    if not slide then
        if passed_on == key then return false end
        local vertical = math.abs(ges.relative.y) >= math.abs(ges.relative.x)
        local control = controlAt(ges.start_pos, vertical, ui)
        if not control then
            -- Not on an edge, or not heading along it (sideways off a side
            -- edge is a page turn, and down off the top opens the menu):
            -- leave this touch alone until it lifts, even if it turns.
            passed_on = key
            return false
        end
        begin(key, control, ui, vertical, ges.pos)
    end
    moveTo(ges.pos)
    UIManager:unschedule(finish)
    UIManager:scheduleIn(GIVE_UP_AFTER, finish)
    return true
end

local function onPanRelease(ges)
    passed_on = nil
    if not slide then return false end
    moveTo(ges.pos)
    finish()
    return true
end

-- A quick slide ends in a "swipe" rather than a "pan_release", and one that
-- changed direction on the way in a "multiswipe". Both are kept, so the
-- Gestures plugin does not add its own jump on top of what was just set.
local function onSwipe(ges, ui)
    passed_on = nil
    if slide then
        if ges.end_pos then moveTo(ges.end_pos) end
        finish()
        return true
    end
    -- A flick too quick to have been seen as a slide first.
    if ges.ges ~= "swipe" or not settings().enabled then return false end
    local vertical
    if ges.direction == "north" or ges.direction == "south" then
        vertical = true
    elseif ges.direction == "east" or ges.direction == "west" then
        vertical = false
    else
        return false
    end
    local control = controlAt(ges.pos, vertical, ui)
    if not control then return false end
    begin(touchKey(ges.pos), control, ui, vertical, ges.pos)
    moveTo(ges.end_pos)
    finish()
    return true
end

-- ── Full-screen lists ───────────────────────────────────────────────────────
-- Wrapped once, for every Menu there is or will be. Each wrapper falls back to
-- the original handler for anything that is not an edge slide.

if not Menu._livelight_wrapped then
    Menu._livelight_wrapped = true

    -- Pop-up menus are narrower than the screen and are left alone.
    local function fillsScreen(menu)
        return menu.dimen ~= nil and menu.dimen.w == Screen:getWidth()
    end

    -- No reader is passed on from a list: a list over a book (its table of
    -- contents, say) is no place to change the book's font size, so there a
    -- font size edge does nothing.
    local menuOnPan = Menu.onPan
    function Menu:onPan(arg, ges)
        if fillsScreen(self) and not ges.mousewheel_direction and ges.start_pos and onPan(ges) then
            -- Menu does not listen for a finger lifting, and outside the file
            -- browser nothing else would hear it either.
            if not self.ges_events.LiveLightRelease then
                self.ges_events.LiveLightRelease = {
                    GestureRange:new{ ges = "pan_release", range = self.dimen },
                }
            end
            return true
        end
        return menuOnPan(self, arg, ges)
    end

    function Menu:onLiveLightRelease(arg, ges)
        return onPanRelease(ges)
    end

    -- Without these, lifting at the end of a quick slide downwards would also
    -- close the list, which is what a downward swipe means to a Menu.
    local menuOnSwipe = Menu.onSwipe
    function Menu:onSwipe(arg, ges)
        if slide then return onSwipe(ges) end
        return menuOnSwipe(self, arg, ges)
    end

    local menuOnMultiSwipe = Menu.onMultiSwipe
    function Menu:onMultiSwipe(arg, ges)
        if slide then return onSwipe(ges) end
        return menuOnMultiSwipe(self, arg, ges)
    end
end

-- ── Plugin ──────────────────────────────────────────────────────────────────

local LiveLight = WidgetContainer:extend{
    name = "livelight",
    is_doc_only = false,
}

function LiveLight:init()
    self.ui.menu:registerToMainMenu(self)

    local everywhere = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 }
    -- The Gestures plugin's edge swipes, and the placeholders it registers
    -- beside each of them.
    local edge_swipes = {
        "one_finger_swipe_left_edge_down",
        "one_finger_swipe_left_edge_up",
        "one_finger_swipe_right_edge_down",
        "one_finger_swipe_right_edge_up",
        "one_finger_swipe_top_edge_right",
        "one_finger_swipe_top_edge_left",
        "one_finger_swipe_bottom_edge_right",
        "one_finger_swipe_bottom_edge_left",
    }
    local function ahead_of(ids, suffix)
        for _, id in ipairs(edge_swipes) do
            table.insert(ids, id .. suffix)
        end
        return ids
    end
    -- Home-screen plugins that sit on top of the file browser (Bookshelf, for
    -- one) hand it only the touches they do not use themselves, and only for
    -- zones they recognize as the file browser's, by this prefix. Without it
    -- the zones below would never be offered anything while such a home
    -- screen is showing.
    local prefix = self.ui.document and "livelight_" or "filemanager_livelight_"
    local ui = self.ui
    -- The zones cover the whole screen because a slide is recognized by where
    -- it started, and must be followed wherever the finger wanders after.
    self.ui:registerTouchZones({
        {
            id = prefix .. "pan",
            ges = "pan",
            screen_zone = everywhere,
            overrides = ahead_of({
                "rolling_pan",
                "paging_pan",
                "readermenu_pan",
                "readermenu_ext_pan",
                "readerconfigmenu_pan",
                "readerconfigmenu_ext_pan",
            }, "_pan"),
            handler = function(ges) return onPan(ges, ui) end,
        },
        {
            id = prefix .. "pan_release",
            ges = "pan_release",
            screen_zone = everywhere,
            overrides = ahead_of({
                "rolling_pan_release",
                "paging_pan_release",
            }, "_pan_release"),
            handler = onPanRelease,
        },
        {
            id = prefix .. "swipe",
            ges = "swipe",
            screen_zone = everywhere,
            overrides = ahead_of({
                "rolling_swipe",
                "paging_swipe",
                "swipe_link",
                "readermenu_swipe",
                "readermenu_ext_swipe",
                "readerconfigmenu_swipe",
                "readerconfigmenu_ext_swipe",
                "filemanager_swipe",
                "filemanager_ext_swipe",
            }, ""),
            handler = function(ges) return onSwipe(ges, ui) end,
        },
        {
            id = prefix .. "multiswipe",
            ges = "multiswipe",
            screen_zone = everywhere,
            overrides = { "multiswipe" },
            handler = function(ges) return onSwipe(ges, ui) end,
        },
    })
end

function LiveLight:onSuspend()
    abandon()
end

local EDGE_CHOICES = {
    { value = "brightness", text = _("Brightness") },
    { value = "warmth", text = _("Warmth"), needs_warmth = true },
    { value = "font_size", text = _("Font size") },
    { value = "line_spacing", text = _("Line spacing") },
    { value = "font_weight", text = _("Font weight") },
    { value = "word_spacing", text = _("Word spacing") },
    { value = "off", text = _("Off") },
}

-- What an edge actually does on this device: warmth counts as off where
-- there is no warmth to change.
local function edgeChoice(key)
    local choice = settings()[key]
    if choice == "warmth" and not Device:hasNaturalLight() then return "off" end
    return choice
end

local BOOK_HELP = _("Font size, line spacing, font weight and word spacing work in books whose text KOReader lays out itself, such as EPUBs, and go through the same values as KOReader's own buttons for them. The book takes the new value when you lift your finger. Elsewhere the edge does nothing, but still takes priority over the gesture manager. Off leaves this edge to whatever is set in the gesture manager.")
local SIDE_HELP = _("Slide up for more, down for less.") .. " " .. BOOK_HELP
local TOP_BOTTOM_HELP = _("Slide right for more, left for less. Sliding down from the top or up from the bottom still opens KOReader's menus.") .. " " .. BOOK_HELP

-- One menu line per edge, showing its current choice, that opens a short
-- list to pick from.
local function edgeMenuItem(key, label, help)
    local choices = {}
    for _, choice in ipairs(EDGE_CHOICES) do
        if not choice.needs_warmth or Device:hasNaturalLight() then
            table.insert(choices, {
                text = choice.text,
                radio = true,
                keep_menu_open = true,
                checked_func = function() return edgeChoice(key) == choice.value end,
                callback = function() saveSetting(key, choice.value) end,
            })
        end
    end
    return {
        text_func = function()
            for _, choice in ipairs(EDGE_CHOICES) do
                if choice.value == edgeChoice(key) then
                    return label .. ": " .. choice.text
                end
            end
        end,
        help_text = help,
        enabled_func = function() return settings().enabled end,
        sub_item_table = choices,
    }
end

function LiveLight:addToMainMenu(menu_items)
    menu_items.livelight = {
        text = _("LiveLight"),
        sorting_hint = "taps_and_gestures",
        sub_item_table = {
            {
                text = _("Enable LiveLight"),
                help_text = _("Slide a finger up or down the left edge for brightness, or the right edge for warmth. Each edge, the top and bottom ones included, can be set below to brightness, warmth, font size, line spacing, font weight or word spacing. The light follows your finger as it moves. When this is off, the edges go back to whatever is set in the gesture manager."),
                checked_func = function() return settings().enabled end,
                callback = function() saveSetting("enabled", not settings().enabled) end,
            },
            {
                text = _("Show level while sliding"),
                help_text = _("A small box near the top of the screen with the current brightness, warmth, line spacing, font weight or word spacing. It disappears a moment after you lift your finger."),
                enabled_func = function() return settings().enabled end,
                checked_func = function() return settings().show_level end,
                callback = function() saveSetting("show_level", not settings().show_level) end,
            },
            edgeMenuItem("left_edge", _("Left edge"), SIDE_HELP),
            edgeMenuItem("right_edge", _("Right edge"), SIDE_HELP),
            edgeMenuItem("top_edge", _("Top edge"), TOP_BOTTOM_HELP),
            edgeMenuItem("bottom_edge", _("Bottom edge"), TOP_BOTTOM_HELP),
            {
                text = _("Show font size preview"),
                help_text = _("On an edge set to Font size, a box near the top of the screen shows the size and a sample of the book's font at that size, changing with every step of the slide. The book itself takes the new size when you lift your finger."),
                enabled_func = function() return settings().enabled end,
                checked_func = function() return settings().show_font_preview end,
                callback = function() saveSetting("show_font_preview", not settings().show_font_preview) end,
            },
        },
    }
end

return LiveLight
