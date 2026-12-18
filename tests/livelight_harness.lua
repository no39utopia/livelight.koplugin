-- Off-device simulation for livelight.koplugin: a fake screen, a fake light
-- that records every change, a fake clock, and a finger that produces the
-- same pan / pan_release / swipe events KOReader's gesture detector does.
local js = require("js")
local PLUGIN = js.global.PLUGIN_DIR

local W, H = 1072, 1448 -- Clara BW
local PAN_THRESHOLD = 66 -- how far a finger moves before KOReader calls it a pan

local now = 0
local tasks, shown, dirty, light_log = {}, {}, {}, {}
local settings = {}
G_reader_settings = {
    readSetting = function(_, k) return settings[k] end,
    saveSetting = function(_, k, v) settings[k] = v end,
}

local has_warmth = true
local has_light = true
local powerd = {
    fl_min = 0, fl_max = 100, fl_intensity = 40, is_fl_on = true,
    fl_warmth_min = 0, fl_warmth_max = 10, fl_warmth = 50, warmth_scale = 10,
}
function powerd:frontlightIntensity() if not self.is_fl_on then return 0 end return self.fl_intensity end
function powerd:setIntensity(n)
    if n == self:frontlightIntensity() then return false end
    self.fl_intensity = n; self.is_fl_on = true
    light_log[#light_log + 1] = "b" .. n
    return true
end
function powerd:turnOffFrontlight()
    if not self.is_fl_on then return false end
    self.is_fl_on = false
    light_log[#light_log + 1] = "off"
    return true
end
function powerd:frontlightWarmth() return self.fl_warmth end
function powerd:toNativeWarmth(w) return math.floor(w / self.warmth_scale + 0.5) end
function powerd:fromNativeWarmth(n) return math.floor(n * self.warmth_scale + 0.5) end
function powerd:setWarmth(w)
    if w == self.fl_warmth then return false end
    self.fl_warmth = w
    light_log[#light_log + 1] = "w" .. self:toNativeWarmth(w)
    return true
end
function powerd:updateResumeFrontlightState() light_log[#light_log + 1] = "resume-state" end

local function widgetClass()
    local cls = {}
    cls.extend = function(base, o) o = o or {}; setmetatable(o, { __index = base }); return o end
    cls.new = function(base, o) o = o or {}; setmetatable(o, { __index = base }); o.dimen = o.dimen or {}; if o.init then o:init() end; return o end
    cls.getSize = function() return { w = 200, h = 40 } end
    cls.setText = function(self, text) self.text = text end
    cls.free = function() end
    cls.paintTo = function() end
    return cls
end
-- KOReader's list widget, as far as gestures go: it swallows every pan, and a
-- downward swipe closes it.
local menu_log = {}
local MenuStub = {}
function MenuStub:onPan(arg, ges) menu_log[#menu_log + 1] = ges.mousewheel_direction and "wheel" or "pan"; return true end
function MenuStub:onSwipe(arg, ges) menu_log[#menu_log + 1] = ges.direction == "south" and "closed" or "swipe" end
function MenuStub:onMultiSwipe(arg, ges) menu_log[#menu_log + 1] = "closed"; return true end
local stubs = {
    ["ui/widget/menu"] = MenuStub,
    ["ui/gesturerange"] = { new = function(_, o) return o end },
    ["gettext"] = function(s) return s end,
    ["ui/event"] = { new = function(_, name, arg) return { name = name, arg = arg } end },
    -- Enough of a pixel buffer to turn the location popup: it remembers
    -- pixels set and counts the rows blitted out of it.
    ["ffi/blitbuffer"] = {
        COLOR_WHITE = 1, TYPE_BB8 = 8,
        new = function(w, h)
            return {
                w = w, h = h, px = {}, blits = 0,
                fill = function() end,
                getPixel = function(self, x, y) return self.px[y * 100000 + x] or 0 end,
                setPixel = function(self, x, y, c) self.px[y * 100000 + x] = c end,
                blitFrom = function(self) self.blits = self.blits + 1 end,
                free = function(self) self.freed = true end,
            }
        end,
    },
    ["ffi/util"] = { template = function(str, ...)
        local params = { ... }
        return (str:gsub("%%([1-9][0-9]?)", function(i) return tostring(params[tonumber(i)]) end))
    end },
    ["optmath"] = { round = function(n) return math.floor(n + 0.5) end },
    ["device"] = {
        screen = { getWidth = function() return W end, getHeight = function() return H end, scaleBySize = function(_, n) return n * 2 end },
        hasFrontlight = function() return has_light end,
        isTouchDevice = function() return true end,
        hasNaturalLight = function() return has_warmth end,
        getPowerDevice = function() return powerd end,
    },
    ["ui/font"] = { getFace = function(_, name, size) return { name = name, size = size } end },
    ["ui/geometry"] = { new = function(_, o)
        o.combine = function(a, b)
            local x, y = math.min(a.x, b.x), math.min(a.y, b.y)
            local r = { x = x, y = y, w = math.max(a.x + a.w, b.x + b.w) - x, h = math.max(a.y + a.h, b.y + b.h) - y }
            return r
        end
        return o
    end },
    ["ui/widget/textboxwidget"] = widgetClass(),
    ["ui/widget/imagewidget"] = widgetClass(),
    ["ui/size"] = { border = { window = 2, thin = 1 }, radius = { window = 7 }, padding = { large = 10, default = 5 }, span = { horizontal_default = 10 } },
    ["ui/widget/horizontalgroup"] = widgetClass(),
    ["ui/widget/container/leftcontainer"] = widgetClass(),
    ["ui/widget/horizontalspan"] = widgetClass(),
    ["ui/widget/container/centercontainer"] = widgetClass(),
    ["ui/widget/container/framecontainer"] = widgetClass(),
    ["ui/widget/container/widgetcontainer"] = widgetClass(),
    ["ui/widget/textwidget"] = widgetClass(),
    ["ui/widget/verticalgroup"] = widgetClass(),
    ["ui/widget/verticalspan"] = widgetClass(),
    ["ui/uimanager"] = {
        scheduleIn = function(_, delay, fn) tasks[#tasks + 1] = { at = now + delay, fn = fn } end,
        nextTick = function(_, fn) tasks[#tasks + 1] = { at = now, fn = fn } end,
        unschedule = function(_, fn) for i = #tasks, 1, -1 do if tasks[i].fn == fn then table.remove(tasks, i) end end end,
        show = function(_, w) shown[#shown + 1] = w; w.visible = true; if w.onShow then w:onShow() end end,
        close = function(_, w) w.visible = false; if w.onCloseWidget then w:onCloseWidget() end end,
        -- Record what would be redrawn: the text on screen and the e-ink mode.
        setDirty = function(_, w, fn)
            local mode, region = fn()
            if type(w) ~= "table" or w.is_tip then
                -- The location popup, or the whole screen under it.
                dirty[#dirty + 1] = { mode = mode, at = now, part = w == "all" and "all" or "page", region = region }
                return
            end
            dirty[#dirty + 1] = {
                text = w and (w.name .. " " .. w.number.text), mode = mode, at = now,
                -- which part of the screen: just the number, or the whole box
                part = w and (region == w.number_slot.dimen and "number" or region == w.word_slot.dimen and "word" or region == w.frame.dimen and "box" or "?") or "page",
                word = w and w.word.text,
            }
        end,
    },
}
local real_require = require
function require(name) if stubs[name] ~= nil then return stubs[name] end return real_require(name) end

local function advance(seconds)
    local target = now + seconds
    while true do
        local due
        for i, t in ipairs(tasks) do if t.at <= target and (not due or t.at < tasks[due].at) then due = i end end
        if not due then break end
        local t = table.remove(tasks, due)
        now = math.max(now, t.at)
        t.fn()
    end
    now = target
end

local L = dofile(PLUGIN .. "/main.lua")

-- The plugin's zones, as registered on a fake reader.
local zones, zone_order = {}, {}
-- A book KOReader lays out itself: font size changes arrive as events.
local font_events = {}
local function rollingBook(size)
    local ui = {
        document = {},
        rolling = {},
        font = { font_face = "Noto Serif", configurable = {
            font_size = size, line_spacing = 100, font_base_weight = 0, word_spacing = { 95, 75 },
        } },
    }
    function ui:handleEvent(ev)
        local arg = type(ev.arg) == "table" and table.concat(ev.arg, "/") or tostring(ev.arg)
        font_events[#font_events + 1] = ev.name .. " " .. arg
        local c = self.font.configurable
        if ev.name == "SetFontSize" then c.font_size = ev.arg end
        if ev.name == "SetLineSpace" then c.line_spacing = ev.arg end
        if ev.name == "SetFontBaseWeight" then c.font_base_weight = ev.arg end
        if ev.name == "SetWordSpacing" then c.word_spacing = ev.arg end
        return true
    end
    return ui
end
local function newPlugin(document, ui)
    zones, zone_order = {}, {}
    ui = ui or {}
    ui.document = ui.document or document
    return L:new{ ui = setmetatable({
        document = ui.document,
        menu = { registerToMainMenu = function() end },
        registerTouchZones = function(_, list)
            for _, z in ipairs(list) do zones[z.ges] = z; zone_order[#zone_order + 1] = z.id end
        end,
    }, { __index = ui }) }
end

-- A finger. down() then to() any number of times then lift() or flick().
-- Each call returns whether the plugin kept the event (true) or passed it on.
local finger = {}
local function down(x, y) finger = { x0 = x, y0 = y, x = x, y = y, panning = false } end
local function to(x, y)
    finger.x, finger.y = x, y
    if not finger.panning then
        if math.abs(x - finger.x0) < PAN_THRESHOLD and math.abs(y - finger.y0) < PAN_THRESHOLD then return nil end
        finger.panning = true
    end
    return zones.pan.handler({
        ges = "pan",
        start_pos = { x = finger.x0, y = finger.y0 },
        pos = { x = x, y = y },
        relative = { x = x - finger.x0, y = y - finger.y0 },
    })
end
-- Slide in small steps, as a real finger does, pausing between events.
local function slide(x, y, pause)
    local kept
    local steps = math.max(1, math.floor(math.max(math.abs(y - finger.y), math.abs(x - finger.x)) / 10))
    local fx, fy = finger.x, finger.y
    for i = 1, steps do
        local r = to(fx + (x - fx) * i / steps, fy + (y - fy) * i / steps)
        if r ~= nil then kept = r end
        advance(pause or 0.01)
    end
    return kept
end
local function lift() return zones.pan_release.handler({ ges = "pan_release", pos = { x = finger.x, y = finger.y } }) end
local function direction()
    local dx, dy = finger.x - finger.x0, finger.y - finger.y0
    if math.abs(dy) >= math.abs(dx) then return dy < 0 and "north" or "south" end
    return dx < 0 and "west" or "east"
end
local function flick(kind)
    kind = kind or "swipe"
    return zones[kind].handler({
        ges = kind,
        pos = { x = finger.x0, y = finger.y0 },
        end_pos = { x = finger.x, y = finger.y },
        direction = direction(),
    })
end

local failures = 0
local function check(label, cond, extra)
    if cond then print("  ok    " .. label) else failures = failures + 1; print("  FAIL  " .. label .. (extra and ("  -> " .. tostring(extra)) or "")) end
end
local function log() return table.concat(light_log, ",") end
local function boxVisible() return shown[#shown] ~= nil and shown[#shown].visible == true end
local function boxText() return boxVisible() and (shown[#shown].name .. " " .. shown[#shown].number.text) or nil end
local plugin
local function fresh(case)
    print("\n== " .. case)
    advance(5)
    if plugin then plugin:onSuspend() end
    tasks, shown, dirty, light_log = {}, {}, {}, {}
    settings = {}
    has_warmth = true
    has_light = true
    powerd.fl_intensity, powerd.is_fl_on, powerd.fl_warmth = 40, true, 50
    plugin = newPlugin()
end

local LEFT, RIGHT, MIDDLE = 40, W - 40, W / 2
local FULL = H * 0.7 -- finger travel for the whole range

do
    fresh("left edge, sliding up: brightness follows the finger before it lifts")
    down(LEFT, 1000)
    check("small wobble under the pan threshold does nothing", to(LEFT, 960) == nil and #light_log == 0)
    local kept = slide(LEFT, 1000 - PAN_THRESHOLD - 1)
    check("the plugin keeps the slide", kept == true)
    check("no jump at the moment the slide is recognized", powerd.fl_intensity == 40, powerd.fl_intensity)
    slide(LEFT, 1000 - PAN_THRESHOLD - FULL * 0.2)
    check("a fifth of the travel is +20, set while the finger is still down", powerd.fl_intensity == 60, powerd.fl_intensity)
    local steps = 0
    for _, e in ipairs(light_log) do if e:sub(1, 1) == "b" then steps = steps + 1 end end
    check("it got there one step at a time, not in a jump", steps == 20, steps)
    check("lifting is kept too", lift() == true)
    check("level unchanged by the lift, resume state recorded once", powerd.fl_intensity == 60 and light_log[#light_log] == "resume-state")
end
do
    fresh("left edge, quick slide that ends as a swipe")
    down(LEFT, 1000)
    slide(LEFT, 700, 0.001)
    local before = powerd.fl_intensity
    check("brightness went up during the slide", before > 40, before)
    check("the closing swipe is kept, so the Gestures plugin does not add its jump", flick() == true)
    check("and changes nothing more", powerd.fl_intensity == before, powerd.fl_intensity)
end
do
    fresh("left edge, up then back down ends as a multiswipe")
    down(LEFT, 1000)
    slide(LEFT, 700); slide(LEFT, 900)
    check("the multiswipe is kept", flick("multiswipe") == true)
    down(MIDDLE, 1000); slide(MIDDLE, 700); slide(MIDDLE, 900)
    check("a multiswipe elsewhere is passed on", flick("multiswipe") == false)
end
do
    fresh("right edge: warmth in the device's own steps")
    down(RIGHT, 800)
    slide(RIGHT, 800 - PAN_THRESHOLD - FULL * 0.3)
    check("three tenths of the travel is +3 of 10", powerd:toNativeWarmth(powerd.fl_warmth) == 8, log())
    check("each step set once", log() == "w6,w7,w8", log())
    slide(RIGHT, 800 - PAN_THRESHOLD + FULL * 0.2)
    check("sliding down past the start goes cooler", powerd:toNativeWarmth(powerd.fl_warmth) == 3, log())
    lift()
    check("brightness untouched", powerd.fl_intensity == 40)
end
do
    fresh("sideways from the left edge (a page turn) is left alone")
    down(LEFT, 800)
    check("pan passed on", slide(500, 810) == false)
    check("still passed on if it turns vertical afterward", slide(500, 400) == false)
    check("swipe passed on", flick() == false)
    check("light untouched, nothing drawn", #light_log == 0 and #shown == 0)
    down(LEFT, 800)
    check("the next touch at the edge is judged afresh", slide(LEFT, 600) == true)
    lift()
end
do
    fresh("vertical slide in the middle of the page is left alone")
    down(MIDDLE, 1000)
    check("pan passed on", slide(MIDDLE, 600) == false)
    check("pan release passed on", lift() == false)
    check("light untouched", #light_log == 0)
end
do
    fresh("the finger may wander off the strip once the slide has started")
    down(LEFT, 1000)
    slide(LEFT, 900)
    check("still kept and still changing out in the page", slide(400, 700) == true and powerd.fl_intensity > 50, powerd.fl_intensity)
    lift()
end
do
    fresh("top of the range: stops at 100, and turning back works at once")
    powerd.fl_intensity = 90
    down(LEFT, 1300)
    slide(LEFT, 300)
    check("stops at 100", powerd.fl_intensity == 100, powerd.fl_intensity)
    slide(LEFT, 300 + FULL * 0.1)
    check("a tenth of the travel back down is 90, without retracing the overshoot", powerd.fl_intensity == 90, powerd.fl_intensity)
    lift()
end
do
    fresh("bottom of the range: zero switches the light off, up brings it back")
    powerd.fl_intensity = 5
    down(LEFT, 400)
    slide(LEFT, 800)
    check("light switched off, once", powerd.is_fl_on == false and log():find("off", 1, true) and not log():find("off.*off"), log())
    check("box says 0", boxText() == "Brightness 0", boxText())
    slide(LEFT, 800 - FULL * 0.1)
    check("sliding up from off turns it on at 10", powerd.is_fl_on and powerd.fl_intensity == 10, log())
    lift()
    fresh("starting with the light off")
    powerd.is_fl_on = false
    down(LEFT, 1000); slide(LEFT, 1000 - PAN_THRESHOLD - 1); slide(LEFT, 1000 - PAN_THRESHOLD - 1 - FULL * 0.25); lift()
    check("counts up from zero, not from the remembered level", powerd.is_fl_on and powerd.fl_intensity == 25, log())
end
do
    fresh("level box: there at once, live but not flooding the screen")
    down(LEFT, 1000)
    slide(LEFT, 1000 - PAN_THRESHOLD - 1)
    check("box appears as soon as the slide is recognized, with the current level", boxText() == "Brightness 40", boxText())
    check("in the fast mode, and without its word yet", #dirty == 1 and dirty[1].mode == "fast" and dirty[1].part == "box" and dirty[1].word == "", #dirty)
    dirty = {}
    slide(LEFT, 1000 - PAN_THRESHOLD - FULL * 0.5, 0.01) -- 50 steps in about half a second
    check("light changed 50 times", powerd.fl_intensity == 90, powerd.fl_intensity)
    local words, numbers, all_fast, rising, last = 0, 0, true, true, 40
    for _, d in ipairs(dirty) do
        if d.part == "word" then
            words = words + 1
            if d.mode ~= "ui" or d.word ~= "Brightness" then words = -99 end
        else
            numbers = numbers + 1
            if d.mode ~= "fast" or d.part ~= "number" then all_fast = false end
            local n = tonumber(d.text:match("(%d+)$"))
            if n < last then rising = false end
            last = n
        end
    end
    check("the word is added once, a moment later, in the smooth mode and by itself", words == 1, words)
    check("number redrawn a handful of times, not 50", numbers >= 2 and numbers <= 5, numbers)
    check("every one of those is fast and covers the number only", all_fast)
    check("the numbers shown climb with the finger", rising and last > 40, last)
    advance(0.2)
    check("when the finger pauses, the box catches up to the true level", boxText() == "Brightness 90", boxText())
    dirty = {}
    advance(3)
    check("and is then left alone, however long the finger rests", #dirty == 0, #dirty)
    lift()
    check("lifting redraws nothing when the number is already right", #dirty == 0, #dirty)
    advance(0.5)
    check("box still there half a second later", boxVisible())
    dirty = {}
    advance(0.6)
    check("then gone, and the page underneath redrawn cleanly", not boxVisible() and #dirty == 1 and dirty[1].mode == "ui" and dirty[1].part == "page")
    check("only one box was ever created", #shown == 1, #shown)
    down(LEFT, 1000); slide(LEFT, 700, 0.001); dirty = {}; lift()
    check("a lift that arrives before the last number was drawn draws it, fast", #dirty == 1 and dirty[1].mode == "fast" and dirty[1].part == "number" and dirty[1].text == boxText(), #dirty)
end
do
    fresh("a slide shorter than the wait for the word")
    down(LEFT, 1000); slide(LEFT, 900, 0.0005); lift()
    dirty = {}
    advance(0.2)
    check("the word is still added while the box lingers", #dirty == 1 and dirty[1].part == "word" and dirty[1].mode == "ui", #dirty)
    advance(1); dirty = {}
    advance(1)
    check("and not after the box has gone", #dirty == 0 and #tasks == 0, #tasks)
end
do
    fresh("a second slide before the box has gone reuses it")
    down(LEFT, 1000); slide(LEFT, 900); lift()
    advance(0.5)
    down(RIGHT, 1000); slide(RIGHT, 1000 - PAN_THRESHOLD - FULL * 0.1)
    advance(1.5)
    check("the warmth box is sized for warmth's own top value, not brightness's", shown[2].widest_value == "10" and shown[1].widest_value == "100", shown[2].widest_value)
    check("a fresh box replaces it, showing warmth, and stays while the slide is going", boxText() == "Warmth 6" and #shown == 2 and not shown[1].visible, boxText())
    lift(); advance(1.1)
    check("gone after that one ends", not boxVisible())
end
do
    fresh("quick flick, too fast to be seen as a slide")
    down(LEFT, 1000); finger.y = 1000 - FULL * 0.3
    check("kept", flick() == true)
    check("applies the whole distance", powerd.fl_intensity == 70, powerd.fl_intensity)
    check("box shown with the result, then removed", boxText() == "Brightness 70", boxText())
    advance(1.1); check("box gone", not boxVisible())
    down(LEFT, 1000); finger.x = 500
    check("a sideways flick from the edge is passed on", flick() == false and powerd.fl_intensity == 70)
    down(MIDDLE, 1000); finger.y = 500
    check("a vertical flick in the middle is passed on", flick() == false and powerd.fl_intensity == 70)
end
do
    fresh("box turned off in settings")
    settings.livelight = { enabled = true, show_level = false }
    down(LEFT, 1000); slide(LEFT, 700); lift()
    check("light changes, nothing drawn", powerd.fl_intensity > 40 and #shown == 0 and #dirty == 0)
end
do
    fresh("plugin turned off in settings")
    settings.livelight = { enabled = false }
    down(LEFT, 1000)
    check("pan passed on", slide(LEFT, 700) == false)
    check("swipe passed on to the Gestures plugin", flick() == false)
    check("light untouched", #light_log == 0)
end
do
    fresh("device without warmth")
    has_warmth = false
    down(RIGHT, 1000)
    check("right edge passed on", slide(RIGHT, 700) == false and lift() == false and #light_log == 0)
    down(LEFT, 1000)
    check("left edge still works", slide(LEFT, 700) == true and powerd.fl_intensity > 40)
    lift()
end
do
    fresh("a slide whose lift never arrives does not leak into the next touch")
    down(LEFT, 1000); slide(LEFT, 800)
    local level = powerd.fl_intensity
    down(MIDDLE, 1000)
    check("next touch, in the middle, is passed on", slide(MIDDLE, 600) == false)
    check("and does not move the light", powerd.fl_intensity == level, powerd.fl_intensity)
    advance(1.1); check("the stale box is cleared", not boxVisible())
end
do
    fresh("device sleeps mid-slide")
    down(LEFT, 1000); slide(LEFT, 800)
    plugin:onSuspend()
    check("box removed, nothing left scheduled", not boxVisible() and #tasks == 0, #tasks)
end
do
    fresh("zones and menu")
    local function has(list, id) for _, v in ipairs(list) do if v == id then return true end end return false end
    check("four zones registered", #zone_order == 4, table.concat(zone_order, ","))
    -- Bookshelf's rule for which of the file browser's zones it will offer a touch to.
    local function bookshelfAllows(id) return id:find("^filemanager_") ~= nil end
    local allowed = 0
    for _, id in ipairs(zone_order) do if bookshelfAllows(id) then allowed = allowed + 1 end end
    check("in the file browser, all four are named so that a home screen on top passes touches to them", allowed == 4, table.concat(zone_order, ","))
    newPlugin({})
    allowed = 0
    for _, id in ipairs(zone_order) do if bookshelfAllows(id) or id:find("^readermenu_") then allowed = allowed + 1 end end
    check("in a book they keep their own names", allowed == 0 and #zone_order == 4, table.concat(zone_order, ","))
    plugin = newPlugin()
    check("all cover the whole screen", zones.pan.screen_zone.ratio_w == 1 and zones.swipe.screen_zone.ratio_h == 1)
    check("pan is ahead of the reader's page and scroll pans", has(zones.pan.overrides, "paging_pan") and has(zones.pan.overrides, "rolling_pan"))
    check("swipe is ahead of the Gestures plugin's four edge swipes",
        has(zones.swipe.overrides, "one_finger_swipe_left_edge_up") and has(zones.swipe.overrides, "one_finger_swipe_left_edge_down")
        and has(zones.swipe.overrides, "one_finger_swipe_right_edge_up") and has(zones.swipe.overrides, "one_finger_swipe_right_edge_down"))
    check("and of page-turn swipes", has(zones.swipe.overrides, "paging_swipe") and has(zones.swipe.overrides, "rolling_swipe"))
    check("multiswipe is ahead of the Gestures plugin's", has(zones.multiswipe.overrides, "multiswipe"))
    local items = {}
    plugin:addToMainMenu(items)
    local sub = items.livelight.sub_item_table
    check("menu entry is named LiveLight", items.livelight.text == "LiveLight")
    check("under Taps and gestures with eight items", items.livelight.sorting_hint == "taps_and_gestures" and #sub == 8)
    check("both on by default", sub[1].checked_func() and sub[2].checked_func())
    check("edges show their choice: brightness left, warmth right", sub[3].text_func() == "Left edge: Brightness" and sub[4].text_func() == "Right edge: Warmth", sub[3].text_func())
    local right = sub[4].sub_item_table
    check("each edge offers brightness, warmth, font size, line spacing, font weight, word spacing, back/forward or off, as radio buttons", #right == 8 and right[1].text == "Brightness" and right[2].text == "Warmth" and right[3].text == "Font size" and right[4].text == "Line spacing" and right[5].text == "Font weight" and right[6].text == "Word spacing" and right[7].text == "Back/forward" and right[8].text == "Off" and right[8].radio)
    check("only the current choice is marked", right[2].checked_func() and not right[1].checked_func() and not right[3].checked_func() and not right[8].checked_func())
    right[8].callback()
    check("picking Off is saved and shown on the edge's line", settings.livelight.right_edge == "off" and sub[4].text_func() == "Right edge: Off" and right[8].checked_func())
    check("the choice list stays open to show the new mark", right[8].keep_menu_open == true)
    right[3].callback()
    check("picking Font size is saved and shown", settings.livelight.right_edge == "font_size" and sub[4].text_func() == "Right edge: Font size")
    right[2].callback()
    check("every label is short enough for the menu", #sub[1].text <= 26 and #sub[2].text <= 26 and #sub[3].text_func() <= 26 and #"Right edge: Brightness" <= 26)
    check("edge lines usable while the plugin is on", sub[3].enabled_func() == true and sub[4].enabled_func() == true)
    sub[2].callback(); check("box toggle saved", settings.livelight.show_level == false); sub[2].callback()
    sub[1].callback(); check("main toggle saved; box toggle grayed out with it", settings.livelight.enabled == false and sub[2].enabled_func() == false)
    sub[1].callback(); check("and back on", settings.livelight.enabled == true and sub[2].enabled_func() == true)
    check("top and bottom edges listed after the side ones, off by default", sub[5].text_func() == "Top edge: Off" and sub[6].text_func() == "Bottom edge: Off", sub[5].text_func())
    local longest = 0
    for _, edge in ipairs({ 3, 4, 5, 6 }) do
        for _, choice in ipairs(sub[edge].sub_item_table) do
            choice.callback(); longest = math.max(longest, #sub[edge].text_func())
        end
    end
    check("every edge line fits the menu whatever it is set to", longest <= 26, longest)
    settings.livelight.left_edge, settings.livelight.right_edge = "brightness", "warmth"
    settings.livelight.top_edge, settings.livelight.bottom_edge = "off", "off"
    check("font size preview on by default, after the edges", sub[7].text == "Show font size preview" and sub[7].checked_func())
    sub[7].callback(); check("preview toggle saved", settings.livelight.show_font_preview == false); sub[7].callback()
end

do
    fresh("sides swapped in settings")
    settings.livelight = { swap_sides = true }
    down(LEFT, 800); slide(LEFT, 800 - PAN_THRESHOLD - 1); slide(LEFT, 800 - PAN_THRESHOLD - 1 - FULL * 0.3)
    check("left edge is now warmth", powerd:toNativeWarmth(powerd.fl_warmth) == 8 and powerd.fl_intensity == 40, log())
    check("and the box says so", boxText() == "Warmth 8", boxText())
    lift(); advance(1.1)
    down(RIGHT, 800); slide(RIGHT, 800 - PAN_THRESHOLD - 1); slide(RIGHT, 800 - PAN_THRESHOLD - 1 - FULL * 0.2)
    check("right edge is now brightness", powerd.fl_intensity == 60 and powerd:toNativeWarmth(powerd.fl_warmth) == 8, log())
    lift()
    down(MIDDLE, 800)
    check("the middle is still left alone", slide(MIDDLE, 500) == false)
    lift()
    fresh("sides swapped on a device without warmth")
    settings.livelight = { swap_sides = true }
    has_warmth = false
    down(LEFT, 800)
    check("left edge, which would be warmth, is passed on", slide(LEFT, 500) == false and #light_log == 0)
    lift()
    down(RIGHT, 800)
    check("right edge is brightness", slide(RIGHT, 500) == true and powerd.fl_intensity > 40)
    lift()
end
do
    fresh("one edge turned off")
    settings.livelight = { left_edge = "brightness", right_edge = "off" }
    down(RIGHT, 1000)
    check("right edge pan passed on to the gesture manager", slide(RIGHT, 700) == false and lift() == false and #light_log == 0)
    down(RIGHT, 1000)
    check("right edge flick passed on too", flick() == false and #light_log == 0)
    down(LEFT, 1000)
    check("left edge still brightness", slide(LEFT, 700) == true and powerd.fl_intensity > 40)
    lift()
    fresh("both edges brightness")
    settings.livelight = { left_edge = "brightness", right_edge = "brightness" }
    down(RIGHT, 1000)
    check("right edge is brightness as well", slide(RIGHT, 700) == true and powerd.fl_intensity > 40 and powerd.fl_warmth == 50)
    lift()
    fresh("edge menu on a device without warmth")
    has_warmth = false
    local items = {}
    plugin:addToMainMenu(items)
    local sub = items.livelight.sub_item_table
    check("warmth is not offered", #sub[4].sub_item_table == 7 and sub[4].sub_item_table[7].text == "Off")
    check("and the right edge, set to warmth by default, says Off", sub[4].text_func() == "Right edge: Off" and sub[4].sub_item_table[7].checked_func())
    sub[4].sub_item_table[1].callback()
    down(RIGHT, 1000)
    check("choosing brightness there makes the right edge work", slide(RIGHT, 700) == true and powerd.fl_intensity > 40)
    lift()
end
do
    fresh("a device with 24 brightness levels, like a Kindle")
    powerd.fl_max, powerd.fl_intensity = 24, 10
    down(LEFT, 1000); slide(LEFT, 1000 - PAN_THRESHOLD - 1)
    check("the box shows the device's own level, not a percentage", boxText() == "Brightness 10", boxText())
    light_log = {}
    slide(LEFT, 1000 - PAN_THRESHOLD - 1 - FULL * 0.5)
    check("half the travel is 12 of the 24 levels", powerd.fl_intensity == 22, powerd.fl_intensity)
    check("one light change per level, so 12 in all", #light_log == 12, #light_log)
    advance(0.2)
    check("box follows", boxText() == "Brightness 22", boxText())
    slide(LEFT, 100)
    check("stops at the top level", powerd.fl_intensity == 24 and shown[#shown].widest_value == "24", powerd.fl_intensity)
    lift()
    powerd.fl_max = 100
end

-- A list on screen. Events reach it the way KOReader delivers them: pans to
-- onPan, the lift to whichever of its ges_events matches, else onwards (to the
-- file browser's zones when it is the file browser's own list, nowhere otherwise).
local function newList(width, in_file_browser)
    local list = setmetatable({ dimen = { w = width, h = H }, ges_events = {} }, { __index = MenuStub })
    function list:pan(x, y)
        finger.x, finger.y = x, y
        return self:onPan(nil, {
            ges = "pan",
            start_pos = { x = finger.x0, y = finger.y0 },
            pos = { x = x, y = y },
            relative = { x = x - finger.x0, y = y - finger.y0 },
        })
    end
    function list:slide(x, y, pause)
        local steps = math.max(1, math.floor(math.max(math.abs(y - finger.y), math.abs(x - finger.x)) / 10))
        local fx, fy = finger.x, finger.y
        for i = 1, steps do
            self:pan(fx + (x - fx) * i / steps, fy + (y - fy) * i / steps)
            advance(pause or 0.01)
        end
    end
    function list:lift()
        local ev = { ges = "pan_release", pos = { x = finger.x, y = finger.y } }
        for name, ranges in pairs(self.ges_events) do
            if ranges[1].ges == "pan_release" and self["on" .. name](self, nil, ev) then return "list" end
        end
        if in_file_browser and zones.pan_release.handler(ev) then return "zone" end
        return "nobody"
    end
    function list:flick(kind)
        local ev = { ges = kind or "swipe", pos = { x = finger.x0, y = finger.y0 }, end_pos = { x = finger.x, y = finger.y }, direction = direction() }
        if in_file_browser then return zones[ev.ges].handler(ev) end -- its list leaves swipes to the zones
        if ev.ges == "swipe" then return self:onSwipe(nil, ev) end
        return self:onMultiSwipe(nil, ev)
    end
    return list
end
local function freshList(case, width, in_file_browser)
    fresh(case)
    menu_log = {}
    return newList(width or W, in_file_browser)
end
do
    local list = freshList("file browser: brightness follows the finger there too", W, true)
    down(LEFT, 1000)
    list:slide(LEFT, 930)
    local base = powerd.fl_intensity
    check("light already changing a short way in, finger still down", base > 40, base)
    list:slide(LEFT, 930 - FULL * 0.2)
    check("a fifth of the travel further is +20", powerd.fl_intensity == base + 20, powerd.fl_intensity)
    advance(0.2)
    check("box shown", boxText() == "Brightness " .. (base + 20), boxText())
    check("the lift is heard", list:lift() ~= "nobody")
    check("and ends the slide", light_log[#light_log] == "resume-state")
    advance(1.1); check("box goes away", not boxVisible())
    down(RIGHT, 1000); list:slide(RIGHT, 990); list:slide(RIGHT, 990 - FULL * 0.3)
    check("right edge is warmth", powerd:toNativeWarmth(powerd.fl_warmth) == 8, log())
    local level = powerd.fl_intensity
    check("a quick slide's closing swipe is kept from the Gestures plugin", list:flick() == true and powerd.fl_intensity == level)
end
do
    local list = freshList("file browser: everything else is left to the list", W, true)
    down(MIDDLE, 1000); list:slide(MIDDLE, 600)
    check("a pan in the middle goes to the list as before", #light_log == 0 and menu_log[1] == "pan")
    list:lift()
    down(LEFT, 1000); list:slide(500, 1010)
    check("so does a sideways one from the edge", #light_log == 0)
    list:lift(); menu_log = {}
    list:onPan(nil, { ges = "pan", mousewheel_direction = 1, direction = "north", pos = { x = LEFT, y = 500 } })
    check("and a mouse wheel", menu_log[1] == "wheel" and #light_log == 0)
end
do
    local list = freshList("History and other full-screen lists")
    down(LEFT, 600)
    list:slide(LEFT, 610, 0.001)
    list:slide(LEFT, 610 + FULL * 0.2, 0.001)
    check("sliding down dims", powerd.fl_intensity == 20, powerd.fl_intensity)
    check("the swipe that ends a quick downward slide is kept", list:flick() == true)
    check("so the list is not closed by it", menu_log[#menu_log] ~= "closed", table.concat(menu_log, ","))
    down(LEFT, 600); list:slide(LEFT, 400); list:slide(LEFT, 500)
    check("nor by an up-and-down slide", list:flick("multiswipe") == true and menu_log[#menu_log] ~= "closed")
    down(LEFT, 1000); list:slide(LEFT, 800)
    check("a slow slide's lift is heard by the list itself", list:lift() == "list" and light_log[#light_log] == "resume-state")
    advance(1.1); check("box goes away", not boxVisible())
    menu_log = {}
    down(MIDDLE, 600); finger.y = 900
    list:flick()
    check("an ordinary downward swipe still closes the list", menu_log[1] == "closed")
    down(LEFT, 600); finger.y = 900
    list:flick()
    check("even from the edge, if it was too quick to be a slide", menu_log[2] == "closed", table.concat(menu_log, ","))
end
do
    local list = freshList("pop-up menu, narrower than the screen", W * 0.6)
    down(LEFT, 1000); list:slide(LEFT, 700)
    check("left alone", #light_log == 0 and menu_log[1] == "pan" and #shown == 0)
end
do
    local list = freshList("a slide whose lift is never reported is wound up by itself")
    down(LEFT, 1000); list:slide(LEFT, 800)
    advance(4)
    check("box still there while the finger might just be resting", boxVisible())
    advance(2.5)
    check("then the slide is closed and the box removed", not boxVisible() and light_log[#light_log] == "resume-state" and #tasks == 0, #tasks)
    local level = powerd.fl_intensity
    list:pan(LEFT, 790)
    check("if the finger was resting after all, there is no jump when it moves again", powerd.fl_intensity == level, powerd.fl_intensity)
    list:slide(LEFT, 790 - FULL * 0.1)
    check("and it carries on from where it was", powerd.fl_intensity == level + 10, powerd.fl_intensity)
    list:lift()
end
do
    fresh("turned off in settings: lists behave exactly as before")
    settings.livelight = { enabled = false }
    menu_log = {}
    local list = newList(W)
    down(LEFT, 1000); list:slide(LEFT, 900)
    check("pans go to the list", #light_log == 0 and menu_log[1] == "pan")
    finger.y = 1300; list:flick()
    check("swipes too", menu_log[#menu_log] == "closed")
end

do
    fresh("font size edge in a book: preview follows the finger, size applied on lift")
    settings.livelight = { right_edge = "font_size" }
    local book = rollingBook(22)
    font_events = {}
    plugin = newPlugin(nil, book)
    local STEP = FULL / 32 -- KOReader's sizes go from 12 to 44
    down(RIGHT, 1000)
    slide(RIGHT, 1000 - PAN_THRESHOLD - 1)
    check("box shows the current size", boxText() == "Font size 22", boxText())
    local b = shown[#shown]
    check("with a sample at that size, in the book's font slot", b.sample ~= nil and b.sample.face.size == 22, b.sample and b.sample.face.size)
    check("sample slot sized for the largest of KOReader's font sizes", b.sample_max == 44, b.sample_max)
    slide(RIGHT, 1000 - PAN_THRESHOLD - 1 - STEP * 4)
    advance(0.2)
    check("four steps up shows 26", boxText() == "Font size 26", boxText())
    check("and the sample grows with it", shown[#shown].sample.face.size == 26, shown[#shown].sample.face.size)
    check("the book is not laid out again while sliding", #font_events == 0, table.concat(font_events, ","))
    check("the light is untouched", #light_log == 0, log())
    check("lift kept", lift() == true)
    check("the box goes at once on lift", not boxVisible())
    advance(0)
    check("then the book is set to 26, once", table.concat(font_events, ",") == "SetFontSize 26", table.concat(font_events, ","))
    check("no frontlight resume state recorded for a font change", #light_log == 0, log())
end
do
    fresh("font size: down, the floor, and a slide that ends where it began")
    settings.livelight = { left_edge = "font_size" }
    local book = rollingBook(14)
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 400); slide(LEFT, 1300); lift(); advance(0)
    check("stops at 12", table.concat(font_events, ",") == "SetFontSize 12", table.concat(font_events, ","))
    font_events = {}
    down(LEFT, 800); slide(LEFT, 600); slide(LEFT, 800 - PAN_THRESHOLD - 1); lift(); advance(0)
    check("back to the start: nothing is laid out again", #font_events == 0, table.concat(font_events, ","))
end
do
    fresh("font size keeps a half size and moves in whole steps from it")
    settings.livelight = { left_edge = "font_size" }
    local book = rollingBook(22.5)
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 1000); slide(LEFT, 1000 - PAN_THRESHOLD - 1)
    check("no jump when the slide is recognized", boxText() == "Font size 22.5", boxText())
    slide(LEFT, 1000 - PAN_THRESHOLD - 1 - FULL / 32 * 2); lift(); advance(0)
    check("two steps up is 24.5", table.concat(font_events, ",") == "SetFontSize 24.5", table.concat(font_events, ","))
end
do
    fresh("font size preview turned off")
    settings.livelight = { left_edge = "font_size", show_font_preview = false }
    local book = rollingBook(20)
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 1000); slide(LEFT, 700)
    check("no box", #shown == 0)
    lift(); advance(0)
    check("the size still changes", #font_events == 1 and book.font.configurable.font_size > 20, table.concat(font_events, ","))
end
do
    fresh("font size quick flick")
    settings.livelight = { left_edge = "font_size" }
    local book = rollingBook(20)
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 1000); finger.y = 1000 - FULL / 32 * 3
    check("flick kept", flick() == true)
    advance(0)
    check("applied: 23", table.concat(font_events, ",") == "SetFontSize 23", table.concat(font_events, ","))
end
do
    fresh("font size: the top of KOReader's range, and a size set beyond it")
    settings.livelight = { left_edge = "font_size" }
    local book = rollingBook(40)
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 1300); slide(LEFT, 200); lift(); advance(0)
    check("stops at 44, the largest of KOReader's sizes", table.concat(font_events, ",") == "SetFontSize 44", table.concat(font_events, ","))
    book.font.configurable.font_size = 50
    font_events = {}
    down(LEFT, 1000); slide(LEFT, 1000 - PAN_THRESHOLD - 1)
    check("a size beyond the range is shown as it is, without a jump", boxText() == "Font size 50", boxText())
    slide(LEFT, 200); lift(); advance(0)
    check("and cannot go higher", #font_events == 0, table.concat(font_events, ","))
    font_events = {}
    down(LEFT, 400); slide(LEFT, 400 + PAN_THRESHOLD + 1); slide(LEFT, 400 + PAN_THRESHOLD + 1 + FULL / 38 * 2); lift(); advance(0)
    check("but comes down from it in whole steps", table.concat(font_events, ",") == "SetFontSize 48", table.concat(font_events, ","))
end
do
    fresh("font size follows KOReader's own list when it has been changed")
    settings.livelight = { left_edge = "font_size" }
    G_defaults = { readSetting = function(_, k) if k == "DCREREADER_CONFIG_FONT_SIZES" then return { 14, 18, 30 } end end }
    local book = rollingBook(20)
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 1300); slide(LEFT, 100); lift(); advance(0)
    check("up to 30", table.concat(font_events, ",") == "SetFontSize 30", table.concat(font_events, ","))
    font_events = {}
    down(LEFT, 100); slide(LEFT, 1400); lift(); advance(0)
    check("down to 14", table.concat(font_events, ",") == "SetFontSize 14", table.concat(font_events, ","))
    G_defaults = nil
end
do
    fresh("font size edge where there is no font size: left to the gesture manager")
    settings.livelight = { left_edge = "font_size", right_edge = "font_size" }
    plugin = newPlugin() -- file browser
    down(LEFT, 1000)
    check("file browser: pan and lift passed on", slide(LEFT, 700) == false and lift() == false and #shown == 0 and #light_log == 0)
    down(LEFT, 1000); finger.y = 700
    check("a quick flick there is passed on too", flick() == false and #shown == 0)
    plugin = newPlugin({}) -- a PDF: a document, but no reflowable text
    down(RIGHT, 1000)
    check("PDF: right edge pan passed on, so a gesture bound there still works", slide(RIGHT, 700) == false and #shown == 0)
    check("its closing swipe goes to the gesture manager", flick() == false)
    down(RIGHT, 1000); slide(RIGHT, 900)
    check("pan release passed on", lift() == false)
    down(RIGHT, 1000); finger.y = 600
    check("a quick flick in a PDF is passed on", flick() == false and #shown == 0)
    plugin = newPlugin()
    local list = newList(W)
    menu_log = {}
    down(LEFT, 1000); list:slide(LEFT, 700)
    check("full-screen list: the slide goes to the list", menu_log[1] == "pan" and #shown == 0, table.concat(menu_log, ","))
    list:lift()
end
do
    fresh("brightness still works in a PDF when the other edge is font size")
    settings.livelight = { left_edge = "brightness", right_edge = "font_size" }
    plugin = newPlugin({})
    down(LEFT, 1000)
    check("left edge kept and live", slide(LEFT, 700) == true and powerd.fl_intensity > 40)
    lift()
end
do
    fresh("brightness on one edge, font size on the other, in the same book")
    settings.livelight = { left_edge = "brightness", right_edge = "font_size" }
    local book = rollingBook(20)
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 1000); slide(LEFT, 1000 - PAN_THRESHOLD - 1); slide(LEFT, 1000 - PAN_THRESHOLD - 1 - FULL * 0.1); lift()
    check("brightness still live", powerd.fl_intensity == 50 and #font_events == 0, log())
    down(RIGHT, 1000); slide(RIGHT, 1000 - PAN_THRESHOLD - 1)
    check("the brightness box is replaced by the font size one", boxText() == "Font size 20", boxText())
    lift()
end

local TOP, BOTTOM = 40, H - 40
local function events() return table.concat(font_events, ",") end
do
    fresh("top and bottom edges are off unless set: everything passes through")
    down(200, TOP)
    check("sideways along the top passed on", slide(700, TOP) == false and lift() == false and #light_log == 0)
    down(200, BOTTOM); finger.x = 800
    check("a flick along the bottom passed on", flick() == false and #light_log == 0)
end
do
    fresh("top edge set to brightness: slide right for more, left for less")
    settings.livelight = { top_edge = "brightness" }
    down(300, TOP)
    slide(300 + PAN_THRESHOLD + 1, TOP)
    check("no jump when the slide is recognized", powerd.fl_intensity == 40, powerd.fl_intensity)
    slide(300 + PAN_THRESHOLD + 1 + W * 0.7 * 0.2, TOP)
    check("a fifth of the width-based travel to the right is +20, live", powerd.fl_intensity == 60, powerd.fl_intensity)
    check("box shows it", boxText() == "Brightness 60", boxText())
    slide(300 + PAN_THRESHOLD + 1 - W * 0.7 * 0.1, TOP)
    check("back left past the start lowers it", powerd.fl_intensity == 30, powerd.fl_intensity)
    check("lift kept", lift() == true)
    down(MIDDLE, TOP)
    check("down from the top (KOReader's menu) is passed on", slide(MIDDLE, 400) == false)
    lift()
    down(MIDDLE, 700)
    check("sideways in the middle of the page (a page turn) is passed on", slide(100, 700) == false)
    lift()
end
do
    fresh("corners: the direction decides which edge a slide belongs to")
    settings.livelight = { left_edge = "brightness", top_edge = "warmth" }
    down(LEFT, TOP + 10); slide(LEFT + 300, TOP + 10); lift()
    check("sideways from the top-left corner is the top edge (warmth)", powerd:toNativeWarmth(powerd.fl_warmth) > 5 and powerd.fl_intensity == 40, log())
    light_log = {}
    down(LEFT, TOP + 10); slide(LEFT, TOP + 400); lift()
    check("downward from the same corner is the left edge (brightness)", powerd.fl_intensity < 40, log())
end
do
    fresh("bottom edge: a quick flick to the right")
    settings.livelight = { bottom_edge = "brightness" }
    down(200, BOTTOM); finger.x = 200 + W * 0.7 * 0.3
    check("flick kept", flick() == true)
    check("raised by 30", powerd.fl_intensity == 70, powerd.fl_intensity)
    down(MIDDLE, BOTTOM); finger.y = BOTTOM - 400
    check("an upward flick from the bottom (KOReader's settings) is passed on", flick() == false)
end
do
    fresh("line spacing on the bottom edge steps through KOReader's values")
    settings.livelight = { bottom_edge = "line_spacing" }
    local book = rollingBook(22)
    font_events = {}
    plugin = newPlugin(nil, book)
    local STEP = W * 0.7 / 12 -- 13 values, 12 steps
    down(200, BOTTOM); slide(200 + PAN_THRESHOLD + 1, BOTTOM)
    check("box shows the book's line spacing", boxText() == "Line spacing 100%", boxText())
    slide(200 + PAN_THRESHOLD + 1 + STEP * 2, BOTTOM)
    advance(0.2)
    check("two steps right is 110%", boxText() == "Line spacing 110%", boxText())
    check("nothing laid out while sliding", #font_events == 0, events())
    lift()
    check("box goes on lift", not boxVisible())
    advance(0)
    check("then the book is set to 110%", events() == "SetLineSpace 110", events())
    font_events = {}
    down(900, BOTTOM); slide(10, BOTTOM); lift(); advance(0)
    check("all the way left stops at 70%", events() == "SetLineSpace 70", events())
end
do
    fresh("line spacing set between KOReader's values is kept as a step")
    settings.livelight = { left_edge = "line_spacing" }
    local book = rollingBook(22)
    book.font.configurable.line_spacing = 102
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 1000); slide(LEFT, 1000 - PAN_THRESHOLD - 1)
    check("starts at 102% without a jump", boxText() == "Line spacing 102%", boxText())
    slide(LEFT, 1000 - PAN_THRESHOLD - 1 - H * 0.7 / 13); lift(); advance(0)
    check("one step up is the next of KOReader's values, 105%", events() == "SetLineSpace 105", events())
end
do
    fresh("font weight through KOReader's button values")
    settings.livelight = { top_edge = "font_weight" }
    local book = rollingBook(22)
    font_events = {}
    plugin = newPlugin(nil, book)
    local STEP = W * 0.7 / 8 -- 7 values, but never fewer than 8 steps of travel
    down(200, TOP); slide(200 + PAN_THRESHOLD + 1, TOP)
    check("box shows 0", boxText() == "Font weight 0", boxText())
    slide(200 + PAN_THRESHOLD + 1 + STEP * 1, TOP); advance(0.2)
    check("one step right is +0.5", boxText() == "Font weight +0.5", boxText())
    slide(200 + PAN_THRESHOLD + 1 + STEP * 4, TOP); advance(0.2)
    check("four steps right is +3, the top", boxText() == "Font weight +3", boxText())
    lift(); advance(0)
    check("applied: 3", events() == "SetFontBaseWeight 3", events())
    font_events = {}
    down(900, TOP); slide(10, TOP); lift(); advance(0)
    check("all the way left stops at -1", events() == "SetFontBaseWeight -1", events())
end
do
    fresh("word spacing: small, medium, large")
    settings.livelight = { right_edge = "word_spacing" }
    local book = rollingBook(22)
    font_events = {}
    plugin = newPlugin(nil, book)
    local STEP = H * 0.7 / 8
    down(RIGHT, 1000); slide(RIGHT, 1000 - PAN_THRESHOLD - 1)
    check("box shows medium", boxText() == "Word spacing Medium (95%, 75%)", boxText())
    slide(RIGHT, 1000 - PAN_THRESHOLD - 1 - STEP); advance(0.2)
    check("one step up is large", boxText() == "Word spacing Large (100%, 90%)", boxText())
    slide(RIGHT, 1000 - PAN_THRESHOLD - 1 - STEP * 3); advance(0.2)
    check("and stays there", boxText() == "Word spacing Large (100%, 90%)", boxText())
    slide(RIGHT, 1000 - PAN_THRESHOLD - 1 + STEP * 1); lift(); advance(0)
    check("back down two steps is small, applied as its pair", events() == "SetWordSpacing 75/50", events())
end
do
    fresh("a slide that ends where it began changes nothing in the book")
    settings.livelight = { left_edge = "font_weight" }
    local book = rollingBook(22)
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 1000); slide(LEFT, 700); slide(LEFT, 1000 - PAN_THRESHOLD - 1); lift(); advance(0)
    check("no event", #font_events == 0, events())
end
do
    fresh("layout settings where there is no book: left to the gesture manager")
    settings.livelight = { top_edge = "line_spacing", bottom_edge = "word_spacing", left_edge = "font_weight" }
    plugin = newPlugin()
    down(200, TOP)
    check("file browser, top edge: passed on", slide(800, TOP) == false and lift() == false and #shown == 0 and #light_log == 0)
    plugin = newPlugin({})
    down(200, BOTTOM)
    check("PDF, bottom edge: passed on", slide(800, BOTTOM) == false and lift() == false and #shown == 0)
    down(200, BOTTOM); finger.x = 800
    check("PDF, bottom edge flick: passed on", flick() == false)
    down(LEFT, 1000)
    check("PDF, left edge: passed on", slide(LEFT, 600) == false and lift() == false)
end
do
    fresh("level box turned off hides the layout settings' box too")
    settings.livelight = { left_edge = "line_spacing", show_level = false }
    local book = rollingBook(22)
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 1000); slide(LEFT, 600)
    check("no box", #shown == 0)
    lift(); advance(0)
    check("still applied", #font_events == 1, events())
end
do
    fresh("zones are ahead of the Gestures plugin's top and bottom edge swipes")
    local function has(list, id) for _, v in ipairs(list) do if v == id then return true end end return false end
    check("all four", has(zones.swipe.overrides, "one_finger_swipe_top_edge_right") and has(zones.swipe.overrides, "one_finger_swipe_top_edge_left")
        and has(zones.swipe.overrides, "one_finger_swipe_bottom_edge_right") and has(zones.swipe.overrides, "one_finger_swipe_bottom_edge_left"))
end

-- ── Back/forward through the location history ──────────────────────────────
-- A book whose pages are 100 xpointers apart: "/p<n>" is the top of page n,
-- "/p<n>.k" a place inside it.
local restored, thumb_requests, thumb_cancels = {}, {}, 0
local function pageOf(xp) return tonumber(tostring(xp):match("^/p(%d+)")) end
local function historyBook(back, fwd, page)
    local ui = rollingBook(22)
    ui.current_page = page
    ui.document = {
        getPageFromXPointer = function(_, xp) return pageOf(xp) end,
        getPageCount = function() return 300 end,
        getNextVisibleWordEnd = function(_, xp) return xp .. "+" end,
        getTextFromXPointers = function(_, a, b) return "Words at " .. a .. " and some more " end,
    }
    ui.toc = {
        getFullTocTitleByPage = function(_, xp)
            local p = pageOf(xp)
            return p < 100 and { "Part One", "Chapter " .. math.floor(p / 10) } or { "Part Two" }
        end,
        getTocTitleByPage = function() return "" end,
    }
    ui.annotation = { annotations = {
        { page = "/p40.2", pageno = 40, text = "a highlight near forty", drawer = "lighten" },
        { page = "/p120.1", pageno = 120, note = "my note on 120", text = "x" },
    } }
    ui.thumbnail = {
        getPageThumbnail = function(_, p, w, h, batch, cb)
            thumb_requests[#thumb_requests + 1] = { page = p, w = w, h = h, cb = cb, batch = batch }
            return true
        end,
        cancelPageThumbnailRequests = function(_, batch) if batch == "livelight" then thumb_cancels = thumb_cancels + 1 end end,
    }
    local link = { location_stack = back, forward_location_stack = fwd }
    function link.getCurrentLocation() return { xpointer = "/p" .. ui.current_page } end
    ui.link = link
    local handle = ui.handleEvent
    function ui:handleEvent(ev)
        if ev.name == "RestoreBookLocation" then
            restored[#restored + 1] = ev.arg.xpointer
            ui.current_page = pageOf(ev.arg.xpointer)
            return true
        end
        return handle(self, ev)
    end
    return ui
end
local function xps(list) local out = {} for i, l in ipairs(list) do out[i] = l.xpointer end return table.concat(out, " ") end
local function tip() local w = shown[#shown]; return w and w.is_tip and w.visible and w or nil end
local function tipText()
    local w = tip()
    if not w then return nil end
    -- The text of the popup as last built: the lines handed to it.
    return w.content_key and w.content_key:match("^(.-)|") or nil
end
local function freshHistory(case, edge_settings, back, fwd, page)
    fresh(case)
    settings.livelight = edge_settings
    restored, thumb_requests, thumb_cancels = {}, {}, 0
    local book = historyBook(back, fwd, page)
    plugin = newPlugin(nil, book)
    return book
end
-- One step of the slide: the travel is never split into fewer than 8 steps.
local VSTEP, HSTEP = H * 0.7 / 8, W * 0.7 / 8

do
    local book = freshHistory("back/forward on the right edge: down goes back, one jump on lift",
        { right_edge = "location" },
        { { xpointer = "/p10" }, { xpointer = "/p40", marker_xpointer = "/p40.5" }, { xpointer = "/p70" } }, {}, 150)
    down(RIGHT, 600); slide(RIGHT, 600 + PAN_THRESHOLD + 1)
    check("the popup appears with the current place", tipText() and tipText():find("^Current location") ~= nil, tipText())
    slide(RIGHT, 600 + PAN_THRESHOLD + 1 + VSTEP * 2); advance(0.2)
    check("two steps down is two places back", tipText():find("^Back 2") ~= nil, tipText())
    check("it shows that place's page", tipText():find("Page 40 of 300", 1, true) ~= nil, tipText())
    check("and where it is in the table of contents", tipText():find("Part One › Chapter 4", 1, true) ~= nil, tipText())
    check("and the text where the link was", tipText():find("Words at /p40.5", 1, true) ~= nil, tipText())
    check("nearest bookmark is off by default", tipText():find("highlight", 1, true) == nil, tipText())
    check("nothing jumps while sliding", #restored == 0)
    lift()
    check("the popup goes on lift", tip() == nil)
    advance(0)
    check("then one jump, straight to page 40", table.concat(restored, ",") == "/p40", table.concat(restored, ","))
    check("history is as two Go backs leave it: one place still back", xps(book.link.location_stack) == "/p10", xps(book.link.location_stack))
    check("and the way forward is page 70, then where we were", xps(book.link.forward_location_stack) == "/p150 /p70 /p40", xps(book.link.forward_location_stack))
    check("thumbnail requests are cancelled", thumb_cancels == 1, thumb_cancels)
end
do
    local book = freshHistory("forward again: up goes forward", { left_edge = "location" },
        { { xpointer = "/p10" } }, { { xpointer = "/p150" }, { xpointer = "/p70" }, { xpointer = "/p40" } }, 40)
    down(LEFT, 900); slide(LEFT, 900 - PAN_THRESHOLD - 1)
    check("starting where the history says we are", tipText():find("^Current location") ~= nil, tipText())
    slide(LEFT, 900 - PAN_THRESHOLD - 1 - VSTEP * 5); advance(0.2)
    check("cannot go further forward than there is: Forward 2", tipText():find("^Forward 2") ~= nil, tipText())
    lift(); advance(0)
    check("lands on page 150", table.concat(restored, ",") == "/p150", table.concat(restored, ","))
    check("everything is now back history", xps(book.link.location_stack) == "/p10 /p40 /p70 /p150" and #book.link.forward_location_stack == 0, xps(book.link.location_stack))
end
do
    freshHistory("a slide that comes back to the start goes nowhere", { left_edge = "location" },
        { { xpointer = "/p10" } }, {}, 50)
    down(LEFT, 500); slide(LEFT, 900); slide(LEFT, 500 + PAN_THRESHOLD + 1); lift(); advance(0)
    check("no jump", #restored == 0)
end
do
    freshHistory("top edge: left is back, right is forward", { top_edge = "location" },
        { { xpointer = "/p10" }, { xpointer = "/p20" } }, {}, 30)
    down(700, TOP); slide(700 - PAN_THRESHOLD - 1, TOP); slide(700 - PAN_THRESHOLD - 1 - HSTEP, TOP); advance(0.2)
    check("one step left is back 1", tipText():find("^Back 1") ~= nil, tipText())
    local w = tip()
    check("the popup is at the bottom, not by the finger at the top", w.rect.y + w.rect.h == H - 20, w.rect and w.rect.y)
    lift(); advance(0)
    check("lands on page 20", table.concat(restored, ",") == "/p20", table.concat(restored, ","))
end
do
    freshHistory("reversed: up and right go back", { left_edge = "location", bottom_edge = "location", reverse_location = true },
        { { xpointer = "/p10" }, { xpointer = "/p20" } }, {}, 30)
    down(LEFT, 900); slide(LEFT, 900 - PAN_THRESHOLD - 1); slide(LEFT, 900 - PAN_THRESHOLD - 1 - VSTEP); advance(0.2)
    check("up is back when reversed", tipText():find("^Back 1") ~= nil, tipText())
    lift(); advance(0)
    restored = {}
    down(300, BOTTOM); slide(300 + PAN_THRESHOLD + 1, BOTTOM); slide(300 + PAN_THRESHOLD + 1 + HSTEP, BOTTOM); advance(0.2)
    check("right is back on the bottom edge when reversed", tipText():find("^Back 1") ~= nil, tipText())
    local w = tip()
    check("the popup sits above the bottom strip", w.rect.y + w.rect.h < H * 7 / 8, w.rect and w.rect.y)
    lift()
end
do
    freshHistory("no history: the swipe is left to the gesture manager", { right_edge = "location" }, {}, {}, 30)
    down(RIGHT, 600)
    check("pan passed on", slide(RIGHT, 900) == false and lift() == false and #shown == 0)
    down(RIGHT, 600); finger.y = 900
    check("flick passed on", flick() == false)
    fresh("file browser: no history to walk")
    settings.livelight = { right_edge = "location" }
    plugin = newPlugin()
    down(RIGHT, 600)
    check("passed on", slide(RIGHT, 900) == false and lift() == false)
end
do
    freshHistory("a quick flick jumps without a popup lingering", { right_edge = "location" },
        { { xpointer = "/p10" }, { xpointer = "/p20" } }, {}, 30)
    down(RIGHT, 600); finger.y = 600 + VSTEP * 2
    check("flick kept", flick() == true)
    advance(0)
    check("two places back: page 10", table.concat(restored, ",") == "/p10", table.concat(restored, ","))
    check("popup gone", tip() == nil)
end
do
    freshHistory("popup contents follow the settings", { left_edge = "location", loc_show_bookmark = true, loc_show_text = false, loc_show_chapter = false },
        { { xpointer = "/p35" } }, {}, 130)
    down(LEFT, 500); slide(LEFT, 500 + PAN_THRESHOLD + 1)
    check("nearest bookmark to the current page (130) is the note on 120", tipText():find("✎ my note on 120 (p. 120)", 1, true) ~= nil, tipText())
    slide(LEFT, 500 + PAN_THRESHOLD + 1 + VSTEP); advance(0.2)
    check("nearest to page 35 is the highlight on 40, quoted", tipText():find("“a highlight near forty” (p. 40)", 1, true) ~= nil, tipText())
    check("no chapter, no text", tipText():find("Part", 1, true) == nil and tipText():find("Words", 1, true) == nil, tipText())
    lift()
    freshHistory("popup turned off", { left_edge = "location", show_location_tip = false }, { { xpointer = "/p35" } }, {}, 130)
    down(LEFT, 500); slide(LEFT, 800)
    check("no popup, the slide still works", #shown == 0)
    lift(); advance(0)
    check("jumped", #restored == 1)
end
do
    freshHistory("the popup stays put at the bottom of the screen", { left_edge = "location" },
        { { xpointer = "/p35" } }, {}, 130)
    down(LEFT, 500); slide(LEFT, 500 + PAN_THRESHOLD + 1)
    local r = tip().rect
    check("centered", math.abs(r.x + r.w / 2 - W / 2) <= 1, r.x)
    check("at the bottom of the screen, just above its margin", r.y + r.h == H - 20, r.y + r.h)
    dirty = {}
    slide(LEFT, 500 + PAN_THRESHOLD + 1 + 30); advance(0.2)
    check("moving the finger within one place draws nothing", #dirty == 0, #dirty)
    slide(LEFT, 500 + PAN_THRESHOLD + 1 + VSTEP); advance(0.2)
    check("a new place redraws it, in the same spot", tipText():find("^Back 1") ~= nil and tip().rect.y == r.y and tip().rect.x == r.x, tipText())
    local d = dirty[#dirty]
    check("the page is drawn again under it, in case it shrank", d and d.part == "all" and d.region.y <= r.y, d and d.part)
    check("in the fast mode while there is no picture", d and d.mode == "fast", d and d.mode)
    lift()
end
do
    freshHistory("on the bottom edge the popup sits above the finger's strip", { bottom_edge = "location" },
        { { xpointer = "/p35" } }, {}, 130)
    down(300, BOTTOM); slide(300 + PAN_THRESHOLD + 1, BOTTOM)
    local r = tip().rect
    check("its bottom is above the bottom eighth of the screen", r.y + r.h <= H * 7 / 8 - 20 + 1 and r.y + r.h >= H * 7 / 8 - 20 - 1, r.y + r.h)
    lift()
end
do
    local book = freshHistory("page thumbnails: asked for, shown when they arrive", { left_edge = "location", loc_show_thumbnail = true, loc_thumbnail_size = "small" },
        { { xpointer = "/p35" } }, {}, 130)
    down(LEFT, 500); slide(LEFT, 500 + PAN_THRESHOLD + 1)
    check("a thumbnail of the current page is asked for, a fifth of the screen wide", #thumb_requests == 1 and thumb_requests[1].page == 130 and thumb_requests[1].w == math.floor(W * 0.2), thumb_requests[1] and thumb_requests[1].w)
    check("with the screen's proportions", thumb_requests[1].h == math.floor(math.floor(W * 0.2) * H / W))
    check("not there yet", tip().content_key:find("|nil|", 1, true) ~= nil)
    local bb = { name = "thumb130" }
    thumb_requests[1].cb({ bb = bb }, "livelight", true)
    advance(0.2)
    check("drawn once it arrives", tip().content_key:find(tostring(bb), 1, true) ~= nil)
    check("in the smooth mode, for the picture's grays", dirty[#dirty].mode == "ui", dirty[#dirty].mode)
    slide(LEFT, 500 + PAN_THRESHOLD + 1 + VSTEP); advance(0.2)
    check("the next place asks for its own page", thumb_requests[#thumb_requests].page == 35, thumb_requests[#thumb_requests].page)
    slide(LEFT, 500 + PAN_THRESHOLD + 1); advance(0.2)
    check("coming back reuses the picture already made", #thumb_requests == 2 and tip().content_key:find(tostring(bb), 1, true) ~= nil, #thumb_requests)
    local content = tip().frame[1]
    check("on a side edge the thumbnail is above the text", getmetatable(content).__index == stubs["ui/widget/verticalgroup"]
        and getmetatable(content[1][1]).__index == stubs["ui/widget/imagewidget"], tostring(content))
    lift(); advance(0)
    check("a late picture after the slide does nothing", pcall(thumb_requests[2].cb, { bb = {} }, "livelight", true))
end
do
    freshHistory("thumbnail on the top and bottom edges: to the left of the text", { top_edge = "location", loc_show_thumbnail = true, loc_thumbnail_size = "small" },
        { { xpointer = "/p35" } }, {}, 130)
    down(700, TOP); slide(700 + PAN_THRESHOLD + 1, TOP)
    thumb_requests[1].cb({ bb = { name = "t" } }, "livelight", true)
    advance(0.2)
    local content = tip().frame[1]
    local is_row = getmetatable(content).__index == stubs["ui/widget/horizontalgroup"]
    check("a row: thumbnail first, then the text", is_row and getmetatable(content[1][1]).__index == stubs["ui/widget/imagewidget"]
        and getmetatable(content[3]).__index == stubs["ui/widget/textboxwidget"], tostring(content))
    local inner = math.floor(W * 0.9) - 2 * (5 + 2)
    check("the text gets the width left beside the thumbnail", content[3].width == inner - math.floor(W * 0.2) - 5, content[3].width)
    lift()
end
do
    freshHistory("slanted popup on the top and bottom edges only", { top_edge = "location", left_edge = "location", loc_slant = true, loc_slant_angle = 45 },
        { { xpointer = "/p35" } }, {}, 130)
    down(700, TOP); slide(700 + PAN_THRESHOLD + 1, TOP); advance(0.2)
    local w = tip()
    check("turned into a buffer of its own", w.rotated ~= nil and w.spans ~= nil)
    -- A 200 x 40 box turned 45 degrees fits in (200 + 40) / sqrt(2) each way.
    local side = math.ceil(240 * math.cos(math.rad(45)))
    check("its bounds are those of the turned box", math.abs(w.w - side) <= 1 and math.abs(w.h - side) <= 1, w.w .. "x" .. w.h)
    local rows = 0
    for _ in pairs(w.spans) do rows = rows + 1 end
    check("drawn row by row, leaving the page around it alone", rows > 0 and rows <= w.h, rows)
    local screen_bb = stubs["ffi/blitbuffer"].new(W, H)
    w:paintTo(screen_bb, 0, 0)
    check("painting blits one span per row", screen_bb.blits == rows, screen_bb.blits)
    lift(); advance(1)
    check("freed when it closes", w.rotated == nil)
    down(LEFT, 500); slide(LEFT, 500 + PAN_THRESHOLD + 1); advance(0.2)
    check("not on the side edges", tip().rotated == nil)
    lift()
end
do
    fresh("back/forward in a PDF: pages, not xpointers")
    settings.livelight = { left_edge = "location" }
    restored = {}
    local current = 50
    local pdf = {
        document = {
            getPageCount = function() return 80 end,
            getTextBoxes = function(_, page) return { { { word = "Page" }, { word = tostring(page) } }, { { word = "starts" } } } end,
        },
        paging = {},
        toc = { getFullTocTitleByPage = function(_, p) return { "Section " .. p } end, getTocTitleByPage = function() return "" end },
        link = { location_stack = { { { page = 12 } } }, forward_location_stack = {} },
        handleEvent = function(_, ev)
            if ev.name == "RestoreBookLocation" then restored[#restored + 1] = ev.arg[1].page end
            return true
        end,
    }
    function pdf.link.getCurrentLocation() return { { page = current } } end
    plugin = newPlugin(nil, pdf)
    down(LEFT, 500); slide(LEFT, 500 + PAN_THRESHOLD + 1); slide(LEFT, 500 + PAN_THRESHOLD + 1 + VSTEP); advance(0.2)
    check("shows the page, its section and its first words", tipText() == "Back 1\nPage 12 of 80\nSection 12\nPage 12 starts", tipText())
    lift(); advance(0)
    check("goes to page 12", table.concat(restored, ",") == "12", table.concat(restored, ","))
end
do
    fresh("back/forward settings menu")
    local items = {}
    plugin:addToMainMenu(items)
    local m = items.livelight.sub_item_table[8]
    check("a Back/forward settings submenu", m.text == "Back/forward settings" and #m.sub_item_table == 10, m.text)
    local sub = m.sub_item_table
    check("defaults: not reversed, popup with page, chapter and text; no bookmark, thumbnail or slant",
        not sub[1].checked_func() and sub[2].checked_func() and sub[3].checked_func() and sub[4].checked_func()
        and not sub[5].checked_func() and sub[6].checked_func() and not sub[7].checked_func() and not sub[9].checked_func())
    check("thumbnail size grayed out until thumbnails are on", sub[8].enabled_func() == false)
    sub[7].callback()
    check("then usable, Medium by default", sub[8].enabled_func() == true and sub[8].text_func() == "Thumbnail size: Medium")
    sub[8].sub_item_table[3].callback()
    check("size saved", settings.livelight.loc_thumbnail_size == "large")
    check("slant angle grayed out until slant is on", sub[10].enabled_func() == false)
    sub[9].callback(); sub[10].sub_item_table[4].callback()
    check("angle saved", settings.livelight.loc_slant_angle == 90 and sub[10].text_func() == "Slant angle: 90°")
    sub[2].callback()
    check("contents grayed out with the popup off", sub[3].enabled_func() == false and sub[1].enabled_func() == true)
end
do
    fresh("simulated history steps match KOReader's own Go back and Go forward")
    -- KOReader's ReaderLink logic, run for real on one copy, simulated on another.
    local function koGoBack(link, ui)
        local saved = table.remove(link.location_stack)
        if saved then
            local cur = link.getCurrentLocation()
            local same = saved.xpointer == cur.xpointer
            if #link.forward_location_stack == 0 and not same then table.insert(link.forward_location_stack, cur) end
            if same then table.insert(link.forward_location_stack, saved); saved = table.remove(link.location_stack) end
        end
        if saved then table.insert(link.forward_location_stack, saved); ui.current_page = pageOf(saved.xpointer) end
    end
    local book = historyBook({ { xpointer = "/p10" }, { xpointer = "/p20" }, { xpointer = "/p30" } }, {}, 30)
    local real = historyBook({ { xpointer = "/p10" }, { xpointer = "/p20" }, { xpointer = "/p30" } }, {}, 30)
    koGoBack(real.link, real); koGoBack(real.link, real)
    settings.livelight = { left_edge = "location" }
    restored = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 500); slide(LEFT, 500 + PAN_THRESHOLD + 1); slide(LEFT, 500 + PAN_THRESHOLD + 1 + VSTEP * 2); lift(); advance(0)
    check("same back history", xps(book.link.location_stack) == xps(real.link.location_stack), xps(book.link.location_stack) .. " vs " .. xps(real.link.location_stack))
    check("same forward history", xps(book.link.forward_location_stack) == xps(real.link.forward_location_stack), xps(book.link.forward_location_stack) .. " vs " .. xps(real.link.forward_location_stack))
    check("same page", book.current_page == real.current_page, book.current_page)
end

do
    fresh("a device without a frontlight, like desktop KOReader")
    has_light, has_warmth = false, false
    local items = {}
    plugin:addToMainMenu(items)
    local left = items.livelight.sub_item_table[3]
    check("brightness and warmth are not offered", left.sub_item_table[1].text == "Font size" and #left.sub_item_table == 6, left.sub_item_table[1].text)
    check("the side edges, brightness and warmth by default, say Off", left.text_func() == "Left edge: Off" and items.livelight.sub_item_table[4].text_func() == "Right edge: Off")
    down(LEFT, 1000)
    check("so their swipes go to the gesture manager", slide(LEFT, 700) == false and lift() == false and #light_log == 0)
    settings.livelight = { left_edge = "font_size" }
    local book = rollingBook(22)
    font_events = {}
    plugin = newPlugin(nil, book)
    down(LEFT, 1000); slide(LEFT, 1000 - PAN_THRESHOLD - 1); slide(LEFT, 1000 - PAN_THRESHOLD - 1 - FULL / 32 * 2); lift(); advance(0)
    check("font size still works", table.concat(font_events, ",") == "SetFontSize 24", table.concat(font_events, ","))
end

print(failures == 0 and "\nALL PASSED" or ("\n" .. failures .. " FAILED"))
if failures > 0 then error("failures") end
