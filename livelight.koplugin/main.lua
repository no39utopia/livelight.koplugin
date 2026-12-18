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
its line spacing, font weight or word spacing, or to walk back and forward
through KOReader's location history with a popup at the bottom of the screen. A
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
local ImageWidget = require("ui/widget/imagewidget")
local LeftContainer = require("ui/widget/container/leftcontainer")
local Math = require("optmath")
local Menu = require("ui/widget/menu")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local T = require("ffi/util").template
local _ = require("gettext")

-- A device without a frontlight (desktop KOReader, for one) still gets the
-- other controls: font size, spacing, weight and back/forward.
if not Device:isTouchDevice() then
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
    -- Back and forward through the location history.
    local location_defaults = {
        reverse_location = false,
        show_location_tip = true,
        loc_show_page = true,
        loc_show_chapter = true,
        loc_show_bookmark = false,
        loc_show_text = true,
        loc_show_thumbnail = false,
        loc_thumbnail_size = "medium",
        loc_slant = false,
        loc_slant_angle = 45,
    }
    for key, value in pairs(location_defaults) do
        if stored[key] == nil then stored[key] = value end
    end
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

-- ── Location history ────────────────────────────────────────────────────────
-- KOReader keeps a history of the places a book has been jumped from and to
-- (following a link, a search result, the table of contents...), which its
-- "Go back" and "Go forward" actions walk through one place at a time. A slide
-- walks through it too, any number of places at once: each step is one place
-- further back or forward, and on lift the book goes straight to the last one,
-- with the history left exactly as that many "Go back" or "Go forward" actions
-- would have left it. Nothing is laid out or drawn on the way, so a slide past
-- ten places costs one page turn.

-- How many words of text the popup shows from a location.
local TIP_WORDS = 14
-- Longest a line of the popup may be, in characters, before it is cut short.
local TIP_LINE_CHARS = 90
-- The popup's distance from the bottom of the screen (or, on the bottom
-- edge, from the strip the finger is sliding in).
local TIP_MARGIN = 10
-- How much of the screen's width the popup may take, and less when slanted,
-- so that the turned box still fits.
local TIP_WIDTH = 0.9
local TIP_SLANTED_WIDTH = 0.5
-- Thumbnail widths, as a share of the screen's width.
local THUMBNAIL_SIZES = { small = 0.2, medium = 0.3, large = 0.42 }
local THUMBNAIL_BATCH = "livelight"

local function copyList(list)
    local copy = {}
    for i, v in ipairs(list or {}) do copy[i] = v end
    return copy
end

local function sameLocation(ui, a, b)
    if not (a and b) then return false end
    if ui.rolling then return a.xpointer ~= nil and a.xpointer == b.xpointer end
    return a[1] ~= nil and b[1] ~= nil and a[1].page == b[1].page
end

-- One "Go back" (ReaderLink:onGoBackLink), on copies of the history: the state
-- it leaves, or nil if there is nowhere to go back to.
local function stepBack(ui, state)
    local back, fwd = copyList(state.back), copyList(state.fwd)
    local saved = table.remove(back)
    if saved then
        local same_page = sameLocation(ui, saved, state.current)
        if #fwd == 0 and not same_page then
            table.insert(fwd, state.current)
        end
        if same_page then
            table.insert(fwd, saved)
            saved = table.remove(back)
        end
    end
    if not saved then return end
    table.insert(fwd, saved)
    return { back = back, fwd = fwd, current = saved }
end

-- One "Go forward" (ReaderLink:onGoForwardLink), the same way.
local function stepForward(ui, state)
    local back, fwd = copyList(state.back), copyList(state.fwd)
    local saved = table.remove(fwd)
    if saved and sameLocation(ui, saved, state.current) then
        table.insert(back, saved)
        saved = table.remove(fwd)
    end
    if not saved then return end
    table.insert(back, saved)
    return { back = back, fwd = fwd, current = saved }
end

