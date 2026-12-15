--[[
@file    tests/test_point_schema.lua
@summary point_schema 的单元测试（PC 端 Lua 5.3+ 运行）
@usage   在工程根目录执行：lua tests/test_point_schema.lua
]]
-- 路径自举：模拟 LuatOS 递归 require，让 require "mb_codec"/"point_schema"/"strategy_registry"
-- 能分别找到 codec/mb_codec.lua、data/point_schema.lua、strategies/strategy_registry.lua
if package and package.path then
    local arg0 = (arg and arg[0]) or ""
    local here = arg0:match("^(.*)[/\\][^/\\]+$")   -- 本脚本所在目录
    local root = (here and here:match("^(.*)[/\\][^/\\]+$")) or "."  -- 工程根
    local dirs = { root, root .. "/codec", root .. "/data", root .. "/strategies",
                   root .. "/modbus", root .. "/board", root .. "/local_io",
                   root .. "/device", root .. "/wireless/mqtt/protocol" }
    local p = {}
    for _, d in ipairs(dirs) do
        p[#p + 1] = d .. "/?.lua"
        p[#p + 1] = d .. "/?/init.lua"
    end
    package.path = table.concat(p, ";") .. ";" .. package.path
end

local schema = require "point_schema"

local pass, fail = 0, 0
local failures = {}
local function check(name, cond, detail)
    if cond then pass = pass + 1; print("[PASS] " .. name)
    else fail = fail + 1; failures[#failures + 1] = name
        print("[FAIL] " .. name .. (detail and ("  -> " .. detail) or "")) end
end

-- 构造一个默认合法的点表
local function base()
    return {
        meta = { up_base = 6400 },
        points = {
            { id = "src",   downlink = { dev = 1, fc = 3, addr = 0x00, type = "u16", rw = "r" } },
            { id = "src_w", downlink = { dev = 1, fc = 3, addr = 0x01, type = "u16", rw = "rw" } },
            { id = "derived_r", from = "src",
              views = { { reg_type = 3, addr = 10, type = "u16", dir = "r" } } },
            { id = "derived_w", from = "src_w",
              views = { { reg_type = 3, addr = 12, type = "u16", dir = "rw" } } },
            { id = "p",     downlink = { dev = 1, fc = 3, addr = 0x07, type = "i16", rw = "r" } },
            { id = "p_fwd", from = "p", strategy = "pos_neg", args = { mode = "pos" },
              views = { { reg_type = 3, addr = 20, type = "u32", dir = "r" } } },
        },
    }
end

-- mock 策略清单（用于测试可逆策略，无需实现函数体）
local function mock_reg(t)
    local r = { list = t or {} }
    function r.is_registered(name) return r.list[name] ~= nil end
    function r.is_invertible(name) local s = r.list[name]; return s ~= nil and s.invertible == true end
    return r
end
local REAL = require "strategy_registry"

local function expect_accept(name, tbl, reg)
    local m, err = schema.load(tbl, { strategies = reg })
    check(name, m ~= nil and err == nil, err and ("unexpected reject: " .. err) or nil)
    return m
end
local function expect_reject(name, tbl, rule, reg)
    local m, err = schema.load(tbl, { strategies = reg })
    local ok = m == nil and err ~= nil and err:find(rule)
    check(name, ok, m ~= nil and "应拒绝但通过" or (err and ("err=" .. err .. " 不含 " .. rule)))
end

-- ===== 合法路径 =====
expect_accept("happy: base table accepted", base(), REAL)

-- 完整表3 风格（含 f32 视图、conv、from+strategy）
do
    local t = {
        meta = { up_base = 6400, slave_dev = { 1 } },
        points = {
            { id = "p", downlink = { dev = 1, fc = 3, addr = 0x07, type = "i16", rw = "r" } },
            { id = "energy_forward_active",
              downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", order = "ABCD", rw = "r" },
              views = { { reg_type = 3, addr = 0, type = "f32", dir = "r", conv = { k = 0.8 } } } },
            { id = "p_forward", from = "p", strategy = "pos_neg", args = { mode = "pos", max = 32767 },
              views = { { reg_type = 3, addr = 4, type = "f32", dir = "r", conv = { k = 0.08 } } } },
            { id = "p_reverse", from = "p", strategy = "pos_neg", args = { mode = "neg", max = 32767 },
              views = { { reg_type = 3, addr = 6, type = "f32", dir = "r", conv = { k = 0.08 } } } },
        },
    }
    expect_accept("happy: table3 style accepted", t, REAL)
end

-- local_gpio: DI ch1(r) 与 DO ch1(rw) 同 ch 不同方向，应共存
do
    local t = {
        points = {
            { id = "di1", downlink = { kind = "local_gpio", ch = 1, type = "bool", rw = "r" },
              views = { { reg_type = 2, addr = 0, type = "bool", dir = "r" } } },
            { id = "do1", downlink = { kind = "local_gpio", ch = 1, type = "bool", rw = "rw" },
              views = { { reg_type = 1, addr = 0, type = "bool", dir = "rw" } } },
        },
    }
    expect_accept("happy: local_gpio DI/DO same ch diff dir", t, REAL)
end

-- count 自动推导：输出模型里 view.count / downlink.count 正确
do
    local m = expect_accept("count derived in model", base(), REAL)
    if m then
        local f = nil
        for _, v in ipairs(m.views) do
            if v.point_id == "p_fwd" then f = v end
        end
        check("p_fwd view.count=2 (u32)", f and f.count == 2, f and ("count=" .. tostring(f.count)))
        local d = nil
        for _, dl in ipairs(m.downlinks) do
            if dl.point_id == "p" then d = dl end
        end
        check("p downlink.count=1 (i16)", d and d.count == 1)
    end
end

-- writable 传播：identity from 可写源 → 视图可写；from 只读源 → 不可写
do
    local m = expect_accept("writable propagation", base(), REAL)
    if m then
        check("derived_w writable=true", m.by_id.derived_w.writable == true)
        check("derived_r writable=false", m.by_id.derived_r.writable == false)
        check("p_fwd writable=false (pos_neg not invertible)", m.by_id.p_fwd.writable == false)
    end
end

-- ===== rule1: id 重复 =====
do
    local t = base()
    table.insert(t.points, { id = "src", downlink = { dev = 1, fc = 3, addr = 0x99, type = "u16", rw = "r" } })
    expect_reject("rule1: duplicate id", t, "rule1", REAL)
end
do
    local t = base(); t.points[1].id = nil
    expect_reject("rule1: missing id", t, "缺少", REAL)  -- 缺 id 的错误文案
end

-- ===== rule2: 值源 =====
do
    local t = { points = { { id = "a" } } }
    expect_reject("rule2: no source", t, "rule2", REAL)
end
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" }, from = "b" },
                            { id = "b", downlink = { dev = 1, fc = 3, addr = 2, type = "u16", rw = "r" } } } }
    expect_reject("rule2: both downlink and from", t, "rule2", REAL)
end
do
    local t = { points = { { id = "a", strategy = "pos_neg", args = {} } } }
    expect_reject("rule2: strategy without from", t, "rule2", REAL)
end

-- ===== rule3: 类型不支持 =====
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u64", rw = "r" } } } }
    expect_reject("rule3: downlink u64", t, "rule3", REAL)
end
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
                             views = { { reg_type = 3, addr = 0, type = "string", dir = "r" } } } } }
    expect_reject("rule3: view string", t, "rule3", REAL)
