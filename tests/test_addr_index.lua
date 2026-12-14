--[[
@file    tests/test_addr_index.lua
@summary addr_index 的单元测试（PC 端 Lua 5.3+ 运行）
@usage   在工程根目录执行：lua tests/test_addr_index.lua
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

local schema = require "point_schema"
local addr_index = require "addr_index"

local pass, fail = 0, 0
local failures = {}
local function check(name, cond, detail)
    if cond then pass = pass + 1; print("[PASS] " .. name)
    else fail = fail + 1; failures[#failures + 1] = name
        print("[FAIL] " .. name .. (detail and ("  -> " .. detail) or "")) end
end

local REAL = require "strategy_registry"

-- 构建 model（经 step2 校验）
local function build_model(raw)
    local m, err = schema.load(raw, { strategies = REAL })
    if not m then error("schema load failed: " .. tostring(err)) end
    return m
end

-- 常用：数字 base + 单点视图
local function tpl_num_base(points, extra)
    local t = { meta = { up_base = 6400 }, points = points }
    for k, v in pairs(extra or {}) do t.meta[k] = v end
    return t
end

local function ok_build(name, raw, opts, fn)
    local m = build_model(raw)
    local idx, err = addr_index.build(m, opts)
    check(name, idx ~= nil, err)
    if idx and fn then fn(idx) end
    return idx
end

local function bad_build(name, raw, opts, rule)
    local m = build_model(raw)
    local idx, err = addr_index.build(m, opts)
    local ok = idx == nil and err ~= nil and err:find(rule)
    check(name, ok, idx ~= nil and "应拒绝但通过" or (err and ("err=" .. err .. " 不含 " .. rule)))
end

local function one_point(id, addr, typ, xtra)
    local dl = { dev = 1, fc = 3, addr = addr, type = typ or "u16", rw = "r" }
    for k, v in pairs(xtra or {}) do dl[k] = v end
    return { id = id, downlink = dl }
end

-- ============================================================
-- 1. 数字 base + meter_index
-- ============================================================
do
    local raw = tpl_num_base({
        { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
          views = { { reg_type = 3, addr = 0, type = "u16", dir = "r" } } },
    })
    ok_build("num base: meter_index=1 -> 6400", raw, { meter_index = 1, default_up_dev = 1 },
        function(idx)
            check("lookup(1,3,6400) hit", idx.lookup(1, 3, 6400) ~= nil)
            check("lookup(1,3,6401) miss", idx.lookup(1, 3, 6401) == nil)
            local e = idx.lookup(1, 3, 6400)
            check("entry.point_id=a", e and e.point_id == "a")
            check("entry.member_index=0", e and e.member_index == 0)
        end)
    ok_build("num base: meter_index=2 -> 6500", raw, { meter_index = 2, default_up_dev = 1 },
        function(idx)
            check("lookup(1,3,6500) hit", idx.lookup(1, 3, 6500) ~= nil)
            check("lookup(1,3,6400) miss after shift", idx.lookup(1, 3, 6400) == nil)
        end)
    ok_build("num base: stride=50 meter_index=2 -> 6450", raw,
        { meter_index = 2, default_up_dev = 1, stride = 50 },
        function(idx)
            check("lookup(1,3,6450) hit", idx.lookup(1, 3, 6450) ~= nil)
        end)
end

-- ============================================================
-- 2. 按区 base
-- ============================================================
do
    local raw = {
        meta = { up_base = { ["do"] = 0, ["di"] = 0, ["ai"] = 0, ["ao"] = 1600 } },
        points = {
            { id = "di1", downlink = { dev = 1, fc = 2, addr = 0, type = "bool", rw = "r" },
              views = { { reg_type = 2, addr = 0, type = "bool", dir = "r" } } },
            { id = "ao1", downlink = { dev = 1, fc = 3, addr = 6400, type = "i16", rw = "rw" },
              views = { { reg_type = 3, addr = 4, type = "i16", dir = "rw" } } },
            { id = "ai1", downlink = { dev = 1, fc = 4, addr = 768, type = "u16", rw = "r" },
              views = { { reg_type = 4, addr = 8, type = "u16", dir = "r" } } },
        },
    }
    ok_build("zone base: di PDU 0", raw, { meter_index = 1, default_up_dev = 1 },
        function(idx)
            check("di addr 0 mapped", idx.lookup(1, 2, 0) ~= nil)
            check("ao addr 1604 mapped", idx.lookup(1, 3, 1604) ~= nil)
            check("ai addr 8 mapped", idx.lookup(1, 4, 8) ~= nil)
        end)
    bad_build("zone base: missing ao key rejected", {
        meta = { up_base = { ["do"] = 0, ["di"] = 0, ["ai"] = 0 } },
        points = {
            { id = "ao1", downlink = { dev = 1, fc = 3, addr = 1, type = "i16", rw = "r" },
              views = { { reg_type = 3, addr = 4, type = "i16", dir = "r" } } },
        },
    }, { meter_index = 1, default_up_dev = 1 }, "rule12")
end

-- ============================================================
-- 3. 多寄存器展开 member_index
-- ============================================================
do
    local raw = tpl_num_base({
        { id = "u32p", downlink = { dev = 1, fc = 3, addr = 1, type = "u32", rw = "r" },
          views = { { reg_type = 3, addr = 10, type = "u32", dir = "r" } } },
    })
    ok_build("u32 view expands to 2 entries", raw, { meter_index = 1, default_up_dev = 1 },
        function(idx)
            local e0 = idx.lookup(1, 3, 6410)
            local e1 = idx.lookup(1, 3, 6411)
            check("6410 member_index=0", e0 and e0.member_index == 0)
            check("6411 member_index=1", e1 and e1.member_index == 1)
            check("same view object", e0 and e1 and e0.view == e1.view)
            check("entry_count=2", idx.entry_count == 2, "got " .. tostring(idx.entry_count))
        end)
end

-- ============================================================
-- 4. rule10 参数越界
-- ============================================================
do
    local raw = tpl_num_base({ one_point("a", 1) })
    bad_build("rule10: meter_index=0", raw, { meter_index = 0, default_up_dev = 1 }, "rule10")
    bad_build("rule10: meter_index=33", raw, { meter_index = 33, default_up_dev = 1 }, "rule10")
    bad_build("rule10: default_up_dev=0", raw, { meter_index = 1, default_up_dev = 0 }, "rule10")
    bad_build("rule10: default_up_dev=248", raw, { meter_index = 1, default_up_dev = 248 }, "rule10")
end
do
    local raw = tpl_num_base({
        { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
          views = { { up_dev = 248, reg_type = 3, addr = 0, type = "u16", dir = "r" } } },
    })
    bad_build("rule10: view up_dev=248", raw, { meter_index = 1, default_up_dev = 1 }, "rule10")
end

-- ============================================================
-- 5. rule12 地址越界 / 0 号地址合法
-- ============================================================
do
    local raw = {
        meta = { up_base = 65535 },
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u32", rw = "r" },
              views = { { reg_type = 3, addr = 0, type = "u32", dir = "r" } } },
        },
    }
    bad_build("rule12: 65535+1 overflow rejected", raw, { meter_index = 1, default_up_dev = 1 }, "rule12")
end
do
    local raw = {
        meta = { up_base = 0 },
        points = {
            { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
              views = { { reg_type = 3, addr = 0, type = "u16", dir = "r" } } },
        },
    }
    ok_build("rule12: address 0 allowed", raw, { meter_index = 1, default_up_dev = 1 },
        function(idx)
            check("lookup(1,3,0) hit", idx.lookup(1, 3, 0) ~= nil)
        end)
end

-- ============================================================
-- 6. 显式 up_dev 覆盖默认
-- ============================================================
do
    local raw = tpl_num_base({
        { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
          views = { { up_dev = 5, reg_type = 3, addr = 0, type = "u16", dir = "r" } } },
    })
    ok_build("explicit up_dev=5", raw, { meter_index = 1, default_up_dev = 1 },
        function(idx)
            check("lookup(5,3,6400) hit", idx.lookup(5, 3, 6400) ~= nil)
            check("lookup(1,3,6400) miss", idx.lookup(1, 3, 6400) == nil)
        end)
end

-- ============================================================
-- 7. 展开后重叠（显式 up_dev 与默认值合并后重叠）
-- ============================================================
do
    local raw = tpl_num_base({
        { id = "a", downlink = { dev = 1, fc = 3, addr = 1, type = "u16", rw = "r" },
          views = { { up_dev = 1, reg_type = 3, addr = 10, type = "u16", dir = "r" } } },
        { id = "b", downlink = { dev = 1, fc = 3, addr = 2, type = "u16", rw = "r" },
          views = { { reg_type = 3, addr = 10, type = "u16", dir = "r" } } },
    })
    bad_build("rule9: post-expand overlap (explicit vs default)", raw,
        { meter_index = 1, default_up_dev = 1 }, "rule9")
end

-- ============================================================
-- 8. resolve：读
-- ============================================================
do
    local raw = tpl_num_base({
        { id = "u32p", downlink = { dev = 1, fc = 3, addr = 1, type = "u32", rw = "r" },
          views = { { reg_type = 3, addr = 10, type = "u32", dir = "r" } } },
        { id = "u16a", downlink = { dev = 1, fc = 3, addr = 5, type = "u16", rw = "r" },
          views = { { reg_type = 3, addr = 20, type = "u16", dir = "r" } } },
        { id = "u16b", downlink = { dev = 1, fc = 3, addr = 6, type = "u16", rw = "r" },
          views = { { reg_type = 3, addr = 21, type = "u16", dir = "r" } } },
    })
    ok_build("resolve read cases", raw, { meter_index = 1, default_up_dev = 1 },
        function(idx)
            local list = idx.resolve(1, 3, 6410, 2, "r")
            check("read qty=2 same view ok", list ~= nil and #list == 2)
            local list1 = idx.resolve(1, 3, 6410, 1, "r")
            check("read qty=1 partial of u32 ok", list1 ~= nil and #list1 == 1)
            local l2, reason = idx.resolve(1, 3, 6420, 2, "r")
            check("read qty=2 across two views -> split", l2 == nil and reason == "split",
                "reason=" .. tostring(reason))
            local l3, r3 = idx.resolve(1, 3, 9999, 1, "r")
            check("read unmapped -> unmapped", l3 == nil and r3 == "unmapped", "reason=" .. tostring(r3))
        end)
end

-- ============================================================
-- 9. resolve：写方向
-- ============================================================
do
    local raw = tpl_num_base({
        -- 可写 2 寄存器视图（f32 → 下行 i16? 用 u32 简单点）
        { id = "w32", downlink = { dev = 1, fc = 3, addr = 1, type = "u32", rw = "rw" },
          views = { { reg_type = 3, addr = 10, type = "u32", dir = "rw" } } },
        -- 只读视图
        { id = "r16", downlink = { dev = 1, fc = 3, addr = 5, type = "u16", rw = "r" },
          views = { { reg_type = 3, addr = 20, type = "u16", dir = "r" } } },
        -- 只写视图（下行只写寄存器）
        { id = "wonly", downlink = { dev = 1, fc = 3, addr = 6, type = "u16", rw = "w" },
          views = { { reg_type = 3, addr = 22, type = "u16", dir = "w" } } },
    })
    ok_build("resolve write cases", raw, { meter_index = 1, default_up_dev = 1 },
        function(idx)
            local lw = idx.resolve(1, 3, 6410, 2, "w")
            check("write full view ok", lw ~= nil and #lw == 2)
            local lp, rp = idx.resolve(1, 3, 6410, 1, "w")
            check("write partial -> partial_write", lp == nil and rp == "partial_write",
                "reason=" .. tostring(rp))
            local lr, rr = idx.resolve(1, 3, 6420, 1, "w")
            check("write to read-only -> readonly", lr == nil and rr == "readonly",
                "reason=" .. tostring(rr))
            local lwo, rwo = idx.resolve(1, 3, 6422, 1, "r")
            check("read write-only -> writeonly", lwo == nil and rwo == "writeonly",
                "reason=" .. tostring(rwo))
            local lw2 = idx.resolve(1, 3, 6422, 1, "w")
            check("write to write-only ok", lw2 ~= nil and #lw2 == 1)
        end)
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