local function hasHistory(ui)
    local link = ui and ui.document and ui.link
    if not (link and link.location_stack and link.getCurrentLocation) then return false end
    return #link.location_stack > 0 or #(link.forward_location_stack or {}) > 0
end

-- Every place a slide can reach, by how many steps away it is: negative back,
-- positive forward, 0 where the book is now.
local function locationStates(ui)
    local link = ui.link
    local states = {
        [0] = {
            back = copyList(link.location_stack),
            fwd = copyList(link.forward_location_stack),
            current = link:getCurrentLocation(),
        },
    }
    local min, max = 0, 0
    while true do
        local state = stepBack(ui, states[min])
        if not state then break end
        min = min - 1
        states[min] = state
    end
    while true do
        local state = stepForward(ui, states[max])
        if not state then break end
        max = max + 1
        states[max] = state
    end
    return states, min, max
end

-- Cut text to a length, on a whole character, with an ellipsis.
local function shorten(text, chars)
    text = tostring(text or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    if #text <= chars then return text end
    local cut = chars
    -- Back off to the start of a UTF-8 character.
    while cut > 1 do
        local byte = text:byte(cut + 1)
        if not byte or byte < 0x80 or byte >= 0xC0 then break end
        cut = cut - 1
    end
    return text:sub(1, cut):gsub(" $", "") .. "…"
end

local function locationPage(ui, location)
    if ui.rolling then
        return location.xpointer and ui.document:getPageFromXPointer(location.xpointer)
    end
    return location[1] and location[1].page
end

local function pageLine(ui, location, page)
    local label
    if ui.rolling and ui.pagemap and ui.pagemap:wantsPageLabels() and location.xpointer then
        label = ui.pagemap:getXPointerPageLabel(location.xpointer, true)
    end
    if label then return T(_("Page %1"), label) end
    local total = ui.document.getPageCount and ui.document:getPageCount()
    if total then return T(_("Page %1 of %2"), page, total) end
    return T(_("Page %1"), page)
end

local function chapterLine(ui, location, page)
    if not ui.toc then return end
    local where = ui.rolling and location.xpointer or page
    local chapters = ui.toc.getFullTocTitleByPage and ui.toc:getFullTocTitleByPage(where)
    if type(chapters) == "table" and #chapters > 0 then
        return shorten(table.concat(chapters, " › "), TIP_LINE_CHARS)
    end
    local title = ui.toc:getTocTitleByPage(where)
    if title and title ~= "" then return shorten(title, TIP_LINE_CHARS) end
end

-- The bookmark, highlight or note nearest the page, before or after it.
local function bookmarkLine(ui, page)
    local annotations = ui.annotation and ui.annotation.annotations
    if not annotations or #annotations == 0 then return end
    local nearest, distance
    for _, item in ipairs(annotations) do
        local item_page = item.pageno
        if not item_page then
            item_page = ui.rolling and ui.document:getPageFromXPointer(item.page) or item.page
        end
        if type(item_page) == "number" then
            local d = math.abs(item_page - page)
            if not distance or d < distance then
                nearest, distance = item, d
                nearest._livelight_page = item_page
            end
        end
    end
    if not nearest then return end
    local text
    if nearest.note and nearest.note ~= "" then
        text = "✎ " .. nearest.note
    elseif nearest.text and nearest.text ~= "" then
        text = "“" .. nearest.text .. "”"
    else
        text = _("Bookmark")
    end
    return shorten(text, TIP_LINE_CHARS - 12) .. " " .. T(_("(p. %1)"), nearest._livelight_page)
end

-- The first words at the location: where a followed link was, for a place
-- left by following one, or else the top of the page.
local function textLine(ui, location, page)
    local doc = ui.document
    if ui.rolling then
        local xp = location.marker_xpointer or location.xpointer
        if not xp then return end
        local stop = xp
        for _ = 1, TIP_WORDS do
            local next_end = doc:getNextVisibleWordEnd(stop)
            if not next_end or next_end == stop then break end
            stop = next_end
        end
        local text = doc:getTextFromXPointers(xp, stop)
        if type(text) == "table" then text = text.text end
        if text and text ~= "" then return shorten(text, TIP_LINE_CHARS) end
        return
    end
    local lines = doc.getTextBoxes and doc:getTextBoxes(page)
    if type(lines) ~= "table" then return end
    local words = {}
    for _, line in ipairs(lines) do
        for _, box in ipairs(line) do
            if box.word then table.insert(words, box.word) end
            if #words >= TIP_WORDS then break end
        end
        if #words >= TIP_WORDS then break end
    end
    if #words > 0 then return shorten(table.concat(words, " "), TIP_LINE_CHARS) end
end

local function headerLine(level)
    if level < 0 then return T(_("Back %1"), -level) end
    if level > 0 then return T(_("Forward %1"), level) end
    return _("Current location")
end

-- What the popup says about the place a number of steps away. Each line is
-- worked out once per slide, and only if it is wanted; anything that fails
-- (an old xpointer, a document without text) is left out.
local function describe(target, level)
    local cached = target.lines[level]
    if cached then return cached end
    local ui, location = target.ui, target.states[level].current
    local s = settings()
    local lines = { headerLine(level) }
    local ok, page = pcall(locationPage, ui, location)
    if not ok then page = nil end
    local function add(wanted, fn)
        if not (wanted and page) then return end
        local fine, line = pcall(fn)
        if fine and line and line ~= "" then table.insert(lines, line) end
    end
    add(s.loc_show_page, function() return pageLine(ui, location, page) end)
    add(s.loc_show_chapter, function() return chapterLine(ui, location, page) end)
    add(s.loc_show_bookmark, function() return bookmarkLine(ui, page) end)
    add(s.loc_show_text, function() return textLine(ui, location, page) end)
    target.lines[level] = lines
    target.pages[level] = page
    return lines
end

local requestRedraw -- set once the drawing code below exists

-- A thumbnail of the page a number of steps away, from KOReader's own
-- thumbnail maker (the one its page browser uses), if it has one ready. If
-- not, one is asked for, and the popup is redrawn when it arrives.
local function thumbnailFor(target, level)
    local ui, page = target.ui, target.pages[level]
    if not (page and ui.thumbnail and ui.thumbnail.getPageThumbnail) then return end
    local width = math.floor(Screen:getWidth() * (THUMBNAIL_SIZES[settings().loc_thumbnail_size] or THUMBNAIL_SIZES.medium))
    local height = math.floor(width * Screen:getHeight() / Screen:getWidth())
    local key = page .. ":" .. width
    if target.thumbs[key] == nil then
        target.thumbs[key] = false -- asked for
        pcall(function()
            ui.thumbnail:getPageThumbnail(page, width, height, THUMBNAIL_BATCH, function(tile, _, delayed)
                if not (tile and tile.bb) then return end
                target.thumbs[key] = tile.bb
                if delayed and requestRedraw then requestRedraw(target) end
            end)
        end)
    end
    return target.thumbs[key] or nil, width
end

local location = {
    target = function(ui)
        local states, min, max = locationStates(ui)
        return { ui = ui, states = states, min = min, max = max, lines = {}, pages = {}, thumbs = {} }
    end,
    range = function(t) return t.min, t.max end,
    travel_steps_for = function(t) return math.max(t.max - t.min, MIN_TRAVEL_STEPS) end,
    get = function() return 0 end,
    name = _("Location"),
    value = function(t, level) return headerLine(level) end,
    show_key = "show_location_tip",
    tip = true,
    -- Down or left is back, up or right is forward, unless reversed.
    sign = function() return settings().reverse_location and -1 or 1 end,
    hide_on_finish = true,
    done = function(t, level)
        if t.ui.thumbnail and t.ui.thumbnail.cancelPageThumbnailRequests then
            pcall(t.ui.thumbnail.cancelPageThumbnailRequests, t.ui.thumbnail, THUMBNAIL_BATCH)
        end
        if level == 0 then return end
        local state = t.states[level]
        UIManager:nextTick(function()
            local link = t.ui.link
            link.location_stack = state.back
            link.forward_location_stack = state.fwd
            t.ui:handleEvent(Event:new("RestoreBookLocation", state.current))
        end)
    end,
}

-- ── Location popup ──────────────────────────────────────────────────────────
-- A box in a fixed place at the bottom of the screen (raised above the bottom
-- strip when that is where the finger is sliding). The thumbnail goes above
-- the text on the side edges and to its left on the top and bottom ones, where
-- the box can also be drawn slanted. Like the level box it never takes input.
-- It changes size from place to place, so the page is drawn again under
-- wherever it was.

local LocationTip = WidgetContainer:extend{
    is_tip = true,
    toast = true,
}

function LocationTip:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
end

local function freeRotated(self)
    if self.rotated then
        self.rotated:free()
        self.rotated = nil
    end
end

-- The popup turned by angle degrees, counterclockwise (rising to the right),
-- into a buffer of its own: for each row, which span of it is the popup, so
-- that drawing it leaves the page around the slanted box alone.
local unpack = unpack or table.unpack -- luacheck: ignore

local function rotate(frame, w, h, angle)
    local src_type = Screen.bb and Screen.bb.getType and Screen.bb:getType() or Blitbuffer.TYPE_BB8
    local src = Blitbuffer.new(w, h, src_type)
    src:fill(Blitbuffer.COLOR_WHITE)
    frame:paintTo(src, 0, 0)
    local a = math.rad(angle)
    local c, s = math.cos(a), math.sin(a)
    -- Where the corners go: x' = x*c + y*s, y' = -x*s + y*c.
    local xs = { 0, w * c, h * s, w * c + h * s }
    local ys = { 0, -w * s, h * c, -w * s + h * c }
    local min_x, max_x = math.min(unpack(xs)), math.max(unpack(xs))
    local min_y, max_y = math.min(unpack(ys)), math.max(unpack(ys))
    local rw, rh = math.ceil(max_x - min_x), math.ceil(max_y - min_y)
    local dst = Blitbuffer.new(rw, rh, src_type)
    dst:fill(Blitbuffer.COLOR_WHITE)
    local spans = {}
    for j = 0, rh - 1 do
        local Y = j + min_y + 0.5
        local first, last
        for i = 0, rw - 1 do
            local X = i + min_x + 0.5
            local x = X * c - Y * s
            local y = X * s + Y * c
            if x >= 0 and x < w and y >= 0 and y < h then
                dst:setPixel(i, j, src:getPixel(math.floor(x), math.floor(y)))
                first = first or i
                last = i
            end
        end
        if first then spans[j] = { first, last } end
    end
    src:free()
    return dst, spans, rw, rh
end

-- Build the popup from what it should say, and put it in its place.
function LocationTip:update(spec)
    local content_key = table.concat(spec.lines, "\n") .. "|" .. tostring(spec.thumb) .. "|" .. tostring(spec.slant)
        .. "|" .. tostring(spec.vertical) .. "|" .. tostring(spec.edge)
    if content_key == self.content_key then return end
    self.content_key = content_key
    freeRotated(self)
    do
        local inner = math.floor(Screen:getWidth() * (spec.slant and TIP_SLANTED_WIDTH or TIP_WIDTH))
            - 2 * (Size.padding.default + Size.border.window)
        local thumb, gap = nil, Size.padding.default
        if spec.thumb then
            thumb = FrameContainer:new{
                bordersize = Size.border.thin,
                margin = 0,
                padding = 0,
                ImageWidget:new{
                    image = spec.thumb,
                    image_disposable = false,
                    original_in_nightmode = false,
                },
            }
        end
        -- Beside a thumbnail, the text has what is left of the width.
        local text_width = inner
        if thumb and not spec.vertical then
            text_width = math.max(inner - (spec.thumb_width or 0) - gap, math.floor(inner / 3))
        end
        local text = TextBoxWidget:new{
            text = table.concat(spec.lines, "\n"),
            face = Font:getFace("x_smallinfofont"),
            width = text_width,
        }
        local content = text
        if thumb and spec.vertical then
            -- Side edges: the page above the text.
            content = VerticalGroup:new{
                align = "left",
                thumb,
                VerticalSpan:new{ width = gap },
                text,
            }
        elseif thumb then
            -- Top and bottom edges: the page to the left of the text.
            content = HorizontalGroup:new{
                align = "center",
                thumb,
                HorizontalSpan:new{ width = gap },
                text,
            }
        end
        self.frame = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            bordersize = Size.border.window,
            radius = Size.radius.window,
            margin = 0,
            padding = Size.padding.default,
            content,
        }
        local size = self.frame:getSize()
        self.w, self.h = size.w, size.h
        if spec.slant then
            local ok, dst, spans, rw, rh = pcall(rotate, self.frame, self.w, self.h, spec.slant)
            if ok then
                self.rotated, self.spans = dst, spans
                self.w, self.h = rw, rh
            end
        end
    end
    -- Centered at the bottom of the screen; on the bottom edge, just above
    -- the strip the finger is in, so the finger does not cover it.
    local margin = Screen:scaleBySize(TIP_MARGIN)
    local bottom = Screen:getHeight()
    if spec.edge == "bottom_edge" then
        bottom = math.floor(Screen:getHeight() * (1 - EDGE))
    end
    local x = math.floor(math.max(0, (Screen:getWidth() - self.w) / 2))
    local y = math.floor(math.max(0, bottom - margin - self.h))
    local old = self.rect
    self.rect = Geom:new{ x = x, y = y, w = self.w, h = self.h }
    local region = old and old:combine(self.rect) or self.rect
    -- The page has to be drawn again under where the popup was.
    UIManager:setDirty("all", function() return spec.thumb and "ui" or "fast", region end)
