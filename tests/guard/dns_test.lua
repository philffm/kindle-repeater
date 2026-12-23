-- Logic tests for web/dns.lua. Run: DNS_LUA=... TMP=... FAKE_IPT=... FAKE_IPT_DIR=... lua5.1 dns_test.lua
package.path = (arg[0]:match("^(.*)/[^/]*$") or ".") .. "/?.lua;" .. package.path
local L = require("lib")
local TMP = assert(os.getenv("TMP"))
local EXT, RUN = TMP .. "/ext", TMP .. "/run"
local FIPT = assert(os.getenv("FAKE_IPT_DIR"))
L.sh("rm -rf " .. TMP .. " " .. FIPT .. "; mkdir -p " .. EXT .. " " .. RUN .. " " .. FIPT)

------------------------------------------------------------------ pure packet functions
local M = L.load_dns({ "192.168.49.1" })
local pq, br = M.parse_question, M.blocked_reply

local q = L.query("Example.COM", 1)
local n, t, e = pq(q)
L.eq(n, "example.com", "A query: name lower-cased"); L.eq(t, 1, "A query: qtype"); L.eq(e, #q + 1, "A query: end offset")
n, t = pq(L.query("ipv6.example.com", 28)); L.eq(n, "ipv6.example.com", "AAAA name"); L.eq(t, 28, "AAAA qtype")
for cut = 0, #q - 1 do L.noerr(function() pq(q:sub(1, cut)) end, "truncated query len " .. cut .. " does not raise") end
L.check(pq(q:sub(1, #q - 1)) == nil, "query cut inside qtype is rejected")
local long63 = string.rep("a", 63) .. "." .. string.rep("b", 63) .. ".com"
n = pq(L.query(long63, 1)); L.eq(n, long63, "name with 63-byte labels")
local bad64 = L.u16(1) .. L.u16(0x100) .. L.u16(1) .. L.u16(0) .. L.u16(0) .. L.u16(0) .. string.char(64) .. string.rep("a", 64) .. "\0" .. L.u16(1) .. L.u16(1)
L.check(pq(bad64) == nil, "64-byte label (pointer range) rejected")
local huge = L.query(string.rep(string.rep("a", 63) .. ".", 60) .. "com", 1)   -- ~3.8 KB, 61 labels
L.noerr(function() pq(huge) end, "oversized packet does not raise")
local two = L.u16(7) .. L.u16(0x100) .. L.u16(2) .. L.u16(0) .. L.u16(0) .. L.u16(0) .. L.qname("a.com") .. L.u16(1) .. L.u16(1) .. L.qname("b.com") .. L.u16(1) .. L.u16(1)
L.check(pq(two) == nil, "query with two questions is dropped")
L.check(pq(L.reply_header(1, 0) .. L.qname("a.com") .. L.u16(1) .. L.u16(1)) == nil, "a response is not a query")

-- blocked_reply: default TTL byte-identical to the original implementation, 5 s for the guard
local function orig_blocked_reply(pkt, qtype, qend)
    local rd = pkt:byte(3) % 2
    local answers = (qtype == 1 or qtype == 28) and 1 or 0
    local out = { pkt:sub(1, 2), string.char(0x80 + rd, 0x80), "\0\1", "\0" .. string.char(answers), "\0\0\0\0", pkt:sub(13, qend - 1) }
    if answers == 1 then
        local rdlen = (qtype == 1) and 4 or 16
        out[#out + 1] = "\192\12" .. string.char(0, qtype) .. "\0\1" .. "\0\0\0\60" .. "\0" .. string.char(rdlen) .. string.rep("\0", rdlen)
    end
    return table.concat(out)
end
for _, qt in ipairs({ 1, 28, 15, 65 }) do
    local pk = L.query("x.example.com", qt); local _, qtt, qe = pq(pk)
    L.check(br(pk, qtt, qe) == orig_blocked_reply(pk, qtt, qe), "blocked_reply default identical to original, qtype " .. qt)
end
do
    local pk = L.query("x.example.com", 1); local _, qtt, qe = pq(pk)
    local r5 = br(pk, qtt, qe, 5)
    local an = M.parse_answers(r5)
    L.eq(#an, 1, "blocked reply has one answer"); L.eq(an[1].ip, "0.0.0.0", "blocked answer is 0.0.0.0"); L.eq(an[1].ttl, 5, "parse_answers reads TTL 5")
end

-- name matching
local set = { ["example.com"] = true }
L.check(M.in_set(set, "example.com"), "exact match"); L.check(M.in_set(set, "a.b.example.com"), "subdomain match")
L.check(not M.in_set(set, "badexample.com"), "no match on a longer last label"); L.check(not M.in_set(set, "com"), "parent not matched")
for name, want in pairs({ ["a.com"] = true, ["a-b_c.example.co"] = true, ["localhost"] = false, ["A.com"] = false, ["a b.com"] = false,
    ["a.com;rm"] = false, ["a..com"] = false, [".a.com"] = false, ["a.com."] = false, ["../x.com"] = false, ["a.com\n"] = false,
    ["$(id).com"] = false, ["`id`.com"] = false, [string.rep("a", 64) .. ".com"] = false, [string.rep("a", 63) .. ".com"] = true }) do
    L.eq(M.valid_name(name), want, "valid_name(" .. name:gsub("%c", "?") .. ")")
end
L.check(not M.valid_name(string.rep("a.", 127) .. "co"), "valid_name rejects > 253 chars")
for ip, want in pairs({ ["8.8.8.8"] = true, ["1.2.3.4"] = true, ["10.0.0.1"] = false, ["127.0.0.1"] = false, ["192.168.1.1"] = false,
    ["172.16.0.1"] = false, ["172.32.0.1"] = true, ["169.254.1.1"] = false, ["224.0.0.1"] = false, ["0.0.0.0"] = false, ["999.1.1.1"] = false,
    ["1.2.3.4;ls"] = false, ["1.2.3"] = false, ["a.b.c.d"] = false }) do
    L.eq(M.public_ip(ip), want, "public_ip(" .. ip .. ")")
end

-- answer parsing: CNAME chain + compression pointers
local qn = L.qname("www.example.com")
local hdr = L.reply_header(0x1234, 4)
local question = qn .. L.u16(1) .. L.u16(1)
local a1_off = 12 + #question                                  -- first answer starts here (0-based)
local cname_rdata = L.qname("edge.cdn.example.net")
local ans1 = L.rr("\192\12", 5, 120, cname_rdata)              -- www.example.com CNAME edge.cdn...
local rdata_off = a1_off + 2 + 2 + 2 + 4 + 2                   -- where the CNAME rdata starts
local ptr_to_cname = string.char(192 + math.floor(rdata_off / 256), rdata_off % 256)
local ans2 = L.rr(ptr_to_cname, 1, 60, L.ip4(93, 184, 216, 34))
local ans3 = L.rr(ptr_to_cname, 1, 7200, L.ip4(93, 184, 216, 35))
local ans4 = L.rr(ptr_to_cname, 28, 60, string.rep("\32", 16))
local rep = hdr .. question .. ans1 .. ans2 .. ans3 .. ans4
local an = M.parse_answers(rep)
L.eq(#an, 3, "CNAME chain: 2 A + 1 AAAA found (CNAME skipped)")
L.eq(an[1].ip, "93.184.216.34", "A #1"); L.eq(an[1].ttl, 60, "TTL #1"); L.eq(an[2].ip, "93.184.216.35", "A #2"); L.eq(an[2].ttl, 7200, "TTL #2")
L.eq(an[3].type, 28, "AAAA seen as type 28"); L.check(an[3].ip == nil, "AAAA has no ip")
for cut = 0, #rep - 1 do
    local ok, got = pcall(M.parse_answers, rep:sub(1, cut))
    L.check(ok, "truncated reply len " .. cut .. " does not raise", got)
    if ok then L.check(#got <= 3, "truncated reply never invents answers (len " .. cut .. ")") end
end
-- forward pointer / self pointer / bad length / error code / not a response / huge TTL
local fwd = hdr .. question .. L.rr("\192\250", 1, 60, L.ip4(1, 2, 3, 4))
L.eq(#M.parse_answers(fwd), 0, "forward compression pointer rejected")
local selfp = hdr .. question .. L.rr(string.char(192, a1_off), 1, 60, L.ip4(1, 2, 3, 4))
L.eq(#M.parse_answers(selfp), 0, "self-pointing compression pointer rejected")
local badlen = hdr .. question .. ans1:sub(1, -2) .. "\0" .. ans2   -- wrong rdlen on CNAME makes the next RR misaligned
L.noerr(function() M.parse_answers(badlen) end, "misaligned reply does not raise")
L.eq(#M.parse_answers(rep:sub(1, 2) .. L.u16(0x8183) .. rep:sub(5)), 0, "rcode 3 (NXDOMAIN) gives no answers")
L.eq(#M.parse_answers(rep:sub(1, 2) .. L.u16(0x0100) .. rep:sub(5)), 0, "a query packet gives no answers")
L.eq(M.parse_answers(L.reply_header(1, 1) .. question .. L.rr("\192\12", 1, 4294967295, L.ip4(8, 8, 8, 8)))[1].ttl, 4294967295, "TTL 2^32-1 parses")
L.eq(#M.parse_answers(string.rep("\255", 5000)), 0, "oversized packet ignored")
L.eq(#M.parse_answers(L.reply_header(1, 65535) .. question), 0, "claimed 65535 answers with none present")
L.eq(#M.parse_answers(L.u16(1) .. L.u16(0x8180) .. L.u16(9) .. L.u16(0) .. L.u16(0) .. L.u16(0)), 0, "9 questions refused")
L.eq(#M.parse_answers(nil), 0, "nil packet")

------------------------------------------------------------------ guard decisions
local IPT = os.getenv("FAKE_IPT")
local function ipt(a) assert(L.sh(IPT .. " " .. a .. " >/dev/null 2>&1"), a) end
local function mkchains()
    L.sh("rm -rf " .. FIPT .. "/*")
    ipt("-N REPGUARDG"); ipt("-A REPGUARDG -p tcp --dport 53 -j DROP"); ipt("-A REPGUARDG -p tcp --dport 853 -j DROP"); ipt("-A REPGUARDG -j DROP")
    ipt("-N REPGUARD"); ipt("-A REPGUARD -j REPGUARDG"); ipt("-I FORWARD 1 -i p2p-p2p0-0 -o wlan0 -j REPGUARD")
end
local function rules(chain) local o = {}; local p = io.popen(IPT .. " -S " .. chain); for l in p:lines() do o[#o + 1] = l end; p:close(); return o end
local function calls() return L.lines(FIPT .. "/calls.log") end
local ARP = TMP .. "/arp"
local function arp(entries)
    local o = { "IP address       HW type     Flags       HW address            Mask     Device" }
    for _, x in ipairs(entries) do o[#o + 1] = string.format("%-15s  0x1         %s         %s     *        %s", x[1], x[3] or "0x2", x[2], x[4] or "p2p-p2p0-0") end
    L.write(ARP, table.concat(o, "\n") .. "\n")
end
local KINDLE, PHONE, GUEST = "192.168.49.10", "192.168.49.11", "192.168.49.12"
local KMAC, PMAC = "aa:bb:cc:00:00:01", "aa:bb:cc:00:00:02"
local now = 1000000
local function fresh(mode)
    mkchains()
    L.sh("rm -f " .. RUN .. "/* " .. EXT .. "/*")
    L.write(EXT .. "/guarded.txt", "# the new kindle\n" .. KMAC:upper() .. "\n")
    arp({ { KINDLE, KMAC }, { PHONE, PMAC } })
    L.write(RUN .. "/guard.mode", (mode or "approve") .. " g1\n")
    local m = L.load_dns({ "192.168.49.1", nil, nil, nil, EXT, RUN, "p2p-p2p0-0", IPT })
    m.cfg.arp = ARP; m.cfg.dumpleases = nil
    now = now + 1000
    m.set_clock(function() return now end)
    m.reload_lists(); m.read_mode()
    return m
end

local pend
local m = fresh("off")
L.eq(m.decide("a.example.com", KINDLE), "forward", "off: guarded device forwarded")
L.eq(m.G.nnames, 0, "off: nothing recorded")

m = fresh("watch")
L.eq(m.decide("a.example.com", KINDLE), "forward", "watch: guarded device forwarded")
L.eq(m.decide("a.example.com", KINDLE), "forward", "watch: again")
L.eq(m.decide("b.example.com", PHONE), "forward", "watch: phone forwarded")
L.eq(m.decide("c.example.com", GUEST), "forward", "watch: unknown MAC is NOT guarded")
L.eq(m.G.nnames, 1, "watch: only the guarded device's name is recorded")
L.eq(m.G.names["a.example.com"].n, 2, "watch: count 2"); L.eq(m.G.names["a.example.com"].ip, KINDLE, "watch: client ip kept")
L.eq(m.decide("a.example.com", "127.0.0.1"), "forward", "watch: local query not guarded")
L.eq(m.decide("not a name", KINDLE), "forward", "watch: odd name forwarded, not recorded"); L.eq(m.G.nnames, 1, "odd name not recorded")
L.eq(m.G.errors, 0, "watch: no errors")

m = fresh("approve")
L.eq(m.decide("a.example.com", KINDLE), "block", "approve: unknown name blocked")
L.eq(m.decide("b.example.com", PHONE), "forward", "approve: phone untouched")
L.eq(m.decide("c.example.com", GUEST), "block", "approve: unknown MAC fails closed")
L.eq(m.decide("c.example.com", "192.168.49.1"), "forward", "approve: the Kindle's own address is not a client")
L.eq(m.decide("c.example.com", "10.1.2.3"), "forward", "approve: outside the hotspot net not guarded")
L.eq(m.G.names["a.example.com"].n, 1, "approve: pending counted"); L.eq(m.G.names["c.example.com"].mac, nil, "approve: unknown MAC listed without mac")
m.write_state()
pend = L.read(RUN .. "/guard.pending")
L.check(pend:find("a.example.com\t1\t", 1, true) ~= nil and pend:find("c.example.com", 1, true) ~= nil, "pending file lists the blocked names")
L.check(pend:find(KINDLE, 1, true) ~= nil and pend:find(KMAC, 1, true) ~= nil, "pending line carries client ip and mac")
-- commands
L.check(m.do_command("allow-session example.com"), "allow-session accepted")
L.eq(m.decide("a.example.com", KINDLE), "learn", "approve: allowed (subdomain of example.com) -> learn")
L.eq(m.decide("badexample.com", KINDLE), "block", "approve: allow does not match longer name")
L.eq(L.read(RUN .. "/allow.session"), "example.com\n", "allow.session file")
L.check(m.do_command("deny-always a.example.com"), "deny-always accepted")
L.eq(m.decide("a.example.com", KINDLE), "block", "deny beats allow")
L.eq(m.decide("x.a.example.com", KINDLE), "block", "deny covers subdomains")
L.eq(m.decide("b.example.com", KINDLE), "learn", "other names under the allowed domain still allowed")
L.eq(L.read(EXT .. "/deny.txt"), "a.example.com\n", "deny.txt written")
m.write_state()
pend = L.read(RUN .. "/guard.pending")
L.check(not pend:find("a.example.com", 1, true), "denied name leaves the pending list"); L.check(not pend:find("c.example.com", 1, true), "allowed parent removes names from the pending list")
L.check(m.do_command("allow-always a.example.com"), "allow-always on a denied name")
L.eq(L.read(EXT .. "/deny.txt"), "", "latest decision wins: exact name leaves deny.txt")
L.eq(m.decide("a.example.com", KINDLE), "learn", "now allowed"); L.check((L.read(EXT .. "/allow.txt") or ""):find("a.example.com", 1, true) ~= nil, "allow.txt written")
L.check(m.do_command("unallow a.example.com"), "unallow"); L.check(m.do_command("deny-session evil.net"), "deny-session")
L.eq(m.decide("evil.net", KINDLE), "block", "deny.session blocks"); L.check(m.do_command("undeny evil.net"), "undeny")
L.eq(L.read(RUN .. "/deny.session"), "", "deny.session emptied")
for _, bad in ipairs({ "allow-always a.com;rm -rf /", "allow-always ../../etc/passwd", "allow-always $(id).com", "allow-always `id`.com", "allow-always a.com\\n",
    "allow-always", "allow-always  a.com", "launch a.com", "allow-always localhost", "allow-always A.COM", "allow-session a.com b.com", string.rep("x", 400) }) do
    L.check(not m.do_command(bad), "do_command refuses: " .. bad:sub(1, 40):gsub("%c", "?"))
end
L.eq(L.read(EXT .. "/allow.txt"), "", "refused commands changed nothing")

-- guard-file errors: broken files fall back
L.write(EXT .. "/allow.txt", "\0\1\2binary garbage\n" .. string.rep("x", 5000) .. "\n# comment\nok.example.org # note\n")
L.noerr(function() m.reload_lists() end, "garbage allow.txt does not raise")
L.eq(m.decide("ok.example.org", KINDLE), "learn", "valid line next to garbage still works")
L.write(RUN .. "/guard.mode", "banana\n"); m.read_mode(); L.eq(m.G.mode, "off", "bad guard.mode -> off")
os.remove(RUN .. "/guard.mode"); m.read_mode(); L.eq(m.G.mode, "off", "missing guard.mode -> off")
m = fresh("approve")
os.remove(ARP); L.eq(m.decide("a.example.com", KINDLE), "block", "no ARP file in approve: fail closed")
m.cfg.arp = "/nonexistent/arp"
L.noerr(function() m.decide("a.example.com", KINDLE) end, "missing arp file does not raise")
-- an error inside the decision falls back to forwarding
m = fresh("approve"); m.cfg.arp = {}   -- io.open(table) raises inside the decision
L.eq(m.decide("a.example.com", KINDLE), "forward", "error in decision -> forward (old behaviour)"); L.check(m.G.errors >= 1, "error counted")

-- lease fallback
m = fresh("approve")
L.write(TMP .. "/fakedump", "#!/bin/sh\necho 'Mac Address       IP Address      Host Name           Expires in'\necho 'AA:BB:CC:00:00:09 192.168.49.30   host 01:00:00'\n")
L.sh("chmod +x " .. TMP .. "/fakedump"); m.cfg.dumpleases = TMP .. "/fakedump"
L.eq(m.mac_of("192.168.49.30"), "aa:bb:cc:00:00:09", "MAC from dumpleases when ARP has no entry")
L.eq(m.mac_of("192.168.49.99"), nil, "unknown ip -> nil")
-- ARP: incomplete entries and other interfaces are ignored
arp({ { "192.168.49.40", "00:00:00:00:00:00", "0x0" }, { "192.168.49.41", PMAC, "0x2", "wlan0" }, { "192.168.49.42", "aa:bb:cc:00:00:07" } })
m = fresh("approve"); arp({ { "192.168.49.40", "00:00:00:00:00:00", "0x0" }, { "192.168.49.41", PMAC, "0x2", "wlan0" }, { "192.168.49.42", "aa:bb:cc:00:00:07" } })
now = now + 10
L.eq(m.mac_of("192.168.49.40"), nil, "incomplete ARP entry ignored"); L.eq(m.mac_of("192.168.49.41"), nil, "ARP entry of another interface ignored"); L.eq(m.mac_of("192.168.49.42"), "aa:bb:cc:00:00:07", "good ARP entry")
-- MAC cache: a changed table is seen only after 3 s
arp({ { KINDLE, KMAC }, { PHONE, PMAC } }); m = fresh("approve"); L.eq(m.mac_of(PHONE), PMAC, "mac cached")
arp({ { PHONE, KMAC } }); L.eq(m.mac_of(PHONE), PMAC, "cache holds for 3 s"); now = now + 4; L.eq(m.mac_of(PHONE), KMAC, "cache refreshed after 3 s")

------------------------------------------------------------------ names table caps and state files
m = fresh("watch")
for i = 1, 500 do now = now + 1; m.decide("n" .. i .. ".example.com", KINDLE) end
L.eq(m.G.nnames, 300, "names capped at 300"); L.check(m.G.names["n500.example.com"] ~= nil and m.G.names["n1.example.com"] == nil, "oldest dropped first")
m.write_state()
L.eq(#L.lines(RUN .. "/guard.pending"), 100, "pending file shows at most 100 names")
L.check(#L.read(RUN .. "/guard.pending") < 20000, "pending file is small", #L.read(RUN .. "/guard.pending"))
L.check(L.read(RUN .. "/guard.info"):find("names=300", 1, true) ~= nil, "info file has counts")

------------------------------------------------------------------ iptables
local function learned_rules() local o = {}; for _, r in ipairs(rules("REPGUARDG")) do local ip = r:match("%-d (%S+) %-j ACCEPT"); if ip then o[#o + 1] = ip end end; return o end
m = fresh("approve")
L.check(m.learn_ip("93.184.216.34", 60), "learn a public IP")
local rg = rules("REPGUARDG")
L.eq(rg[3], "-A REPGUARDG -d 93.184.216.34 -j ACCEPT", "ACCEPT sits behind the two fixed rules"); L.eq(rg[#rg], "-A REPGUARDG -j DROP", "DROP stays last")
local ncalls = #calls()
L.check(m.learn_ip("93.184.216.34", 60), "learn again"); L.eq(#calls(), ncalls, "known IP: no iptables call at all")
L.eq(#learned_rules(), 1, "a rule is not added twice")
-- TTL clamp: min 300, max 3600
L.eq(m.G.learned["93.184.216.34"], now + 300, "TTL 60 raised to 300 s")
m.learn_ip("93.184.216.40", 999999); L.eq(m.G.learned["93.184.216.40"], now + 3600, "TTL clamp max 3600 s")
m.learn_ip("93.184.216.41", 1000); L.eq(m.G.learned["93.184.216.41"], now + 1000, "TTL in range kept")
m.learn_ip("93.184.216.41", 2000); L.eq(m.G.learned["93.184.216.41"], now + 2000, "learning again extends the time")
-- refused addresses: no iptables call
ncalls = #calls()
for _, bad in ipairs({ "10.1.1.1", "192.168.1.1", "127.0.0.1", "0.0.0.0", "224.0.0.9", "1.2.3.4; reboot", "$(id)", "1.2.3.4 -j ACCEPT", "999.1.1.1", "", "1.2.3.4\n" }) do
    L.check(not m.learn_ip(bad, 600), "learn_ip refuses " .. bad:gsub("%c", "?"))
end
L.eq(#calls(), ncalls, "refused addresses cause no iptables call")
-- from a real reply: AAAA is not added, A are, private A is not
local rep2 = L.reply_header(1, 4) .. question .. ans1 .. ans2 .. ans4 .. L.rr(ptr_to_cname, 1, 600, L.ip4(10, 9, 9, 9))
m.learn_reply(rep2)
L.check(m.G.learned["93.184.216.34"] ~= nil and not m.G.learned["10.9.9.9"], "learn_reply: public A learned, private A and AAAA not")
L.noerr(function() m.learn_reply("garbage") end, "learn_reply on garbage")
-- sweep: expiry
now = now + 301
m.sweep()
L.check(m.G.learned["93.184.216.34"] == nil and m.G.learned["93.184.216.40"] ~= nil, "sweep removes only expired IPs")
rg = rules("REPGUARDG"); local f34 = false; for _, r in ipairs(rg) do if r:find("93.184.216.34", 1, true) then f34 = true end end
L.check(not f34, "expired ACCEPT is gone from the chain")
now = now + 4000; m.sweep()
L.eq(#learned_rules(), 0, "after all expiries no ACCEPT is left"); L.eq(#rules("REPGUARDG"), 3, "chain back to its three fixed rules")
-- cap 512
for i = 0, 515 do m.learn_ip(string.format("45.%d.%d.7", math.floor(i / 250), i % 250), 300 + i) end
L.eq(m.G.nlearned, 512, "cap of 512 learned IPs"); L.eq(#learned_rules(), 512, "512 ACCEPT rules in the chain")
L.check(m.G.learned["45.2.15.7"] ~= nil, "newest IP present"); L.check(m.G.learned["45.0.0.7"] == nil, "earliest-expiring IP evicted")
-- failure on demand
L.write(FIPT .. "/fail", "-I REPGUARDG")
local before = m.G.errors
L.check(not m.learn_ip("93.184.1.1", 600), "failing -I: not learned"); L.check(m.G.learned["93.184.1.1"] == nil, "failing -I: not tracked"); L.check(m.G.errors > before, "failing -I: error counted")
L.eq(m.decide("a.example.com", KINDLE), "block", "DNS guard keeps working while iptables fails")
os.remove(FIPT .. "/fail")
L.check(m.learn_ip("93.184.1.1", 600), "learned after iptables recovers")
-- nothing but REPGUARD rules touched
local others = 0
for _, c in ipairs(calls()) do if not c:find("REPGUARD", 1, true) then others = others + 1 end end
L.eq(others, 0, "every iptables call names REPGUARD or REPGUARDG")

-- mode leaves approve, chain flushed by repeater.sh, comes back: learned IPs are re-added
m = fresh("approve")
m.learn_ip("93.184.9.9", 3000); m.learn_ip("93.184.9.10", 3000)
L.write(RUN .. "/guard.mode", "off g2\n"); m.read_mode()
L.eq(m.learn_ip("93.184.9.11", 600), false, "not in approve: nothing learned")
mkchains(); L.write(RUN .. "/guard.mode", "approve g3\n"); m.read_mode()
L.eq(#learned_rules(), 2, "re-entering approve re-adds known IPs (new generation)")
now = now + 4000; L.write(RUN .. "/guard.mode", "approve g4\n"); mkchains(); m.read_mode()
L.eq(#learned_rules(), 0, "expired IPs are not re-added")

-- sources: RETURN for devices that are not guarded
m = fresh("approve")
m.sync_sources()
local rr_ = rules("REPGUARD")
L.eq(#rr_, 2, "REPGUARD: one RETURN + the jump to REPGUARDG"); L.eq(rr_[1], "-A REPGUARD -s " .. PHONE .. " -j RETURN", "phone gets RETURN, guarded Kindle does not")
L.eq(rr_[2], "-A REPGUARD -j REPGUARDG", "jump to REPGUARDG stays last")
n = #calls(); m.sync_sources(); L.eq(#calls(), n, "second sync with no change: no iptables call")
arp({ { KINDLE, KMAC }, { PHONE, PMAC }, { "192.168.49.50", "aa:bb:cc:00:00:55" }, { "172.20.0.5", "aa:bb:cc:00:00:56" } }); m.sync_sources()
L.eq(#rules("REPGUARD"), 3, "new non-guarded device added, address outside the hotspot net ignored")
arp({ { KINDLE, KMAC } }); m.sync_sources(); L.eq(#rules("REPGUARD"), 1, "devices that left are removed, only the jump remains")
-- a device becomes guarded: its RETURN goes away
arp({ { KINDLE, KMAC }, { PHONE, PMAC } }); m.sync_sources(); L.eq(#rules("REPGUARD"), 2, "phone back")
L.write(EXT .. "/guarded.txt", KMAC .. "\n" .. PMAC .. "\n"); m.reload_lists(); m.sync_sources()
L.eq(#rules("REPGUARD"), 1, "marking the phone as guarded removes its RETURN")

-- poll(): command file, rename, rate limits and output files
m = fresh("approve")
L.write(RUN .. "/guard.cmd", "allow-session foo.example.com\nbogus line\ndeny-always bar.example.com\n")
now = now + 5; m.poll()
L.check(not io.open(RUN .. "/guard.cmd"), "command file consumed"); L.check(not io.open(RUN .. "/guard.cmd.work"), "work file removed")
L.eq(m.decide("foo.example.com", KINDLE), "learn", "command from file took effect"); L.eq(m.decide("bar.example.com", KINDLE), "block", "deny from file took effect")
L.check(io.open(RUN .. "/guard.pending") ~= nil and io.open(RUN .. "/guard.info") ~= nil, "poll wrote the state files")
local a = io.open(RUN .. "/guard.cmd", "w"); a:write("allow-session later.example.com\n"); a:close()
m.poll(); L.check(io.open(RUN .. "/guard.cmd") ~= nil, "poll within the same second does not read again")
now = now + 1; m.poll(); L.eq(m.decide("later.example.com", KINDLE), "learn", "next second: read")
local big = {}; for i = 1, 400 do big[#big + 1] = "allow-session z" .. i .. ".example.com" end
L.write(RUN .. "/guard.cmd", table.concat(big, "\n") .. "\n"); now = now + 2; m.poll()
L.check(m.decide("z1.example.com", KINDLE) == "learn" and m.decide("z300.example.com", KINDLE) == "block", "at most 200 commands per read")

L.done("dns_test")
