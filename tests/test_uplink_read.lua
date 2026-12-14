--[[
@file    tests/test_uplink_read.lua
@summary uplink_read 的单元测试（PC 端 Lua 5.3+ 运行）
@usage   在工程根目录执行：lua tests/test_uplink_read.lua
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

if not log then
    log = { info = function() end, warn = function() end, error = function() end }
end

local schema = require "point_schema"
local addr_index = require "addr_index"
local point_store = require "point_store"
local uplink_read = require "uplink_read"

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

local t_now = 5000
local function clock() t_now = t_now + 1; return t_now end

local strategies = {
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
}

local function reg_mock()
    local r = { list = { pos_neg = { invertible = false } } }
    function r.is_registered(n) return r.list[n] ~= nil end
    function r.is_invertible(n) local s = r.list[n]; return s ~= nil and s.invertible == true end
    return r
end

-- 装配一套完整的 model/index/store/pipeline
local function setup(raw, opts)
    opts = opts or {}
    local m, err = schema.load(raw, { strategies = reg_mock() })
    assert(m, "schema load failed: " .. tostring(err))
    local idx, ierr = addr_index.build(m, { meter_index = 1, default_up_dev = 1 })
    assert(idx, "addr_index failed: " .. tostring(ierr))
    local ok, serr = point_store.init(m, { strategies = opts.strategies or strategies, clock = clock })
    assert(ok, "store init failed: " .. tostring(serr))
    local ok2, perr = uplink_read.init(idx, point_store)
    assert(ok2, "pipeline init failed: " .. tostring(perr))
    return m, idx
end

-- ============================================================
-- 1. 表 3 风格：i16 派生功率 ×0.08 → f32 上行
-- ============================================================
local T3 = {
    meta = { up_base = 6400 },
    points = {
        { id = "p", downlink = { dev = 1, fc = 3, addr = 0x07, type = "i16", rw = "r" } },
        { id = "p_forward", from = "p", strategy = "pos_neg", args = { mode = "pos", max = 32767 },
          views = { { reg_type = 3, addr = 4, type = "f32", dir = "r", conv = { k = 0.08 } } } },
        { id = "p_reverse", from = "p", strategy = "pos_neg", args = { mode = "neg", max = 32767 },
          views = { { reg_type = 3, addr = 6, type = "f32", dir = "r", conv = { k = 0.08 } } } },
    },
}

do
    setup(T3)
    -- p = 500：正向 500*0.08 = 40.0 -> f32 0x4220,0x0000；反向 0
    point_store.write_down("p", { 500 }, 0)
    local fwd = uplink_read.read(1, 3, 6404, 2)
    check("T3 forward(500) = f32 40.0 {0x4220,0x0000}", eqw(fwd, { 0x4220, 0x0000 }),
        fwd and string.format("%04X %04X", fwd[1], fwd[2]) or "nil")
    local rev = uplink_read.read(1, 3, 6406, 2)
    check("T3 reverse(500) = f32 0.0 {0x0000,0x0000}", eqw(rev, { 0x0000, 0x0000 }),
        rev and string.format("%04X %04X", rev[1], rev[2]) or "nil")
end

do
    setup(T3)
    -- p = -500 (0xFE0C)：正向 0；反向 40.0
    point_store.write_down("p", { 0xFE0C }, 0)
    local fwd = uplink_read.read(1, 3, 6404, 2)
    check("T3 forward(-500) = 0", eqw(fwd, { 0x0000, 0x0000 }),
        fwd and string.format("%04X %04X", fwd[1], fwd[2]) or "nil")
    local rev = uplink_read.read(1, 3, 6406, 2)
    check("T3 reverse(-500) = f32 40.0", eqw(rev, { 0x4220, 0x0000 }),
        rev and string.format("%04X %04X", rev[1], rev[2]) or "nil")
end

-- 单独读低字（member_index=1）
do
    setup(T3)
    point_store.write_down("p", { 500 }, 0)
    local lo = uplink_read.read(1, 3, 6405, 1)
    check("T3 read low word of forward -> 0x0000", eqw(lo, { 0x0000 }))
end

-- ============================================================
-- 2. 表 5 风格：同策略，上行 u32 无倍率
-- ============================================================
local T5 = {
    meta = { up_base = 6400 },
    points = {
        { id = "p", downlink = { dev = 1, fc = 3, addr = 0x07, type = "i16", rw = "r" } },
        { id = "p_forward", from = "p", strategy = "pos_neg", args = { mode = "pos", max = 32767 },
          views = { { reg_type = 3, addr = 4, type = "u32", dir = "r" } } },
        { id = "p_reverse", from = "p", strategy = "pos_neg", args = { mode = "neg", max = 32767 },
          views = { { reg_type = 3, addr = 6, type = "u32", dir = "r" } } },
    },
}

do
    setup(T5)
    point_store.write_down("p", { 0xFE0C }, 0)   -- -500
    local rev = uplink_read.read(1, 3, 6406, 2)
    check("T5 reverse(-500) = u32 {0x0000,0x01F4}", eqw(rev, { 0x0000, 0x01F4 }),
        rev and string.format("%04X %04X", rev[1], rev[2]) or "nil")
    local lo = uplink_read.read(1, 3, 6407, 1)
    check("T5 read low word = 0x01F4", eqw(lo, { 0x01F4 }))
    local fwd = uplink_read.read(1, 3, 6404, 2)
    check("T5 forward(-500) = 0", eqw(fwd, { 0x0000, 0x0000 }))
end

-- 同一数据源，表 3 与表 5 只有编码不同
do
    setup(T3)
    point_store.write_down("p", { 500 }, 0)
    local w3 = uplink_read.read(1, 3, 6404, 2)
    setup(T5)
    point_store.write_down("p", { 500 }, 0)
    local w5 = uplink_read.read(1, 3, 6404, 2)
    check("same strategy, different view encoding",
        eqw(w3, { 0x4220, 0x0000 }) and eqw(w5, { 0x0000, 0x01F4 }),
        "t3=" .. (w3 and string.format("%04X,%04X", w3[1], w3[2]) or "nil") ..
        " t5=" .. (w5 and string.format("%04X,%04X", w5[1], w5[2]) or "nil"))
end

-- ============================================================
-- 3. 原值透传（表 4 风格 f32 低字逐字节一致）
-- ============================================================
local T4 = {
    meta = { up_base = 6400 },
    points = {
        { id = "flow", downlink = { dev = 1, fc = 3, addr = 0x21, type = "f32", order = "ABCD", rw = "r" },
          views = { { reg_type = 3, addr = 0, type = "f32", order = "ABCD", dir = "r" } } },
        { id = "energy", downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", order = "ABCD", rw = "r" },
          views = { { reg_type = 3, addr = 2, type = "u32", order = "ABCD", dir = "r" } } },
    },
}

do
    setup(T4)
    -- 故意用非零低字，验证不做浮点往返
    point_store.write_down("flow", { 0x3F80, 0x1234 }, 0)
    local w = uplink_read.read(1, 3, 6400, 2)
    check("T4 f32 passthrough exact words", eqw(w, { 0x3F80, 0x1234 }),
        w and string.format("%04X %04X", w[1], w[2]) or "nil")
    local lo = uplink_read.read(1, 3, 6401, 1)
    check("T4 f32 low word raw = 0x1234", eqw(lo, { 0x1234 }))

    point_store.write_down("energy", { 0x0001, 0x0002 }, 0)
    local e = uplink_read.read(1, 3, 6402, 2)
    check("T4 u32 passthrough exact words", eqw(e, { 0x0001, 0x0002 }))
end

-- 有 conv 时不能透传，必须走转换
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "flow", downlink = { dev = 1, fc = 3, addr = 0x21, type = "f32", order = "ABCD", rw = "r" },
              views = { { reg_type = 3, addr = 0, type = "f32", order = "ABCD", dir = "r", conv = { k = 2 } } } },
        },
    }
    setup(raw)
    point_store.write_down("flow", { 0x3F80, 0x0000 }, 0)   -- 1.0
    local w = uplink_read.read(1, 3, 6400, 2)
    check("conv k=2 converts 1.0 -> 2.0 {0x4000,0x0000}", eqw(w, { 0x4000, 0x0000 }),
        w and string.format("%04X %04X", w[1], w[2]) or "nil")