end

function LocationTip:paintTo(bb, x, y)
    if not self.rect then return end
    if self.rotated then
        for j, span in pairs(self.spans) do
            bb:blitFrom(self.rotated, x + self.rect.x + span[1], y + self.rect.y + j, span[1], j, span[2] - span[1] + 1, 1)
        end
    elseif self.frame then
        self.frame:paintTo(bb, x + self.rect.x, y + self.rect.y)
    end
end

function LocationTip:onCloseWidget()
    freeRotated(self)
    if self.rect then
        local rect = self.rect
        UIManager:setDirty(nil, function() return "ui", rect end)
    end
end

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
    -- An edge that is off, or whose control has nothing to change here,
    -- returns nothing, so its touches are passed on untouched to whatever the
    -- gesture manager has there.
    local choice = settings()[edge]
    if choice == "brightness" and Device:hasFrontlight() then
        return brightness
    elseif choice == "warmth" and Device:hasFrontlight() and Device:hasNaturalLight() then
        return warmth
    elseif choice == "location" and hasHistory(ui) then
        -- In any book, as long as there is somewhere to go back or forward
        -- to; otherwise the swipe is left to the gesture manager.
        return location, edge
    elseif BOOK_CONTROLS[choice] and ui and ui.document and ui.rolling and ui.font then
        -- Only in a book whose text KOReader lays out itself. In a PDF, a
        -- comic, the file browser or a list there is no font size or
        -- spacing to change, so the swipe is left to the gesture manager.
        return BOOK_CONTROLS[choice]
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

