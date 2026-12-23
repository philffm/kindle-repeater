-- Tiny DNS forwarder with an ad/tracker blocklist for the repeater hotspot.
-- Run with KOReader's LuaJIT from /mnt/us/koreader:
--   ./luajit dns.lua <bind-ip> <blocklist> <block-flag-file> <stats-file> [<ext-dir> <run-dir> [<go-if> [<iptables>]]]
-- Always forwards queries to the Kindle's own resolver. While <block-flag-file> exists,
-- names on the blocklist (and their subdomains) get 0.0.0.0 / :: instead.
--
-- Guard (only when <ext-dir> and <run-dir> are given; with 4 arguments nothing below runs):
--   $RUN/guard.mode  "off|watch|approve <generation>", written by repeater.sh
--   watch:   names asked by guarded devices are listed, nothing is blocked
--   approve: guarded devices only get answers for names in allow.txt / allow.session;
--            other names are answered 0.0.0.0 (5 s) and listed as pending. deny beats allow.
--            The IPs of allowed answers are let through in iptables chain REPGUARDG, devices
--            that are not guarded are let through by RETURN rules in chain REPGUARD.
-- Plain Lua 5.1 syntax only (it also runs under LuaJIT).
package.path = "common/?.lua;frontend/?.lua;" .. package.path
package.cpath = "common/?.so;libs/?.so;" .. package.cpath
local socket = require("socket")

local M = {}
local BIND, LIST, FLAG, STATS = arg[1] or "192.168.49.1", arg[2], arg[3], arg[4]
local EXT, RUN, GOIF, IPT = arg[5], arg[6], arg[7], arg[8] or "iptables"
if GOIF == "" then GOIF = nil end
local GUARD_ON = EXT ~= nil and RUN ~= nil
local MAX_PENDING, TIMEOUT = 64, 3

local clock = os.time
function M.set_clock(f) clock = f end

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

-- name or one of its parent domains is in the set
local function in_set(set, name)
    while name and name ~= "" do
        if set[name] then return true end
        name = name:match("^[^.]*%.(.+)$")
    end
    return false
end
local function is_blocked(name) return in_set(blocked, name) end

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

