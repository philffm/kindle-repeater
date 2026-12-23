-- tiny test helpers (Lua 5.1)
local L = { pass = 0, fail = 0 }
function L.check(cond, label, extra)
    if cond then L.pass = L.pass + 1
    else L.fail = L.fail + 1; io.write("FAIL: ", label, extra and (" [" .. tostring(extra) .. "]") or "", "\n") end
end
function L.eq(a, b, label) L.check(a == b, label, "got " .. tostring(a) .. ", want " .. tostring(b)) end
function L.noerr(f, label) local ok, e = pcall(f); L.check(ok, label, e); return ok, e end
function L.done(name)
    print(string.format("%s: %d passed, %d failed", name, L.pass, L.fail))
    os.exit(L.fail == 0 and 0 or 1)
end
function L.sh(cmd) local r = os.execute(cmd); return r == 0 or r == true end
function L.read(p) local f = io.open(p, "r"); if not f then return nil end; local d = f:read("*a"); f:close(); return d end
function L.write(p, d) local f = assert(io.open(p, "w")); f:write(d); f:close() end
function L.lines(p) local t = {}; for l in (L.read(p) or ""):gmatch("[^\n]+") do t[#t + 1] = l end; return t end
-- DNS packet builders
function L.u16(n) return string.char(math.floor(n / 256) % 256, n % 256) end
function L.u32(n) return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256) end
function L.qname(name)
    local t = {}
    for l in name:gmatch("[^.]+") do t[#t + 1] = string.char(#l) .. l end
    return table.concat(t) .. "\0"
end
function L.query(name, qtype, id)
    return L.u16(id or 0x1234) .. L.u16(0x0100) .. L.u16(1) .. L.u16(0) .. L.u16(0) .. L.u16(0) .. L.qname(name) .. L.u16(qtype or 1) .. L.u16(1)
end
function L.rr(owner, rtype, ttl, rdata) return owner .. L.u16(rtype) .. L.u16(1) .. L.u32(ttl) .. L.u16(#rdata) .. rdata end
function L.reply_header(id, an, flags) return L.u16(id or 0x1234) .. L.u16(flags or 0x8180) .. L.u16(1) .. L.u16(an) .. L.u16(0) .. L.u16(0) end
function L.ip4(a, b, c, d) return string.char(a, b, c, d) end
-- stub for require("socket")
function L.load_dns(args, stub)
    package.loaded["socket"] = nil
    package.preload["socket"] = function() return stub or { udp = function() error("no socket in this test") end } end
    _G.arg = args
    _G.DNS_TEST = true
    return dofile(os.getenv("DNS_LUA"))
end
return L