end

-- ============================================================
-- 4. 表 2 风格：identity 派生点 → f32 上行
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
    point_store.write_down("cool_set_temp", { 22 }, 0)
    local w = uplink_read.read(1, 3, 1600, 2)
    check("T2 identity derived -> f32 22.0 {0x41B0,0x0000}", eqw(w, { 0x41B0, 0x0000 }),
        w and string.format("%04X %04X", w[1], w[2]) or "nil")
end

-- ============================================================
-- 5. 整数视图带换算（u32 23500 * 0.001 -> u16 24）
-- ============================================================
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "energy", downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", order = "ABCD", rw = "r" },
              views = { { reg_type = 3, addr = 0, type = "u16", dir = "r", conv = { k = 0.001 } } } },
        },
    }
    setup(raw)
    point_store.write_down("energy", { 0x0000, 0x5BCC }, 0)   -- 23500
    local w = uplink_read.read(1, 3, 6400, 1)
    check("u32 23500 * 0.001 -> u16 24 (round)", eqw(w, { 24 }),
        w and tostring(w[1]) or "nil")
end

-- ============================================================
-- 6. 错误路径
-- ============================================================
do
    setup(T4)
    local w, code = uplink_read.read(1, 3, 9999, 1)
    check("unmapped -> 0x02", w == nil and code == 0x02, "code=" .. tostring(code))

    -- 未采集过 -> 0x06
    local w2, c2 = uplink_read.read(1, 3, 6400, 2)
    check("never polled -> 0x06", w2 == nil and c2 == 0x06, "code=" .. tostring(c2))

    -- 采集失败 -> 0x0B
    point_store.write_down("flow", { 0xFFFF, 0xFFFF }, 0x0B)
    local w3, c3 = uplink_read.read(1, 3, 6400, 2)
    check("poll failed -> 0x0B", w3 == nil and c3 == 0x0B, "code=" .. tostring(c3))

    -- 下游明确异常（地址非法）-> 0x04
    point_store.write_down("flow", { 0xFFFF, 0xFFFF }, 0x02)
    local w4, c4 = uplink_read.read(1, 3, 6400, 2)
    check("downstream illegal address -> 0x04", w4 == nil and c4 == 0x04, "code=" .. tostring(c4))

    -- 恢复成功
    point_store.write_down("flow", { 0x3F80, 0x0000 }, 0)
    local w5 = uplink_read.read(1, 3, 6400, 2)
    check("recovered after success", eqw(w5, { 0x3F80, 0x0000 }))
