--[[
@file    tests/test_collector.lua
@summary collector 单元测试（分组 / 分发 / 失败填充）
@usage   lua tests/test_collector.lua
]]
if package and package.path then
    local arg0 = (arg and arg[0]) or ""
    local here = arg0:match("^(.*)[/\\][^/\\]+$")
    local root = (here and here:match("^(.*)[/\\][^/\\]+$")) or "."
    local dirs = { root, root .. "/codec", root .. "/data", root .. "/pt", root .. "/strategies" }
    local p = {}
    for _, d in ipairs(dirs) do
        p[#p + 1] = d .. "/?.lua"
        p[#p + 1] = d .. "/?/init.lua"
    end
    package.path = table.concat(p, ";") .. ";" .. package.path
end
if not log then log = { info = function() end, warn = function() end } end

local schema = require "point_schema"
local addr_index = require "addr_index"
local point_store = require "point_store"
local collector = require "collector"
local registry = require "strategy_registry"

local pass, fail = 0, 0
local function check(n, c, d)
    if c then pass = pass + 1; print("[PASS] " .. n)
    else fail = fail + 1; print("[FAIL] " .. n .. (d and ("  -> " .. d) or "")) end
end

local t = 1000
local function clock() t = t + 1; return t end

local function setup(raw, opts)
    local m, err = schema.load(raw, { strategies = registry })
    assert(m, err)
    assert(point_store.init(m, { strategies = registry.build_impls(), clock = clock }))
    assert(collector.init(m, point_store, opts))
    return m
end

-- ============================================================
-- 1. 真实点表的轮询分组：表 4（6 点位，12 寄存器，4 块）
--    覆盖"连续地址合并"与"跨缺口分块"两种情形
-- ============================================================
do
    local PT4 = require "pt4_heat_meter"
    setup(PT4)
    local blocks = collector.blocks()
    check("表4 轮询块 = 4", #blocks == 4, "got " .. #blocks)

    -- 0x01~0x04：flow(0x01) + heat_flow(0x03) 连续，合并成一块
    local b1 = blocks[1]
    check("block1 dev=1 fc=3 start=0x01", b1.dev == 1 and b1.fc == 3 and b1.start == 0x01)
    check("block1 qty = 4 (0x01..0x04)", b1.qty == 4, "got " .. tostring(b1.qty))
    check("block1 含 2 个点位", #b1.points == 2, "got " .. #b1.points)

    -- 0x19 / 0x1D 各自独立成块
    local b2, b3 = blocks[2], blocks[3]
    check("block2 start=0x19 qty=2", b2.start == 0x19 and b2.qty == 2,
        string.format("start=0x%02X qty=%d", b2.start, b2.qty))
    check("block3 start=0x1D qty=2", b3.start == 0x1D and b3.qty == 2,
        string.format("start=0x%02X qty=%d", b3.start, b3.qty))

    -- 0x21~0x24：供水温度 + 回水温度连续，合并成一块
    local b4 = blocks[4]
    check("block4 start=0x21 qty=4", b4.start == 0x21 and b4.qty == 4,
        string.format("start=0x%02X qty=%d", b4.start, b4.qty))
    check("block4 含 2 个点位", #b4.points == 2, "got " .. #b4.points)

    local sum = 0
    for _, b in ipairs(blocks) do sum = sum + b.qty end
    check("轮询寄存器总数 = 12", sum == 12, sum)
end

-- ============================================================
-- 1b. 表 3（精简后 3 个下行地址）：缺口分块 + 电能连续合并 + 派生点不进轮询
-- ============================================================
do
    local PT3 = require "pt3_xian_meter"
    setup(PT3)
    local blocks = collector.blocks()
    check("表3 轮询块 = 2", #blocks == 2, "got " .. #blocks)

    check("表3 block1 start=0x07 qty=1", blocks[1].start == 0x07 and blocks[1].qty == 1,
        string.format("start=0x%02X qty=%d", blocks[1].start, blocks[1].qty))
    check("表3 block2 start=0x1D qty=4（正/反向电能连续合并）",
        blocks[2].start == 0x1D and blocks[2].qty == 4,
        string.format("start=0x%02X qty=%d", blocks[2].start, blocks[2].qty))

    check("派生点不进轮询", (function()
        for _, b in ipairs(blocks) do
            for _, it in ipairs(b.points) do
                if it.pid == "p_forward" or it.pid == "p_reverse" then return false end
            end
        end
        return true
    end)())
end

-- ============================================================
-- 2. 应答分发（偏移正确）
-- ============================================================
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 0x10, type = "u16", rw = "r" } },
            { id = "b", downlink = { dev = 1, fc = 3, addr = 0x11, type = "u16", rw = "r" } },
            { id = "c", downlink = { dev = 1, fc = 3, addr = 0x12, type = "u32", rw = "r" } },
        },
    }
    setup(raw)
    local blk = collector.blocks()[1]
    check("merged into one block qty=4", blk.qty == 4 and #blk.points == 3)

    collector.on_response(blk, { 0x1111, 0x2222, 0x3333, 0x4444 }, 0)
    check("a = 0x1111", point_store.get("a") == 0x1111)
    check("b = 0x2222", point_store.get("b") == 0x2222)
    check("c = u32 0x33334444", point_store.get("c") == 0x33334444,
        "got " .. tostring(point_store.get("c")))
    check("raw c keeps both words", (function()
        local w = point_store.get_raw("c")
        return w and w[1] == 0x3333 and w[2] == 0x4444
    end)())
end

-- 地址不连续 -> 分块
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 0x10, type = "u16", rw = "r" } },
            { id = "b", downlink = { dev = 1, fc = 3, addr = 0x12, type = "u16", rw = "r" } },
        },
    }
    setup(raw)
    check("gap splits into 2 blocks", #collector.blocks() == 2)
end

-- 只写点不进轮询
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "rwpt", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "rw" } },
            { id = "wpt", downlink = { dev = 1, fc = 3, addr = 2, type = "u16", rw = "w" } },
        },
    }
    setup(raw)
    local blk = collector.blocks()[1]
    check("write-only skipped, rw polled", blk.qty == 1 and blk.points[1].pid == "rwpt")
