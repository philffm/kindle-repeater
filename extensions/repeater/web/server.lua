-- Kindle repeater phone status page.
-- Run with KOReader's LuaJIT from /mnt/us/koreader:
--   ./luajit /mnt/us/extensions/repeater/web/server.lua 192.168.49.1 80
-- Binds to the hotspot address only, so the upstream network can't reach it.
package.path = "common/?.lua;frontend/?.lua;" .. package.path
package.cpath = "common/?.so;libs/?.so;" .. package.cpath
local socket = require("socket")

local HOST, PORT = arg[1] or "192.168.49.1", tonumber(arg[2] or 80)
local T = rawget(_G, "SERVER_TEST")        -- a test sets this table before loading the file
local EXT = T and T.EXT or "/mnt/us/extensions/repeater"
local RUN = T and T.RUN or "/tmp/repeater"
local ARP = T and T.ARP or "/proc/net/arp"
local SCRIPT = EXT .. "/bin/repeater.sh"
local M = {}

local function readfile(p)
    local f = io.open(p, "rb"); if not f then return nil end
    local d = f:read("*a"); f:close(); return d
end

local function status()
    if T and T.status then return T.status() end
    local p = io.popen("REPEATER_QUIET=1 sh " .. SCRIPT .. " status 2>/dev/null")
    local t = { clients = {} }
    for line in p:lines() do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k == "client" then
            local mac, ip, host, sig, secs = v:match("^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)$")
            table.insert(t.clients, { mac = mac, ip = ip, host = host, signal = tonumber(sig), secs = tonumber(secs) })
        elseif k then
            t[k] = tonumber(v) or v
        end
    end
    p:close()
    return t
end

-- throughput from byte-counter deltas between polls
local last = nil
local function with_rates(t)
    local now = socket.gettime()
    if t.rx_bytes and t.tx_bytes then
        if last and now > last.t then
            local dt = now - last.t
            -- rx on the hotspot = what clients upload; tx = what they download
            t.up_mbps = math.max(0, (t.rx_bytes - last.rx) * 8 / dt / 1e6)
            t.down_mbps = math.max(0, (t.tx_bytes - last.tx) * 8 / dt / 1e6)
        end
        last = { t = now, rx = t.rx_bytes, tx = t.tx_bytes }
    end
    return t
end

