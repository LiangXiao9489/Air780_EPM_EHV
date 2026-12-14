--[[
@file    tests/test_uplink_write.lua
@summary uplink_write 的单元测试（PC 端 Lua 5.3+ 运行）
@usage   在工程根目录执行：lua tests/test_uplink_write.lua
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

local t_now = 7000
local function clock() t_now = t_now + 1; return t_now end

-- 可逆策略测试实现：double / halve
local strategies = {
    double = {
        forward  = function(v) return v * 2 end,
        backward = function(v) return v / 2 end,
    },
    no_back = {                      -- 可逆标记但缺 backward（运行期兜底）
        forward = function(v) return v end,
    },
}

local function reg_mock()
    local r = { list = {
        double = { invertible = true },
        no_back = { invertible = true },
        pos_neg = { invertible = false },
    } }
    function r.is_registered(n) return r.list[n] ~= nil end
    function r.is_invertible(n) local s = r.list[n]; return s ~= nil and s.invertible == true end
    return r
end

-- 记录 writer 调用
local writer_calls = {}
local writer_result = nil            -- nil=成功；数字=异常码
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
    local ok = point_store.init(m, { strategies = strategies, clock = clock })
    assert(ok)
    local ok2 = uplink_write.init(idx, point_store, { strategies = strategies, writer = make_writer() })
    assert(ok2)
    return m, idx
end

-- ============================================================
-- 1. 表 2 风格：f32 写回 i16（identity 派生）
-- ============================================================
local T2 = {
    meta = { up_base = { ["do"] = 3200, ["di"] = 3200, ["ai"] = 0, ["ao"] = 1600 } },
    points = {
        { id = "cool_set_temp", downlink = { dev = 1, fc = 3, addr = 6401, type = "i16", rw = "rw" } },
        { id = "cool_set_temp_up", from = "cool_set_temp",
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "rw" } } },
    },
}

do
    setup(T2)
    local ok, code = uplink_write.write(1, 3, 1600, { 0x41B0, 0x0000 })  -- 22.0
    check("T2 write f32 22.0 ok", ok == true, "code=" .. tostring(code))
    check("T2 writer called once", #writer_calls == 1)
    check("T2 writer target=cool_set_temp", writer_calls[1] and writer_calls[1].pid == "cool_set_temp")
    check("T2 writer words={22} (i16)", eqw(writer_calls[1] and writer_calls[1].words, { 22 }),
        writer_calls[1] and tostring(writer_calls[1].words[1]) or "nil")
    local v = point_store.get("cool_set_temp")
    check("T2 cache updated to 22", v == 22, "v=" .. tostring(v))
    local up = point_store.get("cool_set_temp_up")
    check("T2 derived reads back 22", up == 22, "v=" .. tostring(up))
end

-- 小数四舍五入：22.6 -> 23
do
    setup(T2)
    -- f32 22.6 = 0x41B4CCCD
    local ok = uplink_write.write(1, 3, 1600, { 0x41B4, 0xCCCD })
    check("T2 22.6 -> 23 (round)", ok == true and eqw(writer_calls[1].words, { 23 }),
        writer_calls[1] and tostring(writer_calls[1].words[1]) or "nil")
end

-- ============================================================
-- 2. 整帧预校验
-- ============================================================
do
    setup(T2)
    -- 2 寄存器视图只写 1 个 -> 0x02，writer 不被调用
    local ok, code = uplink_write.write(1, 3, 1600, { 0x41B0 })
    check("partial write -> 0x02", ok == nil and code == 0x02, "code=" .. tostring(code))
    check("partial write: writer not called", #writer_calls == 0)

    -- 越界：f32 40000.0 -> i16 溢出 -> 0x03
    ok, code = uplink_write.write(1, 3, 1600, { 0x471C, 0x4000 })
    check("overflow -> 0x03", ok == nil and code == 0x03, "code=" .. tostring(code))
    check("overflow: writer not called", #writer_calls == 0)

    -- 未映射地址 -> 0x02
    ok, code = uplink_write.write(1, 3, 9999, { 1, 2 })
    check("unmapped -> 0x02", ok == nil and code == 0x02, "code=" .. tostring(code))
end

-- ============================================================
-- 3. 只读 / 只写视图
-- ============================================================
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "ro", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
              views = { { reg_type = 3, addr = 0, type = "u16", dir = "r" } } },
            { id = "wo", downlink = { dev = 1, fc = 3, addr = 2, type = "u16", rw = "w" },
              views = { { reg_type = 3, addr = 2, type = "u16", dir = "w" } } },
        },
    }
    setup(raw)
    local ok, code = uplink_write.write(1, 3, 6400, { 5 })
    check("write read-only view -> 0x02", ok == nil and code == 0x02, "code=" .. tostring(code))
    ok, code = uplink_write.write(1, 3, 6402, { 7 })
    check("write write-only view ok", ok == true, "code=" .. tostring(code))
    check("write-only: writer words {7}", eqw(writer_calls[1] and writer_calls[1].words, { 7 }))