end

-- ===== rule4: downlink 字段 =====
do
    local t = { points = { { id = "a", downlink = { fc = 3, addr = 1, type = "u16", rw = "r" } } } }
    expect_reject("rule4: modbus missing dev", t, "rule4", REAL)
end
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, type = "u16", rw = "r" } } } }
    expect_reject("rule4: modbus missing addr", t, "rule4", REAL)
end
do
    local t = { points = { { id = "a", downlink = { kind = "local_gpio", type = "bool", rw = "r" } } } }
    expect_reject("rule4: local_gpio missing ch", t, "rule4", REAL)
end
do
    local t = { points = { { id = "a", downlink = { kind = "can", dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" } } } }
    expect_reject("rule4: bad kind", t, "rule4", REAL)
end
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "x" } } } }
    expect_reject("rule4: bad rw", t, "rule4", REAL)
end

-- ===== rule5: view 字段 =====
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
                             views = { { reg_type = 5, addr = 0, type = "u16", dir = "r" } } } } }
    expect_reject("rule5: bad reg_type", t, "rule5", REAL)
end
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
                             views = { { reg_type = 3, addr = 0, type = "u16", dir = "x" } } } } }
    expect_reject("rule5: bad dir", t, "rule5", REAL)
end
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
                             views = { { reg_type = 3, type = "u16", dir = "r" } } } } }
    expect_reject("rule5: missing addr", t, "rule5", REAL)