local function json(v)
    local ty = type(v)
    if ty == "table" then
        if #v > 0 or next(v) == nil and getmetatable(v) == "array" then
            local o = {}
            for i = 1, #v do o[i] = json(v[i]) end
            return "[" .. table.concat(o, ",") .. "]"
        end
        local o = {}
        for k, x in pairs(v) do o[#o + 1] = json(tostring(k)) .. ":" .. json(x) end
        return "{" .. table.concat(o, ",") .. "}"
    elseif ty == "string" then
        return '"' .. v:gsub('[%c"\\]', function(c)
            return string.format("\\u%04x", c:byte())
        end) .. '"'
    elseif ty == "number" then
        return (v ~= v or v == math.huge or v == -math.huge) and "null" or string.format("%.14g", v)
    elseif ty == "boolean" then
        return tostring(v)
    end
    return "null"
end

local function spawn(args)
    if T and T.spawn then return T.spawn(args) end
    os.execute("REPEATER_QUIET=1 setsid nohup sh " .. SCRIPT .. " " .. args .. " >/dev/null 2>&1 &")
end

----------------------------------------------------------------------------------------------
-- guard API. Changes are POST only, every value is checked against a strict pattern, and a
-- guarded device (or one whose MAC is unknown while the guard is on) can change nothing.
----------------------------------------------------------------------------------------------
local function valid_name(n)
    if type(n) ~= "string" or #n > 253 or #n < 3 then return false end
    if not n:match("^[a-z0-9_-]+%.[a-z0-9_.-]+$") then return false end
    for label in (n .. "."):gmatch("([^.]*)%.") do
        if #label < 1 or #label > 63 then return false end
    end
    return true
end
local function valid_mac(m) return type(m) == "string" and m:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") ~= nil and m == m:lower() end
M.valid_name, M.valid_mac = valid_name, valid_mac

local function lines_of(path, max)
    local out, f = {}, io.open(path, "r")
    if not f then return out end
    for line in f:lines() do
        out[#out + 1] = line
        if #out >= (max or 2000) then break end
    end
    f:close()
    return out
end

local function names_of(path, check)
    local out = {}
    for _, line in ipairs(lines_of(path)) do
        local d = line:gsub("#.*", ""):match("^%s*(.-)%s*$"):lower()
        if d ~= "" and check(d) then out[#out + 1] = d end
    end
    return out
end

local function guard_mode()
    local f = io.open(RUN .. "/guard.mode", "r")
    local line = f and f:read("*l") or ""
    if f then f:close() end
    local m = line:match("^(%a+)")
    if m == "watch" or m == "approve" then return m end
    return "off"
end

local function mac_of(ip)
    local f = io.open(ARP, "r")
    if not f then return nil end
    f:read("*l")
    for line in f:lines() do
        local a, flags, mac = line:match("^(%S+)%s+%S+%s+(%S+)%s+(%S+)")
        if a == ip and flags == "0x2" and mac ~= "00:00:00:00:00:00" then f:close(); return mac:lower() end
    end
    f:close()
    return nil
end

local function guarded_macs()
    local set = {}
    for _, m in ipairs(names_of(EXT .. "/guarded.txt", valid_mac)) do set[m] = true end
    return set
end

local function peer_guarded(peer)
    if peer == HOST or peer == "127.0.0.1" then return false end   -- the Kindle itself
    local mac = mac_of(peer)
    if not mac then return guard_mode() ~= "off" end                -- unknown: closed while the guard is on
    return guarded_macs()[mac] == true
end
M.peer_guarded = peer_guarded

local function arr(t) return setmetatable(t, { __metatable = "array" }) end

local function guard_state(peer)
    local g = { mode = guard_mode(), guarded = arr({}), pending = arr({}), allowed = arr({}), blocked = arr({}), counts = {} }
    for mac in pairs(guarded_macs()) do g.guarded[#g.guarded + 1] = mac end
    table.sort(g.guarded)
    for _, line in ipairs(lines_of(RUN .. "/guard.pending", 200)) do
        local name, n, first, last, ip, mac = line:match("^([^\t]*)\t(%d+)\t(%d+)\t(%d+)\t([^\t]*)\t([^\t]*)$")
        if name and valid_name(name) then
            g.pending[#g.pending + 1] = { name = name, n = tonumber(n), first = tonumber(first), last = tonumber(last), ip = ip, mac = mac }
        end
    end
    for _, a in ipairs({ { "/allow.txt", EXT, "always" }, { "/allow.session", RUN, "session" } }) do
        for _, d in ipairs(names_of(a[2] .. a[1], valid_name)) do g.allowed[#g.allowed + 1] = { name = d, scope = a[3] } end
    end
    for _, a in ipairs({ { "/deny.txt", EXT, "always" }, { "/deny.session", RUN, "session" } }) do
        for _, d in ipairs(names_of(a[2] .. a[1], valid_name)) do g.blocked[#g.blocked + 1] = { name = d, scope = a[3] } end
    end
    for _, line in ipairs(lines_of(RUN .. "/guard.info", 20)) do
        local k, v = line:match("^(%a[%w_]*)=(%d+)$")
        if k then g.counts[k] = tonumber(v) end
    end
    g.you_guarded = peer_guarded(peer)
    g.now = os.time()
    return g
end

local NAME_ACTS = {
    ["allow-session"] = true, ["allow-always"] = true, ["deny-session"] = true, ["deny-always"] = true,
    unallow = true, undeny = true,
}

local function append_cmd(line)
    local path = RUN .. "/guard.cmd"
    local f = io.open(path, "a")
    if not f then return false end
    local size = f:seek("end")
    if size and size > 65536 then f:close(); return false end   -- dns.lua is not reading: do not fill the tmpfs
    f:write(line, "\n"); f:close()
    return true
end

local OK, BAD = '{"ok":true}', '{"ok":false}'

-- returns status line, content type, body
local function handle(method, path, peer)
    method, path = method or "", path or ""
    if #path > 400 then return "414 URI Too Long", "text/plain", "too long" end
    if method == "POST" and peer_guarded(peer) then
        return "403 Forbidden", "application/json", '{"ok":false,"error":"guarded device"}'
    end
    if method == "GET" and (path == "/" or path == "/index.html") then
        return "200 OK", "text/html; charset=utf-8", readfile(EXT .. "/web/index.html") or "missing index.html"
    elseif method == "GET" and path == "/api/status" then
        local t = (T and T.status) and T.status() or with_rates(status())
        for _, cl in ipairs(t.clients) do cl.you = (cl.ip == peer) end
        setmetatable(t.clients, { __metatable = "array" })
        return "200 OK", "application/json", json(t)
    elseif method == "GET" and path == "/api/guard" then
        return "200 OK", "application/json", json(guard_state(peer))
    elseif method == "POST" and path == "/api/stop" then
        spawn("stop")
        return "200 OK", "application/json", OK
    elseif method == "POST" and path:match("^/api/band%?f=") then
        local f = path:match("f=(%w+)")
        if f == "auto" or f == "2437" or f == "2412" or f == "2462" or f == "5180" or f == "5745" then
            spawn("band " .. f)
            return "200 OK", "application/json", OK
        end
        return "400 Bad Request", "application/json", BAD
    elseif method == "POST" and path:match("^/api/config%?") then
        -- one setting per request: autostop=<min>, minbatt=<percent>, adblock=0|1 (values are whitelisted)
        local k, v = path:match("^/api/config%?(%a+)=(%d+)$")
        local allowed = {
            autostop = { ["0"] = 1, ["60"] = 1, ["120"] = 1, ["240"] = 1, ["480"] = 1 },
            minbatt = { ["0"] = 1, ["10"] = 1, ["15"] = 1, ["20"] = 1, ["30"] = 1 },
            adblock = { ["0"] = 1, ["1"] = 1 },
        }
        if k and allowed[k] and allowed[k][v] then
            if k == "adblock" then spawn("filter " .. (v == "1" and "on" or "off"))
            else spawn("set " .. k:upper() .. " " .. v) end
            return "200 OK", "application/json", OK
        end
        return "400 Bad Request", "application/json", BAD
    elseif path:match("^/api/guard/") or path == "/api/guard" then
        local p, q = path:match("^([^?]*)%??(.*)$")
        if method ~= "POST" or p == "/api/guard" then return "405 Method Not Allowed", "application/json", BAD end
        if p == "/api/guard/mode" then
            local m = q:match("^m=(%l+)$")
            if m == "off" or m == "watch" or m == "approve" then
                spawn("guard " .. m)
                return "200 OK", "application/json", OK
            end
        elseif p == "/api/guard/client" then
            local mac, on = q:match("^mac=([%x:]+)&on=([01])$")
            if valid_mac(mac) then
                spawn("guard " .. (on == "1" and "add " or "del ") .. mac)
                return "200 OK", "application/json", OK
            end
        elseif p == "/api/guard/name" then
            local act, d = q:match("^act=([%l-]+)&d=([%l%d._-]+)$")
            if act and NAME_ACTS[act] and valid_name(d) then
                if append_cmd(act .. " " .. d) then return "200 OK", "application/json", OK end
                return "503 Service Unavailable", "application/json", BAD
            end
        end
        return "400 Bad Request", "application/json", BAD
    end
    return "404 Not Found", "text/plain", "not found"
end
M.handle = handle

if T then return M end

local function respond(c, code, ctype, body)
    c:send(string.format("HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        code, ctype, #body) .. body)
end

local server = assert(socket.bind(HOST, PORT))
server:settimeout(nil)
io.stderr:write(os.date("%H:%M:%S") .. " web: listening on " .. HOST .. ":" .. PORT .. "\n")

while true do
    local c = server:accept()
    if c then
        c:settimeout(5)
        local req = c:receive("*l")
        local method, path = (req or ""):match("^(%u+) (%S+)")
        -- drain headers
        repeat local h = c:receive("*l") until not h or h == ""
        local peer = c:getpeername()
        local ok, err = pcall(function()
            respond(c, handle(method, path, peer))
        end)
        if not ok then io.stderr:write("web error: " .. tostring(err) .. "\n") end
        c:close()
    end
end