local function drawTip()
    if box and not box.is_tip then hideBox() end
    local s = settings()
    local target, level = box_spec.target, box_spec.level
    local lines = describe(target, level)
    local thumb, thumb_width
    if s.loc_show_thumbnail then thumb, thumb_width = thumbnailFor(target, level) end
    local slant
    if s.loc_slant and not box_spec.vertical then slant = tonumber(s.loc_slant_angle) or 45 end
    if not box then
        box = LocationTip:new{}
        UIManager:show(box)
    end
    box:update{
        lines = lines,
        thumb = thumb,
        thumb_width = thumb_width,
        slant = slant,
        vertical = box_spec.vertical,
        edge = box_spec.edge,
    }
end

local function drawBox()
    if not (box_spec and box_spec.show_key and settings()[box_spec.show_key]) then return end
    UIManager:unschedule(hideBox)
    if box_spec.tip then return drawTip() end
    if box and (box.is_tip or box.name ~= box_spec.name) then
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

-- A thumbnail arrived: draw it, if the slide is still on the place it is for.
requestRedraw = function(target)
    if slide and box_spec and box_spec.target == target then drawBoxSoon() end
end

local finish

local function along(pos, vertical, sign)
    local p = vertical and -pos.y or pos.x
    return p * (sign or 1)
