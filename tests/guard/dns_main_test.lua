-- Runs the real main loop of web/dns.lua against a scripted fake `socket`, with the fake iptables.
package.path = (arg[0]:match("^(.*)/[^/]*$") or ".") .. "/?.lua;" .. package.path
local L = require("lib")
local TMP, FIPT, IPT = assert(os.getenv("TMP")), assert(os.getenv("FAKE_IPT_DIR")), assert(os.getenv("FAKE_IPT"))
local EXT, RUN = TMP .. "/ext", TMP .. "/run"
local function ipt(a) assert(L.sh(IPT .. " " .. a .. " >/dev/null 2>&1"), a) end

local function scenario(args, queries, responder)
    local queue, sent, ups, socks, iter = {}, {}, {}, {}, 0
    for _, q in ipairs(queries) do queue[#queue + 1] = q end
    local stub = {}
    function stub.udp()
        local o = { sent = {} }
        socks[#socks + 1] = o
        function o:setsockname() return 1 end
        function o:settimeout() end
        function o:receivefrom() local q = table.remove(queue, 1); if q then return q[1], q[2], q[3] end; return nil end
        function o:sendto(pkt, ip, port)
            local has = L.sh(IPT .. " -S REPGUARDG 2>/dev/null | grep -q -- '-d 93.184.216.34 '")   -- is the rule there at this moment?
            sent[#sent + 1] = { pkt = pkt, ip = ip, port = port, rule_present = has }
            return 1
        end
        function o:setpeername() return 1 end
        function o:send(pkt) self.sent[#self.sent + 1] = pkt; self.reply = responder(pkt); ups[#ups + 1] = self; return 1 end
        function o:receive() return self.reply end
        function o:close() self.closed = true end
        return o
    end
    function stub.select()
        iter = iter + 1
        if iter == 1 then return { socks[1] } end
        if iter == 2 then local r = {}; for _, u in ipairs(ups) do r[#r + 1] = u end; return r end
        error("stop-test-loop")
    end
    local M = L.load_dns(args, stub)
    local ok, err = pcall(M.main)
    L.check(not ok and tostring(err):find("stop-test-loop", 1, true), "main loop ran until the stub stopped it", err)
    return sent, ups, M
end

local qn = L.qname("allowed.example.com")
local function a_reply(pkt, ip)
    local id = pkt:sub(1, 2)
    local q = pkt:sub(13)
    return id .. L.u16(0x8180) .. L.u16(1) .. L.u16(1) .. L.u16(0) .. L.u16(0) .. q .. L.rr("\192\12", 1, 60, ip)
end
local function responder(pkt)
    local n = (require and nil)
    local name = ""
    local pos, labels = 13, {}
    while pkt:byte(pos) ~= 0 do local l = pkt:byte(pos); labels[#labels + 1] = pkt:sub(pos + 1, pos + l); pos = pos + l + 1 end
    name = table.concat(labels, ".")
    if name == "phone.example.net" then return a_reply(pkt, L.ip4(93, 184, 216, 99)) end
    return a_reply(pkt, L.ip4(93, 184, 216, 34))
end

local function setup()
    L.sh("rm -rf " .. TMP .. " " .. FIPT .. "; mkdir -p " .. EXT .. " " .. RUN .. " " .. FIPT)
    ipt("-N REPGUARDG"); ipt("-A REPGUARDG -p tcp --dport 53 -j DROP"); ipt("-A REPGUARDG -p tcp --dport 853 -j DROP"); ipt("-A REPGUARDG -j DROP")
    ipt("-N REPGUARD"); ipt("-A REPGUARD -j REPGUARDG")
    L.write(EXT .. "/guarded.txt", "aa:bb:cc:00:00:01\n"); L.write(EXT .. "/allow.txt", "example.com\n")
    L.write(RUN .. "/guard.mode", "approve g1\n")
    L.write(TMP .. "/arp", "IP address HW type Flags HW address Mask Device\n192.168.49.10 0x1 0x2 aa:bb:cc:00:00:01 * wlan9\n192.168.49.11 0x1 0x2 aa:bb:cc:00:00:02 * wlan9\n")
    L.write(TMP .. "/ads.txt", "ads.example.net\n"); L.write(TMP .. "/flag", "")
end

setup()
local K, P = "192.168.49.10", "192.168.49.11"
local two = L.u16(7) .. L.u16(0x100) .. L.u16(2) .. L.u16(0) .. L.u16(0) .. L.u16(0) .. L.qname("a.example.com") .. L.u16(1) .. L.u16(1) .. L.qname("b.com") .. L.u16(1) .. L.u16(1)
local queries = {
    { L.query("blocked.example.org", 1, 1), K, 5001 },
    { L.query("allowed.example.com", 1, 2), K, 5002 },
    { L.query("phone.example.net", 1, 3), P, 5003 },
    { L.query("ads.example.net", 1, 4), K, 5004 },
    { two, K, 5005 },
}
-- arp path is only reachable through M.cfg, so patch it in through a wrapper env: dns.lua reads cfg.arp lazily
local real_load = L.load_dns
L.load_dns = function(a, s) local M = real_load(a, s); M.cfg.arp = TMP .. "/arp"; return M end
local sent, ups, M = scenario({ "192.168.49.1", TMP .. "/ads.txt", TMP .. "/flag", TMP .. "/stats", EXT, RUN, "wlan9", IPT }, queries, responder)

local by = {}; for _, s in ipairs(sent) do by[s.port] = s end
L.check(by[5001] ~= nil, "unapproved name answered at once"); 
local an = by[5001] and M.parse_answers(by[5001].pkt) or {}
L.eq(an[1] and an[1].ip, "0.0.0.0", "unapproved name -> 0.0.0.0"); L.eq(an[1] and an[1].ttl, 5, "unapproved name -> TTL 5")
L.check(by[5002] and by[5002].rule_present, "allowed name: the iptables rule was in place BEFORE the client got the answer")
L.eq(by[5002] and M.parse_answers(by[5002].pkt)[1].ip, "93.184.216.34", "allowed name: real answer passed on")
local f = io.popen(IPT .. " -S REPGUARDG"); local chain = f:read("*a"); f:close()
L.check(chain:find("93.184.216.34", 1, true) ~= nil, "learned IP of the allowed name is in REPGUARDG")
L.check(chain:find("93.184.216.99", 1, true) == nil, "answers to the non-guarded phone are not learned")
L.eq(by[5004] and M.parse_answers(by[5004].pkt)[1].ttl, 60, "ad block keeps its TTL of 60 s"); L.eq(by[5004] and M.parse_answers(by[5004].pkt)[1].ip, "0.0.0.0", "ad block answers 0.0.0.0")
L.check(by[5005] == nil, "two-question packet gets no answer and is not forwarded")
local up_names = 0; for _, u in ipairs(ups) do up_names = up_names + #u.sent end
L.eq(up_names, 2, "only the allowed name and the phone's name went upstream")
os.execute("sleep 1.2"); M.poll()
local pend = L.read(RUN .. "/guard.pending") or ""
L.check(pend:find("blocked.example.org", 1, true) ~= nil, "pending file written by the loop")

-- old 4-argument call: no guard at all, same replies as before
setup(); ipt("-N REPGUARD_UNUSED")
L.sh("rm -f " .. RUN .. "/*")
sent, ups, M = scenario({ "192.168.49.1", TMP .. "/ads.txt", TMP .. "/flag", TMP .. "/stats" }, queries, responder)
by = {}; for _, s in ipairs(sent) do by[s.port] = s end
L.eq(by[5001] and M.parse_answers(by[5001].pkt)[1].ip, "93.184.216.34", "4 args: unapproved name is simply forwarded (real answer)")
up_names = 0; for _, u in ipairs(ups) do up_names = up_names + #u.sent end
L.eq(up_names, 3, "4 args: three names forwarded, ad name blocked")
L.eq(by[5004] and M.parse_answers(by[5004].pkt)[1].ttl, 60, "4 args: ad block TTL 60")
L.check(L.read(TMP .. "/stats") ~= nil, "4 args: stats file still written")
local ls = io.popen("ls " .. RUN); local files = ls:read("*a"); ls:close()
L.eq(files, "", "4 args: no guard file was created")
local f2 = io.popen(IPT .. " -S REPGUARDG"); local c2 = f2:read("*a"); f2:close()
L.check(c2:find("93.184", 1, true) == nil, "4 args: no iptables rule added")

L.done("dns_main_test")
