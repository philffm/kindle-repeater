-- Tests the request handler of web/server.lua with fake requests (no sockets).
package.path = (arg[0]:match("^(.*)/[^/]*$") or ".") .. "/?.lua;" .. package.path
local L = require("lib")
local TMP = assert(os.getenv("TMP"))
local EXT, RUN, ARP = TMP .. "/ext", TMP .. "/run", TMP .. "/arp"
local spawned = {}
local function reset(mode)
    L.sh("rm -rf " .. TMP .. "; mkdir -p " .. EXT .. "/web " .. RUN)
    L.write(EXT .. "/web/index.html", "<html>index</html>")
    L.write(EXT .. "/guarded.txt", "# new kindle\nAA:BB:CC:00:00:01\n")
    L.write(RUN .. "/guard.mode", (mode or "approve") .. " g1\n")
    L.write(ARP, "IP address HW type Flags HW address Mask Device\n192.168.49.10 0x1 0x2 aa:bb:cc:00:00:01 * p2p0\n192.168.49.11 0x1 0x2 aa:bb:cc:00:00:02 * p2p0\n192.168.49.12 0x1 0x0 00:00:00:00:00:00 * p2p0\n")
    spawned = {}
end
package.loaded["socket"] = nil
package.preload["socket"] = function() return { gettime = os.time, bind = function() error("no") end } end
_G.SERVER_TEST = { EXT = EXT, RUN = RUN, ARP = ARP, spawn = function(a) spawned[#spawned + 1] = a end,
    status = function() return { state = "running", clients = { { mac = "aa:bb:cc:00:00:02", ip = "192.168.49.11" } } } end }
_G.arg = { "192.168.49.1", "80" }
reset()
local S = dofile(os.getenv("SERVER_LUA"))
local H = S.handle
local KINDLE, PHONE, UNKNOWN, KINDLE_IP = "192.168.49.10", "192.168.49.11", "192.168.49.12", "192.168.49.1"
local function code(method, path, peer) local c, ct, b = H(method, path, peer); return c:match("^%d+"), b, ct end
local function cmdfile() return L.read(RUN .. "/guard.cmd") end

-- reads
local c, body, ct = code("GET", "/", PHONE); L.eq(c, "200", "index served"); L.eq(body, "<html>index</html>", "index body")
c, body = code("GET", "/api/status", PHONE); L.eq(c, "200", "status served"); L.check(body:find('"you":true', 1, true) ~= nil, "status marks this device")
L.write(RUN .. "/guard.pending", "cdn.example.net\t3\t100\t160\t192.168.49.10\taa:bb:cc:00:00:01\nfw.example.org\t1\t90\t90\t192.168.49.10\taa:bb:cc:00:00:01\nbad name\t1\t1\t1\t\t\n")
L.write(RUN .. "/guard.info", "mode=approve\nasked=5\nlearned=2\nerrors=0\n")
L.write(EXT .. "/allow.txt", "good.example.com\n# c\n"); L.write(RUN .. "/allow.session", "tmp.example.com\n")
L.write(EXT .. "/deny.txt", "ads.example.com\n"); L.write(RUN .. "/deny.session", "")
c, body, ct = code("GET", "/api/guard", PHONE)
L.eq(c, "200", "GET /api/guard"); L.eq(ct, "application/json", "json content type")
L.write(TMP .. "/g.json", body)
local ok = L.sh("python3 -c \"import json,sys; d=json.load(open('" .. TMP .. "/g.json')); " ..
    "assert d['mode']=='approve'; assert d['guarded']==['aa:bb:cc:00:00:01']; assert [p['name'] for p in d['pending']]==['cdn.example.net','fw.example.org']; " ..
    "assert d['pending'][0]['n']==3 and d['pending'][0]['mac']=='aa:bb:cc:00:00:01'; assert d['allowed']==[{'name':'good.example.com','scope':'always'},{'name':'tmp.example.com','scope':'session'}]; " ..
    "assert d['blocked']==[{'name':'ads.example.com','scope':'always'}]; assert d['counts']['asked']==5; assert d['you_guarded'] is False\"")
L.check(ok, "GET /api/guard JSON has the expected content")
c, body = code("GET", "/api/guard", KINDLE); L.check(body:find('"you_guarded":true', 1, true) ~= nil, "guarded device sees you_guarded=true")
os.remove(RUN .. "/guard.pending"); os.remove(RUN .. "/allow.txt"); os.remove(RUN .. "/allow.session"); os.remove(EXT .. "/allow.txt"); os.remove(RUN .. "/allow.session"); os.remove(EXT .. "/deny.txt"); os.remove(RUN .. "/deny.session")
c, body = code("GET", "/api/guard", PHONE); L.write(TMP .. "/g.json", body)
L.check(L.sh("python3 -c \"import json; d=json.load(open('" .. TMP .. "/g.json')); assert d['pending']==[] and d['allowed']==[] and d['blocked']==[]\""), "empty lists are [] not {}")
os.remove(EXT .. "/guarded.txt"); c, body = code("GET", "/api/guard", PHONE); L.write(TMP .. "/g.json", body)
L.check(L.sh("python3 -c \"import json; d=json.load(open('" .. TMP .. "/g.json')); assert d['guarded']==[]\""), "no guarded.txt: empty list")
reset()

-- valid changes from the phone
c = code("POST", "/api/guard/mode?m=approve", PHONE); L.eq(c, "200", "mode approve"); L.eq(spawned[#spawned], "guard approve", "spawns `guard approve`")
c = code("POST", "/api/guard/mode?m=watch", PHONE); L.eq(spawned[#spawned], "guard watch", "spawns `guard watch`")
c = code("POST", "/api/guard/mode?m=off", PHONE); L.eq(spawned[#spawned], "guard off", "spawns `guard off`")
c = code("POST", "/api/guard/client?mac=aa:bb:cc:dd:ee:ff&on=1", PHONE); L.eq(c, "200", "guard a device"); L.eq(spawned[#spawned], "guard add aa:bb:cc:dd:ee:ff", "spawns guard add")
c = code("POST", "/api/guard/client?mac=aa:bb:cc:dd:ee:ff&on=0", PHONE); L.eq(spawned[#spawned], "guard del aa:bb:cc:dd:ee:ff", "spawns guard del")
local expect = {}
for _, a in ipairs({ "allow-session", "allow-always", "deny-session", "deny-always", "unallow", "undeny" }) do
    c = code("POST", "/api/guard/name?act=" .. a .. "&d=cdn.example-1.co_x", PHONE); L.eq(c, "200", "name action " .. a); expect[#expect + 1] = a .. " cdn.example-1.co_x"
end
L.eq(cmdfile(), table.concat(expect, "\n") .. "\n", "command file has one plain line per action")
L.eq(#spawned, 5, "name actions use the command file, not the shell")
-- old endpoints unchanged
c = code("POST", "/api/stop", PHONE); L.eq(c, "200", "stop still works"); L.eq(spawned[#spawned], "stop", "stop spawn")
c = code("POST", "/api/band?f=5180", PHONE); L.eq(spawned[#spawned], "band 5180", "band")
c = code("POST", "/api/config?adblock=1", PHONE); L.eq(spawned[#spawned], "filter on", "adblock on")
c = code("POST", "/api/config?minbatt=15", PHONE); L.eq(spawned[#spawned], "set MINBATT 15", "minbatt")
c = code("POST", "/api/config?guard=1", PHONE); L.eq(c, "400", "no GUARD through /api/config")
c = code("GET", "/nope", PHONE); L.eq(c, "404", "unknown path 404")
c = code("POST", "/api/guard/other?x=1", PHONE); L.eq(c, "400", "unknown guard endpoint is refused")
reset()

-- malicious / malformed values: every one must be refused with nothing spawned and nothing written
local bad = {}
local function add(p) bad[#bad + 1] = p end
local doms = { "a.com;reboot", "a.com&&id", "$(id).com", "`id`.com", "a.com%0a", "a.com\n", "a.com\r\nX: y", "a b.com", "a.com/../../x", "../../etc/passwd", "..%2f..%2fx.com",
    "A.COM", "a..com", ".a.com", "a.com.", "localhost", "a", "-", "a.com'", 'a.com"', "a.com|ls", "a.com>x", "a.com<x", "a.com\0b", "a.com\t", "a.com#x", "a.com?x=1",
    string.rep("a", 64) .. ".com", string.rep("a.", 130) .. "com", string.rep("a", 5000) .. ".com", "ä.com", "a.com\255", "" }
for _, d in ipairs(doms) do for _, act in ipairs({ "allow-always", "deny-session" }) do add("/api/guard/name?act=" .. act .. "&d=" .. d) end end
for _, a in ipairs({ "allow-always;id", "ALLOW-ALWAYS", "launch", "", "allow-always&d=x.com&act=unallow", "allow_always" }) do add("/api/guard/name?act=" .. a .. "&d=a.com") end
add("/api/guard/name?d=a.com&act=allow-always"); add("/api/guard/name?act=allow-always"); add("/api/guard/name?"); add("/api/guard/name")
local macs = { "aa:bb:cc:dd:ee", "aa:bb:cc:dd:ee:ff:00", "AA:BB:CC:DD:EE:FF", "aa-bb-cc-dd-ee-ff", "gg:bb:cc:dd:ee:ff", "aa:bb:cc:dd:ee:ff;id", "aa:bb:cc:dd:ee:ff `id`",
    "$(id)", "aa:bb:cc:dd:ee:f", "aa:bb:cc:dd:ee:ff\n", "aa:bb:cc:dd:ee:ff%0a", "../x", "", "aa:bb:cc:dd:ee:ff&on=1&x=2", string.rep("a:", 3000) }
for _, m in ipairs(macs) do add("/api/guard/client?mac=" .. m .. "&on=1"); add("/api/guard/client?mac=" .. m .. "&on=0") end
add("/api/guard/client?mac=aa:bb:cc:dd:ee:ff&on=2"); add("/api/guard/client?mac=aa:bb:cc:dd:ee:ff&on=1;id"); add("/api/guard/client?on=1&mac=aa:bb:cc:dd:ee:ff")
for _, m in ipairs({ "approve;id", "APPROVE", "on", "", "off&x", "approve\n", "watch ", "%61pprove", "approve`id`" }) do add("/api/guard/mode?m=" .. m) end
add("/api/guard/mode"); add("/api/guard/mode?m="); add("/api/guard/mode?M=off")
local refused, wrong = 0, {}
for _, p in ipairs(bad) do
    local c1 = H("POST", p, PHONE):match("^%d+")
    if c1 == "400" or c1 == "414" then refused = refused + 1 else wrong[#wrong + 1] = p:sub(1, 70):gsub("%c", "?") .. " -> " .. c1 end
end
L.eq(#wrong, 0, "all malicious/malformed POSTs refused", wrong[1])
L.eq(refused, #bad, "refused count " .. #bad)
L.eq(#spawned, 0, "nothing was passed to the shell"); L.eq(cmdfile(), nil, "nothing was written to the command file")
-- also through the shell-bound endpoints in the original: only whitelisted values pass
L.eq(code("POST", "/api/band?f=2437;id", PHONE), "200", "band: the old %w+ cut keeps only 2437"); L.eq(spawned[#spawned], "band 2437", "band: nothing after the digits reaches the shell"); spawned = {}
L.eq(code("POST", "/api/band?f=9999", PHONE), "400", "band value still whitelisted")
-- long path
L.eq(code("POST", "/api/guard/name?act=allow-always&d=" .. string.rep("a", 500) .. ".com", PHONE), "414", "path > 400 bytes: 414")
L.eq(code("POST", "/api/guard/name?act=allow-always&d=" .. string.rep("a", 63) .. "." .. string.rep("b", 63) .. ".com", PHONE), "200", "a long but valid name (63-byte labels) passes")
reset()

-- methods
for _, p in ipairs({ "/api/guard/mode?m=off", "/api/guard/client?mac=aa:bb:cc:dd:ee:ff&on=1", "/api/guard/name?act=allow-always&d=a.com" }) do
    L.eq(code("GET", p, PHONE), "405", "GET refused: " .. p); L.eq(code("PUT", p, PHONE), "405", "PUT refused: " .. p); L.eq(code("DELETE", p, PHONE), "405", "DELETE refused: " .. p)
    L.eq(code("HEAD", p, PHONE), "405", "HEAD refused: " .. p)
end
L.eq(code("POST", "/api/guard", PHONE), "405", "POST /api/guard (a read endpoint) refused")
L.eq(#spawned, 0, "refused methods spawned nothing"); L.eq(cmdfile(), nil, "refused methods wrote nothing")

-- a guarded device cannot change anything, a stranger cannot either
for _, p in ipairs({ "/api/guard/mode?m=off", "/api/guard/client?mac=aa:bb:cc:00:00:01&on=0", "/api/guard/name?act=allow-always&d=a.com", "/api/stop", "/api/band?f=5180", "/api/config?adblock=0" }) do
    L.eq(code("POST", p, KINDLE), "403", "guarded device refused: " .. p)
    L.eq(code("POST", p, UNKNOWN), "403", "unknown MAC refused while guard is on: " .. p)
    L.eq(code("POST", p, "192.168.49.99"), "403", "device not in ARP refused while guard is on: " .. p)
end
L.eq(#spawned, 0, "refused callers spawned nothing"); L.eq(cmdfile(), nil, "refused callers wrote nothing")
L.eq(code("GET", "/api/guard", KINDLE), "200", "a guarded device may still read")
L.eq(code("POST", "/api/guard/name?act=allow-always&d=a.com", KINDLE_IP), "200", "the Kindle itself (hotspot address) may change things")
L.eq(code("POST", "/api/guard/mode?m=watch", "127.0.0.1"), "200", "loopback may change things")
reset("watch"); L.eq(code("POST", "/api/guard/mode?m=off", KINDLE), "403", "guarded device refused in watch mode")
reset("off")
L.eq(code("POST", "/api/guard/mode?m=approve", UNKNOWN), "200", "guard off + unknown MAC: allowed (nothing to protect yet)")
L.eq(code("POST", "/api/guard/mode?m=approve", KINDLE), "403", "guard off, but the device is listed in guarded.txt: still refused (it cannot unguard or re-approve itself)")
reset(); L.write(RUN .. "/guard.mode", "")
L.eq(code("POST", "/api/guard/name?act=allow-always&d=a.com", PHONE), "200", "unreadable guard.mode counts as off")

-- command file cap
reset(); L.write(RUN .. "/guard.cmd", string.rep("x", 70000))
L.eq(code("POST", "/api/guard/name?act=allow-always&d=a.com", PHONE), "503", "command file not growing past 64 KB")
L.eq(#L.read(RUN .. "/guard.cmd"), 70000, "and not touched")

L.done("server_test")