end

-- ===== rule6: from 引用与环 =====
do
    local t = { points = { { id = "a", from = "ghost" } } }
    expect_reject("rule6: from missing target", t, "rule6", REAL)
end
do
    local t = { points = { { id = "a", from = "b" }, { id = "b", from = "a" } } }
    expect_reject("rule6: cycle a->b->a", t, "rule6", REAL)
end
do
    local t = { points = { { id = "a", from = "a" } } }
    expect_reject("rule6: self ref", t, "rule6", REAL)
end

-- ===== rule7: 策略注册 =====
do
    local t = { points = { { id = "src", downlink = { dev = 1, fc = 3, addr = 1, type = "i16", rw = "r" } },
                             { id = "a", from = "src", strategy = "unknown_strat", args = {} } } }
    expect_reject("rule7: unknown strategy", t, "rule7", REAL)
end

-- ===== rule8: dir 含 w 的可逆性 =====
-- pos_neg 不可逆：dir=r 可，dir=rw 拒
do
    local t = { points = { { id = "p", downlink = { dev = 1, fc = 3, addr = 1, type = "i16", rw = "rw" } },
                             { id = "pf", from = "p", strategy = "pos_neg", args = { mode = "pos" },
                               views = { { reg_type = 3, addr = 0, type = "u32", dir = "rw" } } } } }
    expect_reject("rule8: pos_neg dir=rw rejected", t, "rule8", REAL)
end
-- identity(from, 无策略) 可逆：源可写 + dir=rw 接受
do
    local t = { points = { { id = "p", downlink = { dev = 1, fc = 3, addr = 1, type = "i16", rw = "rw" } },
                             { id = "p_up", from = "p",
                               views = { { reg_type = 3, addr = 0, type = "f32", dir = "rw" } } } } }
    expect_accept("rule8: identity dir=rw accepted", t, REAL)
end
-- mock 可逆策略 + 可写源 → 接受
do
    local reg = mock_reg({ my_inv = { invertible = true } })
    local t = { points = { { id = "p", downlink = { dev = 1, fc = 3, addr = 1, type = "i16", rw = "rw" } },
                             { id = "q", from = "p", strategy = "my_inv", args = {},
                               views = { { reg_type = 3, addr = 0, type = "u16", dir = "rw" } } } } }
    expect_accept("rule8: invertible strat + writable src accepted", t, reg)
end
-- mock 可逆策略 + 只读源 → 拒绝（源不可写）
do
    local reg = mock_reg({ my_inv = { invertible = true } })
    local t = { points = { { id = "p", downlink = { dev = 1, fc = 3, addr = 1, type = "i16", rw = "r" } },
                             { id = "q", from = "p", strategy = "my_inv", args = {},
                               views = { { reg_type = 3, addr = 0, type = "u16", dir = "rw" } } } } }
    expect_reject("rule8: invertible strat but read-only src rejected", t, "rule8", reg)