end

local function begin(key, control, ui, vertical, pos, edge)
    local target = control.target(ui)
    local min, max = control.range(target)
    local level = control.get(target)
    local sign = control.sign and control.sign() or 1
    slide = {
        key = key,
        control = control,
        target = target,
        vertical = vertical,
        sign = sign,
        min = min,
        max = max,
        start = level,
        -- Measured from here rather than from where the finger landed, so the
        -- light does not jump by the distance it took to be seen as a slide.
        anchor = along(pos, vertical, sign),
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
    if control.tip then
        box_spec.tip = true
        box_spec.target = target
        box_spec.edge = edge
        box_spec.vertical = vertical
    end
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
    local p = along(pos, slide.vertical, slide.sign)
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
    if slide and slide.control.tip then
        local ui = slide.target.ui
        if ui.thumbnail and ui.thumbnail.cancelPageThumbnailRequests then
            pcall(ui.thumbnail.cancelPageThumbnailRequests, ui.thumbnail, THUMBNAIL_BATCH)
        end
    end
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
        local control, edge = controlAt(ges.start_pos, vertical, ui)
        if not control then
            -- Not on an edge, or not heading along it (sideways off a side
            -- edge is a page turn, and down off the top opens the menu):
            -- leave this touch alone until it lifts, even if it turns.
            passed_on = key
            return false
        end
        begin(key, control, ui, vertical, ges.pos, edge)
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
    local control, edge = controlAt(ges.pos, vertical, ui)
    if not control then return false end
    begin(touchKey(ges.pos), control, ui, vertical, ges.pos, edge)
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
    -- font size edge leaves the slide to the list.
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
    { value = "brightness", text = _("Brightness"), needs_light = true },
    { value = "warmth", text = _("Warmth"), needs_light = true, needs_warmth = true },
    { value = "font_size", text = _("Font size") },
    { value = "line_spacing", text = _("Line spacing") },
    { value = "font_weight", text = _("Font weight") },
    { value = "word_spacing", text = _("Word spacing") },
    { value = "location", text = _("Back/forward") },
    { value = "off", text = _("Off") },
}

