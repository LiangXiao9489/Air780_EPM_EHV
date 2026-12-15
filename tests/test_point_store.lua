--[[
@file    tests/test_point_store.lua
@summary point_store 的单元测试（PC 端 Lua 5.3+ 运行）
@usage   在工程根目录执行：lua tests/test_point_store.lua
]]
-- 路径自举（模拟 LuatOS 递归 require）
if package and package.path then
    local arg0 = (arg and arg[0]) or ""
    local here = arg0:match("^(.*)[/\\][^/\\]+$")
    local root = (here and here:match("^(.*)[/\\][^/\\]+$")) or "."
    local dirs = { root, root .. "/codec", root .. "/data", root .. "/strategies" }
    local p = {}
    for _, d in ipairs(dirs) do
        p[#p + 1] = d .. "/?.lua"
        p[#p + 1] = d .. "/?/init.lua"
    end
    package.path = table.concat(p, ";") .. ";" .. package.path
end

-- LuatOS 用全局 log；PC 端测试桩
if not log then
    log = { info = function() end, warn = function() end, error = function() end }
end

local schema = require "point_schema"
local point_store = require "point_store"

local pass, fail = 0, 0
local failures = {}
local function check(name, cond, detail)
    if cond then pass = pass + 1; print("[PASS] " .. name)
    else fail = fail + 1; failures[#failures + 1] = name
        print("[FAIL] " .. name .. (detail and ("  -> " .. detail) or "")) end
end

-- 固定时钟，便于断言 ts
local t_now = 1000
local function clock() t_now = t_now + 1; return t_now end

-- pos_neg 的测试实现（step5 才落地正式实现）
local mock_strategies = {
    pos_neg = {
        forward = function(v, args)
            local mode = (args and args.mode) or "pos"
            if mode == "pos" then
                if v < 0 then v = 0 end
            else
                v = (v < 0) and -v or 0
            end
            local maxv = (args and args.max) or 32767
            if v > maxv then v = maxv end
            return v
        end,
    },
    double = {
        forward = function(v) return v * 2 end,
    },
}

-- 测试用策略清单（包含正式清单没有的 double）
local function reg_mock()
    local r = { list = { pos_neg = { invertible = false }, double = { invertible = false } } }
    function r.is_registered(n) return r.list[n] ~= nil end
    function r.is_invertible(n) local s = r.list[n]; return s ~= nil and s.invertible == true end
    return r
end

local function build(raw)
    local m, err = schema.load(raw, { strategies = reg_mock() })
    assert(m, "schema load failed: " .. tostring(err))
    return m
end

local function fresh(raw)
    local m = build(raw)
    local ok, err = point_store.init(m, { strategies = mock_strategies, clock = clock })
    assert(ok, "init failed: " .. tostring(err))
    return m
end

-- 基础点表：u16 / i16 / u32 / f32 / 派生 identity / 派生 pos_neg
local function base_raw()
    return {
        meta = { up_base = 6400 },
        points = {
            { id = "ua", downlink = { dev = 1, fc = 3, addr = 0x00, type = "u16", rw = "r" } },
            { id = "temp", downlink = { dev = 1, fc = 3, addr = 0x01, type = "i16", rw = "r" } },
            { id = "energy", downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", order = "ABCD", rw = "r" } },
            { id = "flow", downlink = { dev = 1, fc = 3, addr = 0x21, type = "f32", order = "ABCD", rw = "r" } },
            { id = "ua_copy", from = "ua" },
            { id = "p_neg", from = "temp", strategy = "pos_neg", args = { mode = "neg", max = 32767 } },
            { id = "twice", from = "ua", strategy = "double" },
        },
    }
end

-- ============================================================
-- 1. init
-- ============================================================
do
    fresh(base_raw())
    check("init: slots built for downlink points",
        point_store.get_slot("ua") ~= nil and point_store.get_slot("energy") ~= nil)
    check("init: derived point has no slot", point_store.get_slot("ua_copy") == nil)
    local ids = point_store.point_ids()
    check("init: point_ids order matches table", #ids == 7 and ids[1] == "ua" and ids[7] == "twice")
    local v, err = point_store.get("ua")
    check("init: uninit value nil + 0x08", v == nil and err == 0x08, "v=" .. tostring(v) .. " err=" .. tostring(err))
    local s = point_store.get_slot("energy")
    check("init: multi-reg raw prefilled 0xFFFF", s and s.raw[1] == 0xFFFF and s.raw[2] == 0xFFFF)
end

-- ============================================================
-- 2. write_down 解码
-- ============================================================
do
    fresh(base_raw())
    local ok = point_store.write_down("ua", { 0x0953 }, 0)
    check("write_down u16 ok", ok == true)
    local v, err, ts = point_store.get("ua")
    check("u16 value 0x0953", v == 0x0953 and err == 0, "v=" .. tostring(v))
    check("u16 ts set", ts and ts > 0, "ts=" .. tostring(ts))

    -- i16 补码：0xFFE8 = -24
    point_store.write_down("temp", { 0xFFE8 }, 0)
    local tv = point_store.get("temp")
    check("i16 sign: 0xFFE8 -> -24", tv == -24, "got " .. tostring(tv))

    -- u32 ABCD: {0x0001,0x0002} = 65538
    point_store.write_down("energy", { 0x0001, 0x0002 }, 0)
    local ev = point_store.get("energy")
    check("u32 65538", ev == 65538, "got " .. tostring(ev))

    -- f32: 1.0 = {0x3F80,0x0000}
    point_store.write_down("flow", { 0x3F80, 0x0000 }, 0)
    local fv = point_store.get("flow")
    check("f32 1.0", fv == 1.0, "got " .. tostring(fv))
end

-- ============================================================
-- 3. write_down 采集失败
-- ============================================================
do
    fresh(base_raw())
    point_store.write_down("ua", { 0xFFFF }, 0x0B)
    local v, err = point_store.get("ua")
    check("write error: value nil, errcode 0x0B", v == nil and err == 0x0B,
        "v=" .. tostring(v) .. " err=" .. tostring(err))
    local raw = point_store.get_raw("ua")
    check("write error: raw preserved 0xFFFF", raw and raw[1] == 0xFFFF)
end

-- ============================================================
-- 4. 派生点
-- ============================================================
do
    fresh(base_raw())
    point_store.write_down("ua", { 100 }, 0)
    local cv, cerr, cts = point_store.get("ua_copy")
    local uv, uerr, uts = point_store.get("ua")
    check("identity derived value", cv == 100 and cerr == 0, "got " .. tostring(cv))
    check("identity derived ts = source ts", cts == uts, "cts=" .. tostring(cts) .. " uts=" .. tostring(uts))

    local tv = point_store.get("twice")
    check("strategy derived (double)", tv == 200, "got " .. tostring(tv))

    point_store.write_down("temp", { 0xFFE8 }, 0)  -- -24
    local pn = point_store.get("p_neg")
    check("pos_neg neg mode: -24 -> 24", pn == 24, "got " .. tostring(pn))
end

-- ============================================================
-- 5. 派生链（两级）
-- ============================================================
do
    local raw = {
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" } },
            { id = "b", from = "a", strategy = "double" },
            { id = "c", from = "b", strategy = "double" },
        },
    }
    fresh(raw)
    point_store.write_down("a", { 10 }, 0)
    local c = point_store.get("c")
    check("two-level derived chain 10->20->40", c == 40, "got " .. tostring(c))
end

-- ============================================================
-- 6. 派生点读失败传播
-- ============================================================
do
    fresh(base_raw())
    -- 源点未采集
    local v, err = point_store.get("ua_copy")
    check("derived propagates uninit 0x08", v == nil and err == 0x08,
        "v=" .. tostring(v) .. " err=" .. tostring(err))
end

-- ============================================================
-- 7. 策略未注入
-- ============================================================
do
    local raw = {
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" } },
            { id = "x", from = "a", strategy = "pos_neg", args = { mode = "pos" } },
        },
    }
    local m = build(raw)
    point_store.init(m, { clock = clock })   -- 不注入 strategies
    point_store.write_down("a", { 5 }, 0)
    local v, err = point_store.get("x")
    check("strategy not injected -> 0x04", v == nil and err == 0x04,
        "v=" .. tostring(v) .. " err=" .. tostring(err))
end

-- ============================================================
-- 8. get_raw
-- ============================================================
do
    fresh(base_raw())
    point_store.write_down("energy", { 0x0001, 0x0002 }, 0)
    local raw, err = point_store.get_raw("energy")
    check("get_raw returns original words", raw and raw[1] == 0x0001 and raw[2] == 0x0002)
    local draw, dreason = point_store.get_raw("ua_copy")
    check("get_raw on derived -> derived", draw == nil and dreason == "derived",
        "reason=" .. tostring(dreason))
end

-- ============================================================
-- 9. write_value 回填
-- ============================================================
do
    fresh(base_raw())
    local ok = point_store.write_value("ua", 100)
    check("write_value u16 ok", ok == true)
    local v = point_store.get("ua")
    local raw = point_store.get_raw("ua")
    check("write_value sets value 100", v == 100)
    check("write_value sets raw {100}", raw and raw[1] == 100)

    local ok2, reason = point_store.write_value("ua", 70000)
    check("write_value overflow rejected", ok2 == false and reason == "overflow",
        "reason=" .. tostring(reason))
    check("write_value overflow keeps old value", point_store.get("ua") == 100)
end

-- ============================================================
-- 10. 参数与边界
-- ============================================================
do
    fresh(base_raw())
    local ok, err = point_store.write_down("nope", { 1 }, 0)
    check("write_down unknown pid -> 0x02", ok == false and err == 0x02)
    local v, err2 = point_store.get("nope")
    check("get unknown pid -> 0x02", v == nil and err2 == 0x02)
    local ok3, err3 = point_store.write_down("energy", { 1 }, 0)
    check("write_down short words rejected", ok3 == false and err3 == "bad_words",
        "err=" .. tostring(err3))
end

-- ============================================================
-- 11. init 重置
-- ============================================================
do
    fresh(base_raw())
    point_store.write_down("ua", { 123 }, 0)
    fresh(base_raw())
    local v, err = point_store.get("ua")
    check("re-init resets slots", v == nil and err == 0x08,
        "v=" .. tostring(v) .. " err=" .. tostring(err))
end

-- ============================================================
-- 12. 多设备显式写法（v1 支持：同一模板手写两个 dev）
-- ============================================================
do
    local raw = {
        points = {
            -- 多设备表：rule16 要求逐点声明 up_dev_id（MQTT 设备号）
            { id = "d1_ua", up_dev_id = 1, downlink = { dev = 1, fc = 3, addr = 0x00, type = "u16", rw = "r" } },
            { id = "d2_ua", up_dev_id = 2, downlink = { dev = 2, fc = 3, addr = 0x00, type = "u16", rw = "r" } },
        },
    }
    fresh(raw)
    point_store.write_down("d1_ua", { 111 }, 0)
    point_store.write_down("d2_ua", { 222 }, 0)
    check("multi-device explicit: d1=111", point_store.get("d1_ua") == 111)
    check("multi-device explicit: d2=222", point_store.get("d2_ua") == 222)
end

-- ============================================================
-- 汇总
-- ============================================================
print("")
if fail == 0 then
    print(string.format("===== ALL PASS: %d/%d =====", pass, pass))
else
    print(string.format("===== RESULT: %d passed, %d FAILED =====", pass, fail))
    for i = 1, #failures do print("  - " .. failures[i]) end
    if os and os.exit then os.exit(1) end
end