local function blocked_reply(pkt, qtype, qend, ttl)
    ttl = ttl or 60
    local rd = pkt:byte(3) % 2                        -- keep the client's RD bit
    local answers = (qtype == 1 or qtype == 28) and 1 or 0
    local out = { pkt:sub(1, 2), string.char(0x80 + rd, 0x80), "\0\1", "\0" .. string.char(answers), "\0\0\0\0", pkt:sub(13, qend - 1) }
    if answers == 1 then
        local rdlen = (qtype == 1) and 4 or 16
        out[#out + 1] = "\192\12" .. string.char(0, qtype) .. "\0\1" .. "\0\0\0" .. string.char(ttl) .. "\0" .. string.char(rdlen) .. string.rep("\0", rdlen)
    end
    return table.concat(out)
end

----------------------------------------------------------------------------------------------
-- guard
----------------------------------------------------------------------------------------------
local P = {}
local cfg = { arp = "/proc/net/arp", dumpleases = nil }
M.cfg = cfg
if GUARD_ON then
    P.mode, P.cmd = RUN .. "/guard.mode", RUN .. "/guard.cmd"
    P.pending, P.info = RUN .. "/guard.pending", RUN .. "/guard.info"
    P.allow, P.allow_s = EXT .. "/allow.txt", RUN .. "/allow.session"
    P.deny, P.deny_s = EXT .. "/deny.txt", RUN .. "/deny.session"
    P.guarded = EXT .. "/guarded.txt"
    cfg.dumpleases = "dumpleases -f " .. RUN .. "/udhcpd.leases 2>/dev/null"
end
M.paths = P

local NSTATIC = 2            -- fixed rules at the head of REPGUARDG (tcp 53, tcp 853); accepts go behind them
local MAX_LEARN, MAX_NAMES, MAX_SRC, MAX_LINES, MAX_SHOW = 512, 300, 128, 2000, 100
local TTL_MIN, TTL_MAX = 300, 3600
local PREFIX = BIND:match("^(%d+%.%d+%.%d+%.)") or "192.168.49."

local G = {                  -- runtime state (exported for tests)
    mode = "off", gen = nil,
    allow = {}, allow_s = {}, deny = {}, deny_s = {}, gmacs = {},
    names = {}, nnames = 0,
    learned = {}, nlearned = 0, ret = {}, nret = 0,
    asked = 0, gblocked = 0, errors = 0, logs = 0,
    dirty = false, t = {},
}
M.G = G

local function glog(msg)
    G.logs = G.logs + 1
    if G.logs <= 200 then io.stderr:write(os.date("%H:%M:%S") .. " guard: " .. msg .. "\n") end
end

-- domain: lower-case letters, digits, . - _ ; at least two labels, labels 1..63, at most 253 in all
local function valid_name(n)
    if type(n) ~= "string" or #n > 253 or #n < 3 then return false end
    if not n:match("^[a-z0-9_-]+%.[a-z0-9_.-]+$") then return false end
    for label in (n .. "."):gmatch("([^.]*)%.") do
        if #label < 1 or #label > 63 then return false end
    end
    return true
end
M.valid_name = valid_name

local function valid_mac(m) return type(m) == "string" and m:match("^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$") ~= nil end
M.valid_mac = valid_mac

local function read_lines(path)
    local out, f = {}, io.open(path, "r")
    if not f then return out end
    for line in f:lines() do
        out[#out + 1] = line
        if #out >= MAX_LINES then break end
    end
    f:close()
    return out
end

local function clean(line)
    return (line:gsub("#.*", ""):match("^%s*(.-)%s*$"):lower())
end

local function load_set(path, check)
    local set = {}
    for _, line in ipairs(read_lines(path)) do
        local d = clean(line)
        if d ~= "" and check(d) then set[d] = true end
    end
    return set
end

local function file_append(path, name)
    for _, line in ipairs(read_lines(path)) do
        if clean(line) == name then return true end
    end
    if #read_lines(path) >= MAX_LINES then glog("list full: " .. path); return false end
    local f = io.open(path, "a")
    if not f then glog("cannot write " .. path); return false end
    f:write(name, "\n"); f:close()
    return true
end

local function file_remove(path, name)
    local lines = read_lines(path)
    local keep, changed = {}, false
    for _, line in ipairs(lines) do
        if clean(line) == name then changed = true else keep[#keep + 1] = line end
    end
    if not changed then return end
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then glog("cannot write " .. tmp); return end
    for _, line in ipairs(keep) do f:write(line, "\n") end
    f:close()
    os.rename(tmp, path)
end

function M.reload_lists()
    G.allow, G.allow_s = load_set(P.allow, valid_name), load_set(P.allow_s, valid_name)
    G.deny, G.deny_s = load_set(P.deny, valid_name), load_set(P.deny_s, valid_name)
    G.gmacs = load_set(P.guarded, valid_mac)
end

local function allowed(name) return in_set(G.allow, name) or in_set(G.allow_s, name) end
local function denied(name) return in_set(G.deny, name) or in_set(G.deny_s, name) end

-- iptables -----------------------------------------------------------------------------------
local function ipt(args)
    local r = os.execute(IPT .. " " .. args .. " >/dev/null 2>&1")
    return r == 0 or r == true
end

local function valid_ip(ip)
    local a, b, c, d = tostring(ip):match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not a or #ip > 15 then return false end
    return tonumber(a) <= 255 and tonumber(b) <= 255 and tonumber(c) <= 255 and tonumber(d) <= 255
end
M.valid_ip = valid_ip

-- addresses that are never let through: this network, loopback, link-local, private, multicast and up
local function public_ip(ip)
    if not valid_ip(ip) then return false end
    local a, b = ip:match("^(%d+)%.(%d+)%.")
    a, b = tonumber(a), tonumber(b)
    if a == 0 or a == 10 or a == 127 or a >= 224 then return false end
    if a == 169 and b == 254 then return false end
    if a == 172 and b >= 16 and b <= 31 then return false end
    if a == 192 and b == 168 then return false end
    return true
end
M.public_ip = public_ip

-- the commands (argument strings after "iptables"), public so a test can compare them
function M.rule_accept(ip, op) return (op == "-I" and "-I REPGUARDG " .. (NSTATIC + 1) or (op .. " REPGUARDG")) .. " -d " .. ip .. " -j ACCEPT" end
function M.rule_return(ip, op) return (op == "-I" and "-I REPGUARD 1" or (op .. " REPGUARD")) .. " -s " .. ip .. " -j RETURN" end

local function rule_add(spec, ip)
    if not valid_ip(ip) then return false end
    if ipt(spec(ip, "-C")) then return true end            -- already there
    if ipt(spec(ip, "-I")) then return true end
    G.errors = G.errors + 1
    glog("iptables -I failed for " .. ip)
    return false
end
local function rule_del(spec, ip)
    if not valid_ip(ip) then return false end
    if ipt(spec(ip, "-D")) then return true end
    if not ipt(spec(ip, "-C")) then return true end        -- it is gone already
    G.errors = G.errors + 1
    glog("iptables -D failed for " .. ip)
    return false
end

local function chain_active() return G.mode == "approve" end

-- IP -> MAC from the ARP table of the hotspot interface (fallback: the DHCP leases) -------------
local arp_t, arp_at, lease_t, lease_at = {}, -100, {}, -100
local function read_arp()
    local t, f = {}, io.open(cfg.arp, "r")
    if f then
        f:read("*l")
        for line in f:lines() do
            local ip, flags, mac, dev = line:match("^(%S+)%s+%S+%s+(%S+)%s+(%S+)%s+%S+%s+(%S+)")
            if ip and flags == "0x2" and valid_mac(mac) and mac ~= "00:00:00:00:00:00" and (not GOIF or dev == GOIF) then
                t[ip] = mac:lower()
            end
        end
        f:close()
    end
    return t
end
local function read_leases()
    local t = {}
    if not cfg.dumpleases then return t end
    local p = io.popen(cfg.dumpleases, "r")
    if not p then return t end
    p:read("*l")
    for line in p:lines() do
        local mac, ip = line:match("^(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)%s+(%d+%.%d+%.%d+%.%d+)")
        if mac then t[ip] = mac:lower() end
    end
    p:close()
    return t
end

local function in_subnet(ip) return type(ip) == "string" and ip:sub(1, #PREFIX) == PREFIX and ip ~= BIND end

local function mac_of(ip)
    local now = clock()
    if now - arp_at >= 3 then arp_t, arp_at = read_arp(), now end
    if arp_t[ip] then return arp_t[ip] end
    if now - lease_at >= 3 then lease_t, lease_at = read_leases(), now end
    return lease_t[ip]
end
M.mac_of = mac_of

-- is this source a guarded client? unknown MAC: not guarded in watch, guarded in approve
local function client_guarded(ip, mode)
    if not in_subnet(ip) then return false, nil end
    local mac = mac_of(ip)
    if not mac then return mode == "approve", nil end
    return G.gmacs[mac] == true, mac
end
M.client_guarded = client_guarded

-- names asked by guarded clients ---------------------------------------------------------------
local function record_name(name, ip, mac)
    if not valid_name(name) then return end
    local now = clock()
    G.asked = G.asked + 1
    local e = G.names[name]
    if e then
        e.n, e.last, e.ip, e.mac = e.n + 1, now, ip, mac
    else
        if G.nnames >= MAX_NAMES then                      -- drop the one asked longest ago
            local oldest, ot
            for k, v in pairs(G.names) do
                if not ot or v.last < ot then oldest, ot = k, v.last end
            end
            if oldest then G.names[oldest] = nil; G.nnames = G.nnames - 1 end
        end
        G.names[name] = { n = 1, first = now, last = now, ip = ip, mac = mac }
        G.nnames = G.nnames + 1
    end
    G.dirty = true
end

-- decision for one query: "forward", "block" or "learn" (forward and let the answer's IPs through)
local function decide_guard(name, ip)
    local mode = G.mode
    if mode ~= "watch" and mode ~= "approve" then return "forward" end
    local g, mac = client_guarded(ip, mode)
    if not g then return "forward" end
    if mode == "watch" then record_name(name, ip, mac); return "forward" end
    if denied(name) then G.gblocked = G.gblocked + 1; return "block" end
    if allowed(name) then return "learn" end
    record_name(name, ip, mac)
    G.gblocked = G.gblocked + 1
    return "block"
end

function M.decide(name, ip)
    if not GUARD_ON then return "forward" end
    local ok, r = pcall(decide_guard, name, ip)
    if not ok then
        G.errors = G.errors + 1
        glog("decision failed, forwarding: " .. tostring(r))
        return "forward"
    end
    return r
end

-- answers: A/AAAA records of a DNS reply (compression pointers skipped, every read bounds-checked)
local function u16(s, p) local a, b = s:byte(p, p + 1); if not b then return nil end; return a * 256 + b end

local function skip_name(pkt, pos)
    local labels = 0
    while true do
        local len = pkt:byte(pos)
        if not len then return nil end
        if len >= 192 then                                   -- pointer: two bytes, must point backwards
            local lo = pkt:byte(pos + 1)
            if not lo or (len - 192) * 256 + lo >= pos - 1 then return nil end
            return pos + 2
        elseif len == 0 then
            return pos + 1
        elseif len >= 64 then
            return nil
        end
        pos = pos + 1 + len
        labels = labels + 1
        if labels > 127 then return nil end
    end
end

-- returns a list of { type = 1|28, ttl = n, ip = "a.b.c.d" (type 1 only) }; never raises
function M.parse_answers(pkt)
    local out = {}
    if type(pkt) ~= "string" or #pkt < 12 or #pkt > 4096 then return out end
    if pkt:byte(3) < 128 or pkt:byte(4) % 16 ~= 0 then return out end   -- not a response / error code
    local qd, an = u16(pkt, 5), u16(pkt, 7)
    if qd > 4 then return out end
    if an > 64 then an = 64 end
    local pos = 13
    for _ = 1, qd do
        pos = skip_name(pkt, pos)
        if not pos then return out end
        pos = pos + 4
    end
    for _ = 1, an do
        pos = skip_name(pkt, pos)
        if not pos or pos + 9 > #pkt then return out end
        local rtype, rclass, rdlen = u16(pkt, pos), u16(pkt, pos + 2), u16(pkt, pos + 8)
        local b1, b2, b3, b4 = pkt:byte(pos + 4, pos + 7)
        local ttl = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
        local rd = pos + 10
        if rd + rdlen - 1 > #pkt then return out end
        if rclass == 1 and rtype == 1 and rdlen == 4 then
            local a, b, c, d = pkt:byte(rd, rd + 3)
            out[#out + 1] = { type = 1, ttl = ttl, ip = string.format("%d.%d.%d.%d", a, b, c, d) }
        elseif rclass == 1 and rtype == 28 and rdlen == 16 then
            out[#out + 1] = { type = 28, ttl = ttl }
        end
        pos = rd + rdlen
    end
    return out
end

local function forget_oldest_learned()
    local victim, vt
    for ip, exp in pairs(G.learned) do
        if not vt or exp < vt then victim, vt = ip, exp end
    end
    if victim then
        rule_del(M.rule_accept, victim)
        G.learned[victim] = nil; G.nlearned = G.nlearned - 1
    end
end

-- let one IP through (approve mode only); ttl is clamped to 300..3600 s
function M.learn_ip(ip, ttl)
    if not chain_active() or not public_ip(ip) then return false end
    ttl = math.max(TTL_MIN, math.min(TTL_MAX, tonumber(ttl) or TTL_MIN))
    local exp = clock() + ttl
    local old = G.learned[ip]
    if old then
        if exp > old then G.learned[ip] = exp end
        return true
    end
    if G.nlearned >= MAX_LEARN then forget_oldest_learned() end
    if not rule_add(M.rule_accept, ip) then return false end
    G.learned[ip] = exp; G.nlearned = G.nlearned + 1
    G.dirty = true
    return true
end

function M.learn_reply(reply)
    local ok, err = pcall(function()
        for _, a in ipairs(M.parse_answers(reply)) do
            if a.type == 1 then M.learn_ip(a.ip, a.ttl) end   -- IPv6 is never forwarded here: AAAA is not added
        end
    end)
    if not ok then G.errors = G.errors + 1; glog("learn failed: " .. tostring(err)) end
end

-- remove learned IPs whose time is up (once a minute)
function M.sweep()
    local now = clock()
    if not chain_active() then return end
    for ip, exp in pairs(G.learned) do
        if exp <= now and rule_del(M.rule_accept, ip) then
            G.learned[ip] = nil; G.nlearned = G.nlearned - 1; G.dirty = true
        end
    end
end

-- RETURN rule for every known client that is not guarded; everything else falls through to REPGUARDG
function M.sync_sources()
    if not chain_active() then return end
    local want, n = {}, 0
    for ip, mac in pairs(read_arp()) do
        if in_subnet(ip) and not G.gmacs[mac] and n < MAX_SRC then want[ip] = true; n = n + 1 end
    end
    for ip in pairs(want) do
        if not G.ret[ip] and rule_add(M.rule_return, ip) then G.ret[ip] = true; G.nret = G.nret + 1; G.dirty = true end
    end
    for ip in pairs(G.ret) do
        if not want[ip] and rule_del(M.rule_return, ip) then G.ret[ip] = nil; G.nret = G.nret - 1; G.dirty = true end
    end
end

-- everything in the chains was thrown away by repeater.sh: put back what we know
local function resync()
    G.ret, G.nret = {}, 0
    local old = G.learned
    G.learned, G.nlearned = {}, 0
    local now = clock()
    if chain_active() then
        for ip, exp in pairs(old) do
            if exp > now and rule_add(M.rule_accept, ip) then G.learned[ip] = exp; G.nlearned = G.nlearned + 1 end
        end
        M.sync_sources()
    end
end

function M.read_mode()
    local f = io.open(P.mode, "r")
    local line = f and f:read("*l") or ""
    if f then f:close() end
    local mode, gen = line:match("^(%a+)%s*(%S*)")
    if mode ~= "off" and mode ~= "watch" and mode ~= "approve" then
        if line ~= "" then glog("bad guard.mode, using off") end
        mode, gen = "off", ""
    end
    local changed = (mode ~= G.mode) or (gen ~= G.gen)
    local was = G.mode
    G.mode, G.gen = mode, gen
    if changed then
        if mode == "approve" then resync()
        else G.ret, G.nret = {}, 0 end              -- repeater.sh removed the chains with this change
        G.dirty = true
        if was ~= mode then glog("mode " .. was .. " -> " .. mode) end
    end
end

function M.do_command(line)
    local act, name = line:match("^(%S+) (%S+)$")
    if not act or not valid_name(name) then return false end
    if act == "allow-session" or act == "allow-always" then
        file_remove(P.deny, name); file_remove(P.deny_s, name)
        file_append(act == "allow-always" and P.allow or P.allow_s, name)
    elseif act == "deny-session" or act == "deny-always" then
        file_remove(P.allow, name); file_remove(P.allow_s, name)
        file_append(act == "deny-always" and P.deny or P.deny_s, name)
    elseif act == "unallow" then
        file_remove(P.allow, name); file_remove(P.allow_s, name)
    elseif act == "undeny" then
        file_remove(P.deny, name); file_remove(P.deny_s, name)
    else
        return false
    end
    M.reload_lists()
    G.dirty = true
    return true
end

-- the command file is renamed first, so a line appended meanwhile starts a fresh file
function M.read_commands()
    local work = P.cmd .. ".work"
    if not os.rename(P.cmd, work) then return 0 end
    local n = 0
    local f = io.open(work, "r")
    if f then
        for line in f:lines() do
            n = n + 1
            if n > 200 then break end
            if #line < 300 then M.do_command(line) end
        end
        f:close()
    end
    os.remove(work)
    return n
end

local function write_file(path, text)
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return end
    f:write(text); f:close()
    os.rename(tmp, path)
end

function M.write_state()
    local list = {}
    for name, e in pairs(G.names) do
        if not allowed(name) and not denied(name) then list[#list + 1] = { name = name, e = e } end
    end
    table.sort(list, function(a, b) return a.e.last > b.e.last end)
    local out = {}
    for i = 1, math.min(#list, MAX_SHOW) do
        local e = list[i].e
        out[#out + 1] = string.format("%s\t%d\t%d\t%d\t%s\t%s\n", list[i].name, e.n, e.first, e.last, e.ip or "", e.mac or "")
    end
    write_file(P.pending, table.concat(out))
    write_file(P.info, string.format("mode=%s\nasked=%d\nguard_blocked=%d\nlearned=%d\nsources=%d\nerrors=%d\nnames=%d\nt=%d\n",
        G.mode, G.asked, G.gblocked, G.nlearned, G.nret, G.errors, G.nnames, clock()))
    G.dirty = false
end

-- called from the main loop at least once a second; every part has its own rate limit
function M.poll()
    if not GUARD_ON then return end
    local now = clock()
    local t = G.t
    local ok, err = pcall(function()
        if now - (t.cmd or -100) >= 1 then
            t.cmd = now
            M.read_mode()
            M.reload_lists()
            M.read_commands()
        end
        if G.mode == "approve" and now - (t.src or -100) >= 2 then t.src = now; M.sync_sources() end
        t.sweep = t.sweep or now
        if G.mode == "approve" and now - t.sweep >= 60 then t.sweep = now; M.sweep() end
        if (G.dirty and now - (t.out or -100) >= 1) or now - (t.out or -100) >= 10 then
            t.out = now
            M.write_state()
        end
    end)
    if not ok then G.errors = G.errors + 1; glog("poll failed: " .. tostring(err)) end
end

-- remove the files this process owns (repeater.sh also removes them on stop)
function M.cleanup_state()
    if not GUARD_ON then return end
    os.remove(P.pending); os.remove(P.info)
end

M.parse_question, M.blocked_reply, M.in_set, M.is_blocked = parse_question, blocked_reply, in_set, is_blocked

----------------------------------------------------------------------------------------------
-- server
----------------------------------------------------------------------------------------------
function M.main()
    local server = assert(socket.udp())
    assert(server:setsockname(BIND, 53))
    server:settimeout(0)

    local pending = {}  -- sock -> { ip, port, deadline, learn }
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
    M.poll()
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
                        else
                            local act = M.decide(name, ip)
                            if act == "block" then
                                server:sendto(blocked_reply(pkt, qtype, qend, 5), ip, port)
                            elseif npending < MAX_PENDING then
                                local u = socket.udp()
                                u:settimeout(0)
                                if u:setpeername(get_upstream(), 53) and u:send(pkt) then
                                    pending[u] = { ip = ip, port = port, deadline = os.time() + TIMEOUT, learn = (act == "learn") }
                                    npending = npending + 1
                                else
                                    u:close()
                                end
                            end
                        end
                    end
                    pkt, ip, port = server:receivefrom()
                end
            elseif pending[s] then
                local reply = s:receive()
                if reply then
                    if pending[s].learn then M.learn_reply(reply) end   -- the rule is in place before the client hears the answer
                    server:sendto(reply, pending[s].ip, pending[s].port)
                end
                drop(s)
            end
        end
        local now = os.time()
        for s, p in pairs(pending) do
            if p.deadline < now then drop(s) end
        end
        write_stats(false)
        M.poll()
    end
end

if rawget(_G, "DNS_TEST") then return M end
M.main()
