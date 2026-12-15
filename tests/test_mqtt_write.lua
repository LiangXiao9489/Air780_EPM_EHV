--[[
@file    tests/test_mqtt_write.lua
@summary mqtt_write 的单元测试（PC 端 Lua 5.3+ 运行）
@usage   在工程根目录执行：lua tests/test_mqtt_write.lua
]]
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

if not log then
    log = { info = function() end, warn = function() end, error = function() end }
end

local schema = require "point_schema"
local addr_index = require "addr_index"
local point_store = require "point_store"
local uplink_write = require "uplink_write"
local mqtt_write = require "mqtt_write"

local pass, fail = 0, 0
local failures = {}
local function check(name, cond, detail)
    if cond then pass = pass + 1; print("[PASS] " .. name)
    else fail = fail + 1; failures[#failures + 1] = name
        print("[FAIL] " .. name .. (detail and ("  -> " .. detail) or "")) end
end
local function eqw(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    if #a ~= #b then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end

local t_now = 9000
local function clock() t_now = t_now + 1; return t_now end

local strategies = {
    double = { forward = function(v) return v * 2 end, backward = function(v) return v / 2 end },
    pos_neg = { forward = function(v) if v < 0 then return 0 end return v end },
}
local function reg_mock()
    local r = { list = { double = { invertible = true }, pos_neg = { invertible = false } } }
    function r.is_registered(n) return r.list[n] ~= nil end
    function r.is_invertible(n) local s = r.list[n]; return s ~= nil and s.invertible == true end
    return r
end

local writer_calls = {}
local writer_result = nil
local function make_writer()
    writer_calls = {}
    writer_result = nil
    return function(point, words)
        writer_calls[#writer_calls + 1] = { pid = point.id, words = words }
        if writer_result then return nil, writer_result end
        return true
    end
end

local function setup(raw)
    local m, err = schema.load(raw, { strategies = reg_mock() })
    assert(m, "schema load failed: " .. tostring(err))
    local idx, ierr = addr_index.build(m, { meter_index = 1, default_up_dev = 1 })
    assert(idx, "addr_index failed: " .. tostring(ierr))
    assert(point_store.init(m, { strategies = strategies, clock = clock }))
    assert(uplink_write.init(idx, point_store, { strategies = strategies, writer = make_writer() }))
    assert(mqtt_write.init(m, uplink_write, point_store))
    return m
end

-- ============================================================
-- 1. 基本写（u16）
-- ============================================================
local BASE = {
    meta = { up_base = 6400 },
    points = {
        { id = "ua", downlink = { dev = 1, fc = 3, addr = 0x00, type = "u16", rw = "rw" } },
        { id = "ro", downlink = { dev = 1, fc = 3, addr = 0x01, type = "u16", rw = "r" } },
    },
}

do
    setup(BASE)
    local ok, reason = mqtt_write.write(1, "ua", 100)
    check("write ua=100 ok", ok == true, "reason=" .. tostring(reason))
    check("writer words {100}", eqw(writer_calls[1] and writer_calls[1].words, { 100 }))
    check("cache ua=100", point_store.get("ua") == 100)

    -- dev 传字符串 "1" 也能命中
    ok = mqtt_write.write("1", "ua", 200)
    check("write with string dev ok", ok == true)
    check("cache ua=200", point_store.get("ua") == 200)
end

-- ============================================================
-- 2. 多寄存器点写入（旧实现必然失败的场景）
-- ============================================================
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "energy", downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", order = "ABCD", rw = "rw" } },
            { id = "flow", downlink = { dev = 1, fc = 3, addr = 0x21, type = "f32", order = "ABCD", rw = "rw" } },
        },
    }
    setup(raw)
    local ok = mqtt_write.write(1, "energy", 65538)
    check("multi-reg u32 write ok (old code failed)", ok == true)
    check("u32 writer words {0x0001,0x0002}", eqw(writer_calls[1] and writer_calls[1].words, { 1, 2 }),
        writer_calls[1] and string.format("%04X %04X", writer_calls[1].words[1], writer_calls[1].words[2]) or "nil")
    check("u32 cache 65538", point_store.get("energy") == 65538)

    ok = mqtt_write.write(1, "flow", 1.0)
    check("f32 write ok", ok == true)
    check("f32 writer words {0x3F80,0x0000}", eqw(writer_calls[2] and writer_calls[2].words, { 0x3F80, 0x0000 }))
    check("f32 cache 1.0", point_store.get("flow") == 1.0)
end

-- ============================================================
-- 3. 派生点：继承 dev、identity 写入落到源点
-- ============================================================
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "temp", downlink = { dev = 1, fc = 3, addr = 0x10, type = "i16", rw = "rw" } },
            { id = "temp_up", from = "temp",
              views = { { reg_type = 3, addr = 0, type = "f32", dir = "rw" } } },
        },
    }
    setup(raw)
    local ok = mqtt_write.write(1, "temp_up", 22)
    check("derived identity write ok", ok == true)
    check("derived write targets temp", writer_calls[1] and writer_calls[1].pid == "temp")
    check("derived write words {22}", eqw(writer_calls[1] and writer_calls[1].words, { 22 }))
    check("source cache 22", point_store.get("temp") == 22)
    check("derived reads 22", point_store.get("temp_up") == 22)
