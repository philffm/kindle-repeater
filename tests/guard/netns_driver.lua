-- runs inside the "rep" namespace as root; drives dns.lua's iptables code against the real kernel
package.path = (arg[0]:match("^(.*)/[^/]*$") or ".") .. "/?.lua;" .. package.path
local L = require("lib")
local D = os.getenv("D")
local EXT, RUN = D .. "/us/extensions/repeater", D .. "/run"
local function sh(c) return L.sh(c) end
local function out(c) local p = io.popen(c .. " 2>&1"); local r = p:read("*a"); p:close(); return r end
local function snapshot() return out("iptables -S") .. "--nat--\n" .. out("iptables -t nat -S") end
local function reach(ns, ip, port)
    return sh(string.format("ip netns exec %s python3 -c \"import urllib.request,sys\ntry:\n  sys.exit(0 if urllib.request.urlopen('http://%s:%d/ok',timeout=1.2).read()==b'ok\\\\n' else 1)\nexcept Exception:\n  sys.exit(1)\" >/dev/null 2>&1", ns, ip, port))
end
local function fn(name) return sh(string.format("sh -c '. %s >/dev/null; %s' >/dev/null 2>&1", os.getenv("SH_COPY"), name)) end

for _, ns in ipairs({ "cli", "pho" }) do sh("ip netns exec " .. ns .. " ping -c1 -W1 192.168.49.1 >/dev/null 2>&1") end
L.check(reach("cli", "198.51.100.10", 8080) and reach("pho", "198.51.100.10", 8080), "before the guard both clients reach the internet through the repeater (lab works)")
local before = snapshot()

L.check(fn("echo running > $RUN/state; guard_chain_up"), "guard_chain_up (repeater.sh) ran")
L.check(out("iptables -S FORWARD"):find("-A FORWARD -i br0 -o u0 -j REPGUARD", 1, true) ~= nil, "jump installed")
local M = L.load_dns({ "192.168.49.1", nil, nil, nil, EXT, RUN, "br0", "iptables" })
local T = 5000000; M.set_clock(function() return T end)
L.write(RUN .. "/guard.mode", "approve g1\n")
M.reload_lists(); M.read_mode()
L.eq(M.G.mode, "approve", "dns.lua sees approve")
L.check(M.G.nret == 1, "one RETURN source (the phone), got " .. tostring(M.G.nret))
L.check(out("iptables -S REPGUARD"):find("-s 192.168.49.11/32 -j RETURN", 1, true) ~= nil, "phone has its RETURN rule (real iptables syntax)")

L.check(reach("pho", "198.51.100.10", 8080), "phone (not guarded) still reaches the internet")
L.check(reach("pho", "203.0.113.5", 8080), "phone reaches any address")
L.check(not reach("cli", "198.51.100.10", 8080), "guarded client: no learned IP yet -> dropped")
L.check(not reach("cli", "203.0.113.5", 8080), "guarded client: other IP dropped")

L.check(M.learn_ip("198.51.100.10", 600), "learn 198.51.100.10")
L.check(reach("cli", "198.51.100.10", 8080), "guarded client reaches the learned IP")
L.check(not reach("cli", "198.51.100.11", 8080), "guarded client cannot reach an IP that was not learned")
L.check(not reach("cli", "203.0.113.5", 8080), "guarded client cannot reach another unlearned IP")
L.check(not reach("cli", "198.51.100.10", 853), "learned IP, but tcp 853 (DNS over TLS) is dropped")
L.check(reach("pho", "198.51.100.10", 853), "phone: tcp 853 untouched")
L.eq(select(2, out("iptables -S REPGUARDG"):gsub("-j ACCEPT", "")), 1, "one ACCEPT rule in the chain")

T = T + 599; M.sweep(); L.check(reach("cli", "198.51.100.10", 8080), "before the TTL is up the IP is still allowed")
T = T + 2; M.sweep()
L.check(not reach("cli", "198.51.100.10", 8080), "after the sweep the expired IP is dropped again")
L.eq(select(2, out("iptables -S REPGUARDG"):gsub("-j ACCEPT", "")), 0, "no ACCEPT left after expiry")
L.check(reach("pho", "198.51.100.10", 8080), "phone unaffected by the sweep")

-- the full path with a DNS reply: learn from packet bytes
local q = L.qname("cdn.example.com")
local rep = L.reply_header(9, 2) .. q .. L.u16(1) .. L.u16(1) .. L.rr("\192\12", 1, 120, L.ip4(198, 51, 100, 11)) .. L.rr("\192\12", 1, 120, L.ip4(10, 1, 2, 3))
M.learn_reply(rep)
L.check(reach("cli", "198.51.100.11", 8080), "learn_reply: IP from a DNS answer is reachable")
L.check(not M.G.learned["10.1.2.3"], "private address in the answer is not learned")

-- a new device joins (not guarded): after the next source sync it can pass
sh("ip netns exec cli ping -c1 -W1 192.168.49.1 >/dev/null 2>&1")
T = T + 3; M.sync_sources(); L.eq(M.G.nret, 1, "source sync is stable")
-- the phone becomes guarded
L.write(EXT .. "/guarded.txt", L.read(EXT .. "/guarded.txt") .. out("ip -n pho -o link show p0"):match("link/ether ([0-9a-f:]+)") .. "\n")
M.reload_lists(); M.sync_sources()
L.check(not reach("pho", "203.0.113.5", 8080), "phone marked as guarded: now blocked from unlearned IPs")
L.check(reach("pho", "198.51.100.11", 8080), "... but reaches learned ones")

-- switching to watch (repeater.sh guard watch): chains removed, everything flows again
L.write(RUN .. "/guard.mode", "watch g2\n"); M.read_mode()
L.check(fn("guard_chain_down"), "guard_chain_down")
L.check(reach("cli", "203.0.113.5", 8080), "watch mode: guarded client is not blocked at the IP layer")
-- back to approve: new generation, chain rebuilt, learned IPs re-added
L.check(fn("guard_chain_up"), "guard_chain_up again")
L.write(RUN .. "/guard.mode", "approve g3\n"); M.read_mode()
L.check(reach("cli", "198.51.100.11", 8080), "after re-entering approve the learned IP works again (resync)")
L.check(not reach("cli", "203.0.113.5", 8080), "and the rest is blocked again")

-- cleanup
L.write(RUN .. "/guard.mode", "off g4\n"); M.read_mode()
L.check(fn("guard_chain_down"), "final guard_chain_down")
local after = snapshot()
L.check(after == before, "iptables -S and iptables -t nat -S are exactly as before the guard")
if after ~= before then print("--- before\n" .. before .. "--- after\n" .. after) end
L.check(not out("iptables -S"):find("REPGUARD", 1, true), "no REPGUARD anywhere")
L.check(reach("cli", "203.0.113.5", 8080), "everything flows after cleanup")
L.done("netns_driver")