end

-- ============================================================
-- 4. 线圈（bool）写入
-- ============================================================
do
    local raw = {
        meta = { up_base = { ["do"] = 3200, ["di"] = 3200 } },
        points = {
            { id = "onoff", downlink = { kind = "local_gpio", ch = 1, type = "bool", rw = "rw" },
              views = { { reg_type = 1, addr = 0, type = "bool", dir = "rw" } } },
        },
    }
    setup(raw)
    local ok = uplink_write.write(1, 1, 3200, { 0xFF00 })   -- Modbus FC05 ON
    check("coil write 0xFF00 -> ok", ok == true)
    check("coil writer words={1}", eqw(writer_calls[1] and writer_calls[1].words, { 1 }),
        writer_calls[1] and tostring(writer_calls[1].words[1]) or "nil")
    check("coil cache value=1", point_store.get("onoff") == 1)

    ok = uplink_write.write(1, 1, 3200, { 0x0000 })
    check("coil write 0x0000 -> ok, words={0}",
        ok == true and eqw(writer_calls[2].words, { 0 }))
end

-- ============================================================
-- 5. 视图逆换算
-- ============================================================
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "energy", downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", order = "ABCD", rw = "rw" },
              views = { { reg_type = 3, addr = 0, type = "u16", dir = "rw", conv = { k = 0.001 } } } },
        },
    }
    setup(raw)
    local ok = uplink_write.write(1, 3, 6400, { 24 })
    check("inverse conv 24 / 0.001 -> u32 24000", ok == true)
    check("inverse conv writer words {0x0000,0x5DC0}",
        eqw(writer_calls[1] and writer_calls[1].words, { 0x0000, 0x5DC0 }),
        writer_calls[1] and string.format("%04X %04X", writer_calls[1].words[1], writer_calls[1].words[2]) or "nil")
    check("inverse conv cache value 24000", point_store.get("energy") == 24000,
        "v=" .. tostring(point_store.get("energy")))
end

-- ============================================================
-- 6. 派生链逆推（两级）
-- ============================================================
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "rw" } },
            { id = "b", from = "a", strategy = "double" },
            { id = "c", from = "b", strategy = "double",
              views = { { reg_type = 3, addr = 0, type = "u16", dir = "rw" } } },
        },
    }
    setup(raw)
    local ok = uplink_write.write(1, 3, 6400, { 40 })   -- c=40 -> b=20 -> a=10
    check("chain inverse 40 -> 10", ok == true)
    check("chain writer target=a words={10}", eqw(writer_calls[1] and writer_calls[1].words, { 10 }),
        writer_calls[1] and tostring(writer_calls[1].words[1]) or "nil")
    check("chain cache a=10", point_store.get("a") == 10)
    check("chain derived c=40", point_store.get("c") == 40, "v=" .. tostring(point_store.get("c")))
end

-- ============================================================
-- 7. 策略缺 backward -> 0x04
-- ============================================================
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "rw" } },
            { id = "b", from = "a", strategy = "no_back",
              views = { { reg_type = 3, addr = 0, type = "u16", dir = "rw" } } },
        },
    }
    setup(raw)
    local ok, code = uplink_write.write(1, 3, 6400, { 5 })
    check("strategy without backward -> 0x04", ok == nil and code == 0x04, "code=" .. tostring(code))
    check("no backward: writer not called", #writer_calls == 0)
end

-- ============================================================
-- 8. writer 失败透传
-- ============================================================
do
    setup(T2)
    writer_result = 0x0B
    local ok, code = uplink_write.write(1, 3, 1600, { 0x41B0, 0x0000 })
    check("writer 0x0B propagated", ok == nil and code == 0x0B, "code=" .. tostring(code))
    local v = point_store.get("cool_set_temp")
    check("writer failure: cache untouched (nil/0x08)", v == nil, "v=" .. tostring(v))
end

-- ============================================================
-- 9. 空写入 / 非法参数
-- ============================================================
do
    setup(T2)
    local ok, code = uplink_write.write(1, 3, 1600, {})
    check("empty words -> 0x03", ok == nil and code == 0x03, "code=" .. tostring(code))
    ok, code = uplink_write.write(1, 3, 1600, "not a table")
    check("non-table words -> 0x03", ok == nil and code == 0x03, "code=" .. tostring(code))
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