end
-- 只写视图 dir=w + 只读源 → 拒绝（rule8/13）
do
    local t = { points = { { id = "p", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
                             views = { { reg_type = 3, addr = 0, type = "u16", dir = "w" } } } } }
    expect_reject("rule8/13: dir=w on read-only point", t, "rule8", REAL)
end

-- ===== rule9: 视图重叠 =====
do
    local t = { points = {
        { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
          views = { { reg_type = 3, addr = 10, type = "u16", dir = "r" } } },
        { id = "b", downlink = { dev = 1, fc = 3, addr = 2, type = "u16", rw = "r" },
          views = { { reg_type = 3, addr = 10, type = "u16", dir = "r" } } },
    } }
    expect_reject("rule9: view overlap same default+reg3", t, "rule9", REAL)
end
-- 多字视图部分重叠：addr10 u32(占10,11) 与 addr11 u16
do
    local t = { points = {
        { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u32", rw = "r" },
          views = { { reg_type = 3, addr = 10, type = "u32", dir = "r" } } },
        { id = "b", downlink = { dev = 1, fc = 3, addr = 3, type = "u16", rw = "r" },
          views = { { reg_type = 3, addr = 11, type = "u16", dir = "r" } } },
    } }
    expect_reject("rule9: multi-register partial overlap", t, "rule9", REAL)
end
-- 不同 up_dev 不重叠 → 接受
do
    local t = { points = {
        { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
          views = { { up_dev = 1, reg_type = 3, addr = 10, type = "u16", dir = "r" } } },
        { id = "b", downlink = { dev = 1, fc = 3, addr = 2, type = "u16", rw = "r" },
          views = { { up_dev = 2, reg_type = 3, addr = 10, type = "u16", dir = "r" } } },
    } }
    expect_accept("rule9: diff up_dev no overlap", t, REAL)
end

-- ===== rule11: 下行重叠 =====
do
    local t = { points = {
        { id = "a", downlink = { dev = 1, fc = 3, addr = 0x10, type = "u16", rw = "r" } },
        { id = "b", downlink = { dev = 1, fc = 3, addr = 0x10, type = "u16", rw = "r" } },
    } }
    expect_reject("rule11: modbus downlink overlap", t, "rule11", REAL)
end
-- 不同 fc 不重叠
do
    local t = { points = {
        { id = "a", downlink = { dev = 1, fc = 3, addr = 0x10, type = "u16", rw = "r" } },
        { id = "b", downlink = { dev = 1, fc = 4, addr = 0x10, type = "u16", rw = "r" } },
    } }
    expect_accept("rule11: diff fc no overlap", t, REAL)
end

-- ===== rule14: 显式 count 不一致 =====
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
                             views = { { reg_type = 3, addr = 0, type = "u32", count = 1, dir = "r" } } } } }
    expect_reject("rule14: view count mismatch type", t, "rule14", REAL)
end
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u32", count = 9, rw = "r" } } } }
    expect_reject("rule14: downlink count mismatch type", t, "rule14", REAL)
end
-- 显式 count 正确 → 接受
do
    local t = { points = { { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u32", count = 2, rw = "r" },
                             views = { { reg_type = 3, addr = 0, type = "u32", count = 2, dir = "r" } } } } }
    expect_accept("rule14: explicit count correct accepted", t, REAL)
end

-- 顶层结构错误
expect_reject("top: raw not table", "not a table", "不是 table", REAL)
expect_reject("top: empty points", { points = {} }, "points", REAL)