-- What an edge actually does on this device: warmth counts as off where
-- there is no warmth to change.
local function edgeChoice(key)
    local choice = settings()[key]
    if (choice == "brightness" or choice == "warmth") and not Device:hasFrontlight() then return "off" end
    if choice == "warmth" and not Device:hasNaturalLight() then return "off" end
    return choice
end

local BOOK_HELP = _("Font size, line spacing, font weight and word spacing work in books whose text KOReader lays out itself, such as EPUBs, and go through the same values as KOReader's own buttons for them. The book takes the new value when you lift your finger. Elsewhere (PDFs, comics, the file browser), and when set to Off, the edge is left to whatever is set in the gesture manager.")
local LOCATION_HELP = _("Back/forward walks through KOReader's location history (the places you jumped from and to by following links, searching or using the table of contents), as many places as you slide. The book goes to the last one when you lift your finger. With no history, the edge is left to the gesture manager.")
local SIDE_HELP = _("Slide up for more, down for less. For Back/forward, down is back and up is forward.") .. " " .. BOOK_HELP .. "\n\n" .. LOCATION_HELP
local TOP_BOTTOM_HELP = _("Slide right for more, left for less. For Back/forward, left is back and right is forward. Sliding down from the top or up from the bottom still opens KOReader's menus.") .. " " .. BOOK_HELP .. "\n\n" .. LOCATION_HELP