end

-- 派生链逆推
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "rw" } },
            { id = "b", from = "a", strategy = "double" },
            { id = "c", from = "b", strategy = "double" },
        },
    }
    setup(raw)
    local ok = mqtt_write.write(1, "c", 40)
    check("chain write c=40 ok", ok == true)
    check("chain targets a", writer_calls[1] and writer_calls[1].pid == "a")
    check("chain a=10", point_store.get("a") == 10)
end

-- ============================================================
-- 4. 失败路径
-- ============================================================
do
    setup(BASE)
    local ok, reason = mqtt_write.write(1, "nope", 1)
    check("unknown tag -> not_found", ok == false and reason == "not_found", "reason=" .. tostring(reason))

    ok, reason = mqtt_write.write(1, "ro", 1)
    check("read-only -> readonly", ok == false and reason == "readonly", "reason=" .. tostring(reason))
    check("read-only: writer not called", #writer_calls == 0)

    ok, reason = mqtt_write.write(1, "ua", "abc")
    check("non-number -> write_fail", ok == false and reason == "write_fail", "reason=" .. tostring(reason))

    ok, reason = mqtt_write.write(1, "ua", 70000)
    check("u16 out of range -> write_fail", ok == false and reason == "write_fail", "reason=" .. tostring(reason))
    check("out of range: writer not called", #writer_calls == 0)
end

-- 不可逆策略
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "p", downlink = { dev = 1, fc = 3, addr = 1, type = "i16", rw = "rw" } },
            { id = "p_fwd", from = "p", strategy = "pos_neg", args = { mode = "pos" } },
        },
    }
    setup(raw)
    local ok, reason = mqtt_write.write(1, "p_fwd", 10)
    check("non-invertible strategy -> write_fail", ok == false and reason == "write_fail",
        "reason=" .. tostring(reason))
    check("non-invertible: writer not called", #writer_calls == 0)
end

-- writer 失败 -> write_fail，缓存不动
do
    setup(BASE)
    writer_result = 0x0B
    local ok, reason = mqtt_write.write(1, "ua", 55)
    check("writer failure -> write_fail", ok == false and reason == "write_fail")
    check("writer failure: cache untouched", point_store.get("ua") == nil,
        "v=" .. tostring(point_store.get("ua")))
end

-- ============================================================
-- 5. 多设备隔离与 tag 枚举
-- ============================================================
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            -- 一网关多设备：用单点 up_dev_id 指定各自的 MQTT 设备号
            { id = "d1_ua", up_dev_id = 1, downlink = { dev = 1, fc = 3, addr = 0x00, type = "u16", rw = "rw" } },
            { id = "d2_ua", up_dev_id = 2, downlink = { dev = 2, fc = 3, addr = 0x00, type = "u16", rw = "rw" } },
        },
    }
    setup(raw)
    check("dev1 write ok", mqtt_write.write(1, "d1_ua", 111) == true)
    check("dev2 write ok", mqtt_write.write(2, "d2_ua", 222) == true)
    check("dev1 cache 111", point_store.get("d1_ua") == 111)
    check("dev2 cache 222", point_store.get("d2_ua") == 222)
    check("cross-dev tag not found", mqtt_write.write(1, "d2_ua", 1) == false)

    local tags = mqtt_write.tags(1)
    check("tags(1) has exactly d1_ua", #tags == 1 and tags[1] == "d1_ua",
        "count=" .. tostring(#tags))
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
