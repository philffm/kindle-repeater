-- Tiny DNS forwarder with an ad/tracker blocklist for the repeater hotspot.
-- Run with KOReader's LuaJIT from /mnt/us/koreader:
--   ./luajit dns.lua <bind-ip> <blocklist> <block-flag-file> <stats-file>
-- Always forwards queries to the Kindle's own resolver. While <block-flag-file> exists,
-- names on the blocklist (and their subdomains) get 0.0.0.0 / :: instead.
package.path = "common/?.lua;frontend/?.lua;" .. package.path
package.cpath = "common/?.so;libs/?.so;" .. package.cpath
local socket = require("socket")

local BIND, LIST, FLAG, STATS = arg[1] or "192.168.49.1", arg[2], arg[3], arg[4]
local MAX_PENDING, TIMEOUT = 64, 3

-- blocklist: one domain per line, # comments allowed
local blocked = {}
do
    local f = LIST and io.open(LIST, "r")
    if f then
        for line in f:lines() do
            local d = line:gsub("#.*", ""):match("^%s*(.-)%s*$")
            if d and d ~= "" then blocked[d:lower()] = true end
        end
        f:close()
    end
end

local function is_blocked(name)
    while name and name ~= "" do
        if blocked[name] then return true end
        name = name:match("^[^.]*%.(.+)$")
    end
    return false
end

-- first IPv4 nameserver of the Kindle itself (re-read now and then: it changes with the upstream network)
local upstream, upstream_at = "1.1.1.1", 0
local function get_upstream()
    if os.time() - upstream_at < 30 then return upstream end
    upstream_at = os.time()
    local f = io.open("/etc/resolv.conf", "r")
    if f then
        for line in f:lines() do
            local ip = line:match("^nameserver%s+(%d+%.%d+%.%d+%.%d+)")
            if ip and ip ~= BIND then upstream = ip; break end
        end
        f:close()
    end
    return upstream
end

local function flag_on()
    local f = FLAG and io.open(FLAG, "r")
    if f then f:close() return true end
    return false
end

-- parse the first question: returns lowercase name, qtype, offset after the question (or nil)
local function parse_question(pkt)
    if #pkt < 17 then return nil end
    local flags_hi = pkt:byte(3)
    if flags_hi >= 128 then return nil end            -- a response, not a query
    if pkt:byte(5) * 256 + pkt:byte(6) ~= 1 then return nil end
    local pos, labels = 13, {}
    while true do
        local len = pkt:byte(pos)
        if not len or len >= 64 then return nil end  -- compression pointers don't occur in questions
        if len == 0 then pos = pos + 1; break end
        labels[#labels + 1] = pkt:sub(pos + 1, pos + len)
        pos = pos + len + 1
    end
    if pos + 3 > #pkt then return nil end
    local qtype = pkt:byte(pos) * 256 + pkt:byte(pos + 1)
    return table.concat(labels, "."):lower(), qtype, pos + 4
end

local function blocked_reply(pkt, qtype, qend)
    local rd = pkt:byte(3) % 2                        -- keep the client's RD bit
    local answers = (qtype == 1 or qtype == 28) and 1 or 0
    local out = { pkt:sub(1, 2), string.char(0x80 + rd, 0x80), "\0\1", "\0" .. string.char(answers), "\0\0\0\0", pkt:sub(13, qend - 1) }
    if answers == 1 then
        local rdlen = (qtype == 1) and 4 or 16
        out[#out + 1] = "\192\12" .. string.char(0, qtype) .. "\0\1" .. "\0\0\0\60" .. "\0" .. string.char(rdlen) .. string.rep("\0", rdlen)
    end
    return table.concat(out)
end

local server = assert(socket.udp())
assert(server:setsockname(BIND, 53))
server:settimeout(0)

local pending = {}  -- sock -> { ip, port, deadline }
local npending = 0
local total, nblocked, last_write = 0, 0, 0

local function write_stats(force)
    local now = os.time()
    if not STATS or (not force and now - last_write < 10) then return end
    last_write = now
    local f = io.open(STATS, "w")
    if f then f:write(total, " ", nblocked, "\n"); f:close() end
end

local function drop(sock)
    if pending[sock] then pending[sock] = nil; npending = npending - 1 end
    sock:close()
end

write_stats(true)
while true do
    local watch = { server }
    for s in pairs(pending) do watch[#watch + 1] = s end
    local ready = socket.select(watch, nil, 1)
    for _, s in ipairs(ready or {}) do
        if s == server then
            local pkt, ip, port = server:receivefrom()
            while pkt do
                local name, qtype, qend = parse_question(pkt)
                if name then
                    total = total + 1
                    if flag_on() and is_blocked(name) then
                        nblocked = nblocked + 1
                        server:sendto(blocked_reply(pkt, qtype, qend), ip, port)
                    elseif npending < MAX_PENDING then
                        local u = socket.udp()
                        u:settimeout(0)
                        if u:setpeername(get_upstream(), 53) and u:send(pkt) then
                            pending[u] = { ip = ip, port = port, deadline = os.time() + TIMEOUT }
                            npending = npending + 1
                        else
                            u:close()
                        end
                    end
                end
                pkt, ip, port = server:receivefrom()
            end
        elseif pending[s] then
            local reply = s:receive()
            if reply then server:sendto(reply, pending[s].ip, pending[s].port) end
            drop(s)
        end
    end
    local now = os.time()
    for s, p in pairs(pending) do
        if p.deadline < now then drop(s) end
    end
    write_stats(false)
end