-- One menu line per edge, showing its current choice, that opens a short
-- list to pick from.
local function edgeMenuItem(key, label, help)
    local choices = {}
    for _, choice in ipairs(EDGE_CHOICES) do
        if (not choice.needs_warmth or Device:hasNaturalLight())
            and (not choice.needs_light or Device:hasFrontlight()) then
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

local function toggleItem(text, key, help, enabled_key)
    return {
        text = text,
        help_text = help,
        enabled_func = function()
            return settings().enabled and (not enabled_key or settings()[enabled_key])
        end,
        checked_func = function() return settings()[key] end,
        callback = function() saveSetting(key, not settings()[key]) end,
        keep_menu_open = true,
    }
end

local function radioItem(text, key, choices, enabled_key)
    local sub = {}
    for _, choice in ipairs(choices) do
        table.insert(sub, {
            text = choice.text,
            radio = true,
            keep_menu_open = true,
            checked_func = function() return settings()[key] == choice.value end,
            callback = function() saveSetting(key, choice.value) end,
        })
    end
    return {
        text_func = function()
            for _, choice in ipairs(choices) do
                if settings()[key] == choice.value then return text .. ": " .. choice.text end
            end
            return text
        end,
        enabled_func = function()
            return settings().enabled and (not enabled_key or settings()[enabled_key])
        end,
        sub_item_table = sub,
    }
end

local function locationMenu()
    return {
        text = _("Back/forward settings"),
        enabled_func = function() return settings().enabled end,
        sub_item_table = {
            toggleItem(_("Reverse direction"), "reverse_location",
                _("By default, down or left goes back and up or right goes forward. This swaps them, on every edge set to Back/forward.")),
            toggleItem(_("Show popup while sliding"), "show_location_tip",
                _("A box at the bottom of the screen about the place you would go to, changing with every step. On the bottom edge it sits just above your finger.")),
            toggleItem(_("Page number"), "loc_show_page", nil, "show_location_tip"),
            toggleItem(_("Chapter"), "loc_show_chapter",
                _("Where the place is in the table of contents, from the top level down."), "show_location_tip"),
            toggleItem(_("Nearest bookmark or note"), "loc_show_bookmark",
                _("The bookmark, highlight or note closest to the place, with its page."), "show_location_tip"),
            toggleItem(_("Text at the location"), "loc_show_text",
                _("The first words there: where the link was, for a place you left by following a link, or else the top of the page."), "show_location_tip"),
            toggleItem(_("Page thumbnail"), "loc_show_thumbnail",
                _("A small picture of the page, made by KOReader's page browser: above the text on the side edges, to its left on the top and bottom ones. The first time a page is shown it may take a moment to appear."), "show_location_tip"),
            radioItem(_("Thumbnail size"), "loc_thumbnail_size", {
                { value = "small", text = _("Small") },
                { value = "medium", text = _("Medium") },
                { value = "large", text = _("Large") },
            }, "loc_show_thumbnail"),
            toggleItem(_("Slant on top/bottom edges"), "loc_slant",
                _("On the top and bottom edges, draw the popup at an angle, rising to the right."), "show_location_tip"),
            radioItem(_("Slant angle"), "loc_slant_angle", {
                { value = 30, text = "30°" },
                { value = 45, text = "45°" },
                { value = 60, text = "60°" },
                { value = 90, text = "90°" },
            }, "loc_slant"),
        },
    }
end

function LiveLight:addToMainMenu(menu_items)
    menu_items.livelight = {
        text = _("LiveLight"),
        sorting_hint = "taps_and_gestures",
        sub_item_table = {
            {
                text = _("Enable LiveLight"),
                help_text = _("Slide a finger up or down the left edge for brightness, or the right edge for warmth. Each edge, the top and bottom ones included, can be set below to brightness, warmth, font size, line spacing, font weight, word spacing or back/forward through the location history. The light follows your finger as it moves. When this is off, the edges go back to whatever is set in the gesture manager."),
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
            locationMenu(),
        },
    }
end

return LiveLight