end

-- 只写视图被读 -> 0x02
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "cmd", downlink = { dev = 1, fc = 3, addr = 0x10, type = "u16", rw = "w" },
              views = { { reg_type = 3, addr = 0, type = "u16", dir = "w" } } },
        },
    }
    setup(raw)
    local w, code = uplink_read.read(1, 3, 6400, 1)
    check("read write-only view -> 0x02", w == nil and code == 0x02, "code=" .. tostring(code))
end

-- 跨视图一次读 -> 允许（上位机常一次读一大片连续地址，各地址独立求值）
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
              views = { { reg_type = 3, addr = 0, type = "u16", dir = "r" } } },
            { id = "b", downlink = { dev = 1, fc = 3, addr = 2, type = "u16", rw = "r" },
              views = { { reg_type = 3, addr = 1, type = "u16", dir = "r" } } },
        },
    }
    setup(raw)
    point_store.write_down("a", { 111 }, 0)
    point_store.write_down("b", { 222 }, 0)
    local w, code = uplink_read.read(1, 3, 6400, 2)
    check("read spanning two views -> ok", w ~= nil and w[1] == 111 and w[2] == 222,
          "code=" .. tostring(code))
end

-- 策略未注入 -> 0x04
do
    local m, err = schema.load(T3, { strategies = reg_mock() })
    assert(m, err)
    local idx = addr_index.build(m, { meter_index = 1, default_up_dev = 1 })
    point_store.init(m, { clock = clock })      -- 不注入策略
    uplink_read.init(idx, point_store)
    point_store.write_down("p", { 500 }, 0)
    local w, code = uplink_read.read(1, 3, 6404, 2)
    check("strategy missing -> 0x04", w == nil and code == 0x04, "code=" .. tostring(code))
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