-- ===== rule15: meta.up_dev_id（MQTT 设备号，与下行 dev 解耦）=====
do
    local t = base()
    local m = expect_accept("rule15: 未声明 up_dev_id 接受", t, REAL)
    check("rule15: 缺省一律补 1（不回退 downlink.dev）",
          m and m.meta.up_dev_id == 1, m and tostring(m.meta.up_dev_id))

    local t2 = base(); t2.meta.up_dev_id = 7
    local m2 = expect_accept("rule15: meta 声明 7 接受", t2, REAL)
    check("rule15: meta 值被保留", m2 and m2.meta.up_dev_id == 7, m2 and tostring(m2.meta.up_dev_id))

    -- 单点覆盖（一网关多设备）：不同 dev 各自声明，保留到 model.points
    local t3 = {
        meta = { up_base = 6400 },
        points = {
            { id = "x", up_dev_id = 3, downlink = { dev = 1, fc = 3, addr = 0x00, type = "u16", rw = "r" } },
            { id = "y", up_dev_id = 4, downlink = { dev = 2, fc = 3, addr = 0x00, type = "u16", rw = "r" } },
        },
    }
    local m3 = expect_accept("rule15: 单点 up_dev_id 接受", t3, REAL)
    check("rule15: 单点值保留", m3 and m3.by_id["x"].up_dev_id == 3
          and m3.by_id["y"].up_dev_id == 4)

    for _, bad in ipairs({ 0, 248, -1, 1.5, "1" }) do
        local tb = base(); tb.meta.up_dev_id = bad
        expect_reject("rule15: meta.up_dev_id=" .. tostring(bad) .. " 拒绝", tb, "rule15", REAL)

        local tp = base(); tp.points[1].up_dev_id = bad
        expect_reject("rule15: point.up_dev_id=" .. tostring(bad) .. " 拒绝", tp, "rule15", REAL)
    end
end

-- ===== rule16: 多设备表必须逐点声明 up_dev_id =====
do
    local function two_devs()
        return {
            meta = { up_base = 6400 },
            points = {
                { id = "a", downlink = { dev = 1, fc = 3, addr = 0x00, type = "u16", rw = "r" } },
                { id = "b", downlink = { dev = 2, fc = 3, addr = 0x00, type = "u16", rw = "r" } },
            },
        }
    end

    -- 两个不同 dev 且都没写 up_dev_id → 拒绝（否则会被挤到同一个 MQTT 设备号）
    expect_reject("rule16: 多 dev 未声明 up_dev_id 拒绝", two_devs(), "rule16", REAL)

    -- 只给其中一个写也不够
    local t2 = two_devs(); t2.points[1].up_dev_id = 1
    expect_reject("rule16: 只声明一半也拒绝", t2, "rule16", REAL)

    -- 两个都声明 → 接受
    local t3 = two_devs(); t3.points[1].up_dev_id = 1; t3.points[2].up_dev_id = 2
    local m3 = expect_accept("rule16: 逐点声明后接受", t3, REAL)
    check("rule16: 两台的 MQTT 号各自保留",
          m3 and m3.by_id["a"].up_dev_id == 1 and m3.by_id["b"].up_dev_id == 2)

    -- 单设备表（同一个 dev）无需逐点声明
    local t4 = base()
    local m4 = expect_accept("rule16: 单 dev 表无需逐点声明", t4, REAL)
    check("rule16: 单 dev 表 meta 默认 1", m4 and m4.meta.up_dev_id == 1)

    -- 同一个 dev 的两个点位声明了不同 up_dev_id → 自相矛盾，拒绝
    local t5 = {
        meta = { up_base = 6400 },
        points = {
            { id = "x", up_dev_id = 1, downlink = { dev = 1, fc = 3, addr = 0x00, type = "u16", rw = "r" } },
            { id = "y", up_dev_id = 2, downlink = { dev = 1, fc = 3, addr = 0x01, type = "u16", rw = "r" } },
        },
    }
    expect_reject("rule16: 同一 dev 声明不一致的 up_dev_id 拒绝", t5, "rule16", REAL)
end

-- ===== 汇总 =====
print("")
if fail == 0 then
    print(string.format("===== ALL PASS: %d/%d =====", pass, pass))
else
    print(string.format("===== RESULT: %d passed, %d FAILED =====", pass, fail))
    for i = 1, #failures do print("  - " .. failures[i]) end
    if os and os.exit then os.exit(1) end
end