end

-- 失败下发：所有点位置 0xFFFF + errcode
do
    local raw = {
        meta = { up_base = 6400 },
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" } },
            { id = "b", downlink = { dev = 1, fc = 3, addr = 2, type = "u16", rw = "r" } },
        },
    }
    setup(raw)
    local blk = collector.blocks()[1]
    collector.on_response(blk, nil, 0x0B)
    local _, e1 = point_store.get("a")
    check("fail: errcode 0x0B", e1 == 0x0B, "got " .. tostring(e1))
    local w = point_store.get_raw("a")
    check("fail: filler 0xFFFF", w and w[1] == 0xFFFF)

    -- 字数不足 -> 该点位 0x04，不崩溃
    collector.on_response(blk, { 0x0001 }, 0)
    local va, ea = point_store.get("a")
    local vb, eb = point_store.get("b")
    check("short response: a ok", va == 1 and ea == 0)
    check("short response: b 0x04", vb == nil and eb == 0x04, "e=" .. tostring(eb))
end

-- 本地 IO 块
do
    local raw = {
        meta = { up_base = { ["do"] = 3200, ["di"] = 3200 } },
        points = {
            { id = "di1", downlink = { kind = "local_gpio", ch = 1, type = "bool", rw = "r" },
              views = { { reg_type = 2, addr = 0, type = "bool", dir = "r" } } },
            { id = "do1", downlink = { kind = "local_gpio", ch = 1, type = "bool", rw = "rw" },
              views = { { reg_type = 1, addr = 0, type = "bool", dir = "rw" } } },
        },
    }
    setup(raw)
    check("modbus blocks empty", #collector.blocks() == 0)
    check("local blocks = 2", #collector.local_blocks() == 2,
        "got " .. tostring(#collector.local_blocks()))
    local lb = collector.local_blocks()[1]
    collector.on_response(lb, { 1 }, 0)
    local v = point_store.get(lb.points[1].pid)
    check("local io dispatch ok", v == 1, "got " .. tostring(v))
end

print("")
if fail == 0 then print(string.format("===== ALL PASS: %d/%d =====", pass, pass))
else
    print(string.format("===== RESULT: %d passed, %d FAILED =====", pass, fail))
    if os and os.exit then os.exit(1) end
end
