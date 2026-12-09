--[[--
Wi-Fi repeater control screen.

Thin frontend for /mnt/us/extensions/repeater/bin/repeater.sh (the backend also
works from KUAL and keeps running when KOReader is closed).

@module koplugin.Repeater
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local NetworkMgr = require("ui/network/manager")
local PluginShare = require("pluginshare")
local QRWidget = require("ui/widget/qrwidget")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")
local Screen = Device.screen

local EXT = os.getenv("REPEATER_EXT") or "/mnt/us/extensions/repeater" -- override only for screenshots
local SCRIPT = EXT .. "/bin/repeater.sh"
local CONF = EXT .. "/repeater.conf"

---------------------------------------------------------------- backend

local Backend = {}

function Backend.installed()
    local f = io.open(SCRIPT, "r")
    if f then f:close() return true end
    return false
end

function Backend.status()
    local t = { clients = {} }
    local p = io.popen("REPEATER_QUIET=1 sh " .. SCRIPT .. " status 2>/dev/null")
    if not p then return t end
    for line in p:lines() do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k == "client" then
            local mac, ip, host, sig = v:match("^([^|]*)|([^|]*)|([^|]*)|([^|]*)|")
            table.insert(t.clients, { mac = mac, ip = ip, host = host, signal = tonumber(sig) })
        elseif k then
            t[k] = v
        end
    end
    p:close()
    t.state = t.state or "off"
    return t
end

function Backend.run(args)
    os.execute("REPEATER_QUIET=1 setsid nohup sh " .. SCRIPT .. " " .. args .. " >/dev/null 2>&1 &")
end

function Backend.readConf()
    local c = { SSID = "", PASS = "", FREQ = "auto", AUTOSTOP = "0", MINBATT = "15", ADBLOCK = "0" }
    local f = io.open(CONF, "r")
    if f then
        for line in f:lines() do
            local k, v = line:match('^(%u+)="?([^"]*)"?%s*$')
            if k then c[k] = v end
        end
        f:close()
    end
    return c
end

function Backend.writeConf(c)
    local f = io.open(CONF, "w")
    if not f then return false end
    f:write("# Kindle repeater settings (edit freely; SSID must start with DIRECT-)\n")
    f:write(string.format('SSID="%s"\nPASS="%s"\n', c.SSID, c.PASS))
    f:write("# hotspot: auto = crossband (opposite band of upstream), or 2437 = 2.4 GHz ch6, 5180 = 5 GHz ch36\n")
    f:write(string.format("FREQ=%s\n", c.FREQ))
    f:write("# switch the repeater off after N minutes (0 = never) and below N % battery unless charging (0 = never)\n")
    f:write(string.format("AUTOSTOP=%s\nMINBATT=%s\n", c.AUTOSTOP or "0", c.MINBATT or "15"))
    f:write("# 1 = block ads and trackers for devices on the hotspot (DNS filter)\n")
    f:write(string.format("ADBLOCK=%s\n", c.ADBLOCK or "0"))
    f:close()
    return true
end

-- keep KOReader awake while the hotspot runs
local guard_active = false
local function syncGuard(running)
    if running and not guard_active then
        guard_active = true
        PluginShare.pause_auto_suspend = true
        UIManager:preventStandby()
    elseif not running and guard_active then
        guard_active = false
        PluginShare.pause_auto_suspend = false
        UIManager:allowStandby()
    end
end

---------------------------------------------------------------- helpers

local function bandLabel(freq)
    freq = tonumber(freq)
    if not freq then return "—" end
    if freq > 4000 then
        return string.format("5 GHz · ch %d", (freq - 5000) / 5)
    end
    return string.format("2.4 GHz · ch %d", freq == 2484 and 14 or (freq - 2407) / 5)
end

local function signalLabel(dbm)
    dbm = tonumber(dbm)
    if not dbm then return "—" end
    local q = dbm >= -60 and _("good") or dbm >= -72 and _("fair") or _("weak")
    return string.format("%d dBm · %s", dbm, q)
end

local function qrEscape(s)
    return (s:gsub('([\\;,:"])', "\\%1"))
end

---------------------------------------------------------------- screen

local RepeaterScreen = InputContainer:extend{
    covers_fullscreen = true,
    is_always_active = true,
}

function RepeaterScreen:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.pad = Screen:scaleBySize(16)
    self.inner_w = self.dimen.w - 2 * self.pad
    self.face_small = Font:getFace("cfont", 15)
    self.face = Font:getFace("cfont", 19)
    self.face_big = Font:getFace("cfont", 24)
    self.face_mono = Font:getFace("infont", 22)
    self.status = Backend.status()
    self.conf = Backend.readConf()
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
    end
    self:build()
    self:schedulePoll()
end

function RepeaterScreen:label(text)
    return TextWidget:new{ text = text, face = self.face_small, bold = true, fgcolor = Blitbuffer.COLOR_DARK_GRAY }
end

function RepeaterScreen:card(width, children, dashed)
    local vg = VerticalGroup:new{ align = "left" }
    for i, w in ipairs(children) do
        if i > 1 then table.insert(vg, VerticalSpan:new{ width = Screen:scaleBySize(4) }) end
        table.insert(vg, w)
    end
    return FrameContainer:new{
        width = width,
        bordersize = Size.border.thick,
        radius = Size.radius.window,
        padding = Screen:scaleBySize(12),
        color = dashed and Blitbuffer.COLOR_GRAY or Blitbuffer.COLOR_BLACK,
        vg,
    }
end

function RepeaterScreen:build()
    local s, c = self.status, self.conf
    local running = s.state == "running"
    local busy = s.state == "starting" or s.state == "stopping"
    local w = self.inner_w
    local gap = Screen:scaleBySize(14)
    syncGuard(running or s.state == "starting")

    local body = VerticalGroup:new{ align = "left" }
    local function add(widget)
        if #body > 0 then table.insert(body, VerticalSpan:new{ width = gap }) end
        table.insert(body, widget)
    end

    -- big on/off button
    local big_text
    if s.state == "running" then big_text = _("Repeater is on · tap to stop")
    elseif s.state == "starting" then big_text = _("Starting… (about 20 s)")
    elseif s.state == "stopping" then big_text = _("Stopping…")
    else big_text = _("Repeater is off · tap to start") end
    add(Button:new{
        text = big_text,
        width = w,
        padding_v = Screen:scaleBySize(14),
        text_font_size = 24,
        bordersize = Size.border.thick,
        radius = Size.radius.window,
        preselect = running,
        enabled = not busy,
        callback = function() self:toggle() end,
    })

    if s.state == "failed" and s.error and s.error ~= "" then
        add(TextBoxWidget:new{ text = _("Last start failed: ") .. s.error, face = self.face_small, width = w })
    end

    -- band selector
    local cur = c.FREQ
    if running and cur ~= "auto" then cur = s.go_freq end
    local seg_w = math.floor(w / 3)
    local bands = HorizontalGroup:new{}
    for _, b in ipairs({
        { id = "auto", text = _("Crossband") },
        { id = "5180", text = _("5 GHz") },
        { id = "2437", text = _("2.4 GHz") },
    }) do
        table.insert(bands, Button:new{
            text = b.text,
            width = seg_w,
            padding_v = Screen:scaleBySize(10),
            text_font_size = 19,
            bordersize = Size.border.thick,
            preselect = (cur == b.id),
            enabled = not busy,
            callback = function() self:setBand(b.id) end,
        })
    end
    add(VerticalGroup:new{ align = "left", self:label(_("HOTSPOT BAND")), VerticalSpan:new{ width = Screen:scaleBySize(6) }, bands })

    local left = ""
    if running and s.autostop_left and tonumber(s.autostop_left) then
        left = string.format(_(" · stops in %d min"), math.max(0, math.ceil(tonumber(s.autostop_left) / 60)))
    end
    if s.last_stop and s.last_stop ~= "" and not running then
        add(TextBoxWidget:new{ text = _("Stopped automatically: ") .. s.last_stop, face = self.face_small, width = w })
    end

    -- upstream + hotspot cards
    local half = math.floor((w - gap) / 2)
    local cw = half - 2 * (Size.border.thick + Screen:scaleBySize(12))
    local up = self:card(half, {
        self:label(_("UPSTREAM")),
        TextBoxWidget:new{ text = s.up_ssid or _("Not connected"), face = self.face, bold = true, width = cw },
        TextWidget:new{ text = bandLabel(s.up_freq), face = self.face_small },
        TextWidget:new{ text = signalLabel(s.up_signal), face = self.face_small },
        Button:new{ text = _("Change network"), width = cw, text_font_size = 16, enabled = not busy,
            callback = function() self:changeUpstream() end },
    })
    local hs = self:card(half, {
        self:label(_("HOTSPOT")),
        TextBoxWidget:new{ text = running and (s.go_ssid or "") or _("Off"), face = self.face, bold = true, width = cw },
        TextWidget:new{ text = running and bandLabel(s.go_freq) or (_("Will use ") .. (c.FREQ == "auto" and _("crossband") or bandLabel(c.FREQ))), face = self.face_small },
        TextWidget:new{ text = running and string.format(_("%d device(s)"), #s.clients) .. left or _("No devices"), face = self.face_small },
        running and s.adblock == "1" and TextWidget:new{ text = string.format(_("Ad filter · %s blocked"), s.dns_blocked or "0"), face = self.face_small } or VerticalSpan:new{ width = 0 },
        Button:new{ text = _("Name & password"), width = cw, text_font_size = 16, enabled = not busy,
            callback = function() self:editHotspot() end },
    }, not running)
    add(HorizontalGroup:new{ up, HorizontalSpan:new{ width = gap }, hs })

    -- QR + credentials
    if running then
        local ssid, pass = s.go_ssid or c.SSID, s.go_pass or c.PASS
        local qr_size = Screen:scaleBySize(112)
        local qr2_size = Screen:scaleBySize(76)
        local tw = w - qr_size - qr2_size - 2 * gap - 2 * (Size.border.thick + Screen:scaleBySize(12))
        add(self:card(w, {
            HorizontalGroup:new{
                align = "center",
                QRWidget:new{ text = "WIFI:T:WPA;S:" .. qrEscape(ssid) .. ";P:" .. qrEscape(pass) .. ";;", width = qr_size, height = qr_size },
                HorizontalSpan:new{ width = gap },
                VerticalGroup:new{
                    align = "left",
                    self:label(_("JOIN WITH A PHONE")),
                    VerticalSpan:new{ width = Screen:scaleBySize(6) },
                    TextBoxWidget:new{ text = ssid, face = self.face_mono, bold = true, width = tw },
                    TextBoxWidget:new{ text = pass, face = self.face_mono, bold = true, width = tw },
                    VerticalSpan:new{ width = Screen:scaleBySize(6) },
                    TextBoxWidget:new{ text = _("Scan to join, or type the password."), face = self.face_small, width = tw },
                },
                HorizontalSpan:new{ width = gap },
                VerticalGroup:new{
                    align = "center",
                    QRWidget:new{ text = "http://192.168.49.1", width = qr2_size, height = qr2_size },
                    VerticalSpan:new{ width = Screen:scaleBySize(4) },
                    self:label(_("MANAGE")),
                },
            },
        }))

        -- devices
        local list = VerticalGroup:new{ align = "left", self:label(_("CONNECTED DEVICES")),
            VerticalSpan:new{ width = Screen:scaleBySize(6) },
            LineWidget:new{ dimen = Geom:new{ w = w, h = Size.line.thick } } }
        if #s.clients == 0 then
            table.insert(list, VerticalSpan:new{ width = Screen:scaleBySize(8) })
            table.insert(list, TextWidget:new{ text = _("No devices yet"), face = self.face_small })
        end
        local MAXROWS = 3
        for i, cl in ipairs(s.clients) do
            if i > MAXROWS then
                table.insert(list, VerticalSpan:new{ width = Screen:scaleBySize(8) })
                table.insert(list, TextWidget:new{ text = string.format(_("+ %d more (see status page)"), #s.clients - MAXROWS), face = self.face_small })
                break
            end
            local name = (cl.host and cl.host ~= "" and cl.host ~= "*") and cl.host or cl.mac
            table.insert(list, VerticalSpan:new{ width = Screen:scaleBySize(8) })
            table.insert(list, HorizontalGroup:new{
                LeftContainer:new{ dimen = Geom:new{ w = math.floor(w * 0.45), h = Screen:scaleBySize(28) },
                    TextWidget:new{ text = name, face = self.face, bold = true, max_width = math.floor(w * 0.44) } },
                LeftContainer:new{ dimen = Geom:new{ w = math.floor(w * 0.33), h = Screen:scaleBySize(28) },
                    TextWidget:new{ text = cl.ip or "", face = self.face_small } },
                LeftContainer:new{ dimen = Geom:new{ w = w - math.floor(w * 0.45) - math.floor(w * 0.33), h = Screen:scaleBySize(28) },
                    TextWidget:new{ text = cl.signal and (cl.signal .. " dBm") or "", face = self.face_small } },
            })
            table.insert(list, LineWidget:new{ dimen = Geom:new{ w = w, h = Size.line.medium }, background = Blitbuffer.COLOR_GRAY })
        end
        add(list)
    elseif not busy then
        add(self:card(w, {
            TextBoxWidget:new{
                text = _("Starting swaps in a Wi-Fi Direct capable supplicant, opens a hotspot and shares this Kindle's connection. Stock Wi-Fi returns on Stop or reboot. The Kindle stays awake while the repeater runs."),
                face = self.face_small, width = w - 2 * (Size.border.thick + Screen:scaleBySize(12)) },
        }, true))
    end

    self.title_bar = TitleBar:new{
        width = self.dimen.w,
        title = string.format(_("Wi-Fi repeater · battery %s%%%s"), s.battery or "?", s.charging == "1" and "+" or ""),
        with_bottom_line = true,
        left_icon = "appbar.settings",
        left_icon_tap_callback = function() self:openOptions() end,
        close_callback = function() self:onClose() end,
        show_parent = self,
    }

    self[1] = FrameContainer:new{
        width = self.dimen.w, height = self.dimen.h,
        padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "left",
            self.title_bar,
            VerticalSpan:new{ width = gap },
            HorizontalGroup:new{ HorizontalSpan:new{ width = self.pad }, body },
        },
    }
end

function RepeaterScreen:refresh(full)
    self.status = Backend.status()
    self.conf = Backend.readConf()
    self:build()
    UIManager:setDirty(self, full and "full" or "ui")
end

function RepeaterScreen:schedulePoll()
    UIManager:unschedule(self.poll_func)
    local st = self.status.state
    local delay = (st == "starting" or st == "stopping") and 2 or 10
    self.poll_func = function()
        local before = self.status.state
        self:refresh(false)
        if self.status.state ~= before then
            UIManager:setDirty(self, "full") -- clean e-ink refresh on state change
        end
        self:schedulePoll()
    end
    UIManager:scheduleIn(delay, self.poll_func)
end

function RepeaterScreen:setState(state)
    self.status.state = state
    self:build()
    UIManager:setDirty(self, "ui")
    self:schedulePoll()
end

function RepeaterScreen:toggle()
    if self.status.state == "running" then
        Backend.run("stop")
        self:setState("stopping")
    else
        Backend.run("start")
        self:setState("starting")
    end
end

function RepeaterScreen:setBand(id)
    local c = Backend.readConf()
    c.FREQ = id
    Backend.writeConf(c)
    if self.status.state == "running" then
        Backend.run("band " .. id)
        self:setState("starting")
    else
        self:refresh(false)
    end
end

-- Options: auto-stop, battery guard, ad/tracker filter (each tap moves to the next value)
function RepeaterScreen:openOptions()
    local c = Backend.readConf()
    local running = self.status.state == "running"
    local AUTOSTOP = { { "0", _("never") }, { "60", "1 h" }, { "120", "2 h" }, { "240", "4 h" }, { "480", "8 h" } }
    local MINBATT = { { "0", _("off") }, { "10", "10%" }, { "15", "15%" }, { "20", "20%" }, { "30", "30%" } }
    local function label(list, v) for _, o in ipairs(list) do if o[1] == tostring(v) then return o[2] end end return tostring(v) end
    local function nextv(list, v)
        for i, o in ipairs(list) do if o[1] == tostring(v) then return list[i % #list + 1][1] end end
        return list[1][1]
    end
    local dialog
    local function reopen() UIManager:close(dialog); self:openOptions(); self:refresh(false) end
    dialog = ButtonDialog:new{
        title = _("Repeater options"),
        buttons = {
            { { text = _("Auto-stop: ") .. label(AUTOSTOP, c.AUTOSTOP), callback = function()
                local conf = Backend.readConf(); conf.AUTOSTOP = nextv(AUTOSTOP, conf.AUTOSTOP); Backend.writeConf(conf); reopen() end } },
            { { text = _("Stop below battery: ") .. label(MINBATT, c.MINBATT), callback = function()
                local conf = Backend.readConf(); conf.MINBATT = nextv(MINBATT, conf.MINBATT); Backend.writeConf(conf); reopen() end } },
            { { text = (c.ADBLOCK == "1" and "[x] " or "[ ] ") .. _("Block ads & trackers"), callback = function()
                local conf = Backend.readConf()
                conf.ADBLOCK = conf.ADBLOCK == "1" and "0" or "1"
                Backend.writeConf(conf)
                if running then Backend.run("filter " .. (conf.ADBLOCK == "1" and "on" or "off")) end
                reopen() end } },
            { { text = _("Close"), callback = function() UIManager:close(dialog) end } },
        },
    }
    UIManager:show(dialog)
end

function RepeaterScreen:changeUpstream()
    local info = InfoMessage:new{ text = _("Scanning for networks…") }
    UIManager:show(info)
    UIManager:forceRePaint()
    local list, err = NetworkMgr:getNetworkList()
    UIManager:close(info)
    if not list then
        UIManager:show(InfoMessage:new{ text = err or _("Scan failed") })
        return
    end
    table.sort(list, function(l, r) return (l.signal_quality or 0) > (r.signal_quality or 0) end)
    UIManager:show(require("ui/widget/networksetting"):new{
        network_list = list,
        connect_callback = function()
            UIManager:scheduleIn(8, function() self:refresh(true) end)
        end,
    })
end

function RepeaterScreen:editHotspot()
    local c = Backend.readConf()
    local suffix = (c.SSID or ""):gsub("^DIRECT%-", "")
    local dialog
    dialog = InputDialog:new{
        title = _("Hotspot name (after DIRECT-)"),
        input = suffix,
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Next"), is_enter_default = true, callback = function()
                local v = dialog:getInputText():gsub("[^%w%-_]", "")
                UIManager:close(dialog)
                if #v < 2 then
                    UIManager:show(InfoMessage:new{ text = _("Use at least 2 letters or digits.") })
                    return
                end
                self:editPassword(c, "DIRECT-" .. v)
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function RepeaterScreen:editPassword(c, ssid)
    local dialog
    dialog = InputDialog:new{
        title = _("Hotspot password (8–63 characters)"),
        input = c.PASS,
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local v = dialog:getInputText()
                if #v < 8 or #v > 63 or v:find('["\\]') then
                    UIManager:show(InfoMessage:new{ text = _("Password must be 8–63 characters, without \" or \\.") })
                    return
                end
                UIManager:close(dialog)
                c.SSID, c.PASS = ssid, v
                Backend.writeConf(c)
                if self.status.state == "running" then
                    Backend.run("band " .. (c.FREQ or "auto"))
                    self:setState("starting")
                    UIManager:show(InfoMessage:new{ text = _("Hotspot restarting with the new name and password."), timeout = 3 })
                else
                    self:refresh(false)
                end
            end },
        } },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function RepeaterScreen:onClose()
    UIManager:unschedule(self.poll_func)
    UIManager:close(self, "full")
    return true
end

function RepeaterScreen:onCloseWidget()
    UIManager:unschedule(self.poll_func)
end

---------------------------------------------------------------- plugin

local Repeater = WidgetContainer:extend{
    name = "repeater",
    is_doc_only = false,
}

function Repeater:init()
    self.ui.menu:registerToMainMenu(self)
end

function Repeater:open()
    if not Backend.installed() then
        UIManager:show(InfoMessage:new{ text = _("Repeater backend not found in ") .. EXT .. "." })
        return
    end
    local ok, err = pcall(function() UIManager:show(RepeaterScreen:new{}) end)
    if not ok then
        logger.err("Repeater: failed to open screen:", err)
        UIManager:show(InfoMessage:new{ text = "Repeater: " .. tostring(err) })
    end
end

function Repeater:addToMainMenu(menu_items)
    menu_items.wifi_repeater = {
        text = _("Wi-Fi repeater"),
        sorting_hint = "network",
        callback = function() self:open() end,
    }
end

return Repeater
