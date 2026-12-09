-- Kindle repeater phone status page.
-- Run with KOReader's LuaJIT from /mnt/us/koreader:
--   ./luajit /mnt/us/extensions/repeater/web/server.lua 192.168.49.1 80
-- Binds to the hotspot address only, so the upstream network can't reach it.
package.path = "common/?.lua;frontend/?.lua;" .. package.path
package.cpath = "common/?.so;libs/?.so;" .. package.cpath
local socket = require("socket")

local HOST, PORT = arg[1] or "192.168.49.1", tonumber(arg[2] or 80)
local EXT = "/mnt/us/extensions/repeater"
local SCRIPT = EXT .. "/bin/repeater.sh"

local function readfile(p)
    local f = io.open(p, "rb"); if not f then return nil end
    local d = f:read("*a"); f:close(); return d
end

local function status()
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
    os.execute("REPEATER_QUIET=1 setsid nohup sh " .. SCRIPT .. " " .. args .. " >/dev/null 2>&1 &")
end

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
            if method == "GET" and (path == "/" or path == "/index.html") then
                respond(c, "200 OK", "text/html; charset=utf-8", readfile(EXT .. "/web/index.html") or "missing index.html")
            elseif method == "GET" and path == "/api/status" then
                local t = with_rates(status())
                for _, cl in ipairs(t.clients) do cl.you = (cl.ip == peer) end
                setmetatable(t.clients, { __metatable = "array" })
                respond(c, "200 OK", "application/json", json(t))
            elseif method == "POST" and path == "/api/stop" then
                spawn("stop")
                respond(c, "200 OK", "application/json", '{"ok":true}')
            elseif method == "POST" and path:match("^/api/band%?f=") then
                local f = path:match("f=(%w+)")
                if f == "auto" or f == "2437" or f == "2412" or f == "2462" or f == "5180" or f == "5745" then
                    spawn("band " .. f)
                    respond(c, "200 OK", "application/json", '{"ok":true}')
                else
                    respond(c, "400 Bad Request", "application/json", '{"ok":false}')
                end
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
                    respond(c, "200 OK", "application/json", '{"ok":true}')
                else
                    respond(c, "400 Bad Request", "application/json", '{"ok":false}')
                end
            else
                respond(c, "404 Not Found", "text/plain", "not found")
            end
        end)
        if not ok then io.stderr:write("web error: " .. tostring(err) .. "\n") end
        c:close()
    end
end
