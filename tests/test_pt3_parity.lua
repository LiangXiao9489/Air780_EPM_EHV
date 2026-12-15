--[[
@file    tests/test_pt3_parity.lua
@summary 3 号点表迁移一致性验证：新格式表 vs 旧 EPM_TABLES[3] 金标准
@usage   在工程根目录执行：lua tests/test_pt3_parity.lua

金标准（GOLDEN）逐项抄自已废弃的旧点表（原 point_table.lua 中的 EPM_TABLES[3]），
任何一项不一致都说明迁移引入了回归。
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

if not log then
    log = { info = function() end, warn = function() end, error = function() end }
end

local codec = require "mb_codec"
local schema = require "point_schema"
local addr_index = require "addr_index"
local point_store = require "point_store"
local uplink_read = require "uplink_read"
local registry = require "strategy_registry"
local PT3 = require "pt3_xian_meter"

local pass, fail = 0, 0
local failures = {}
local function check(name, cond, detail)
    if cond then pass = pass + 1; print("[PASS] " .. name)
    else fail = fail + 1; failures[#failures + 1] = name
        print("[FAIL] " .. name .. (detail and ("  -> " .. detail) or "")) end
end

-- ============================================================
-- 金标准：{ tag, s_addr, data_type, reg_count, n_addr(或 nil) }
-- ============================================================
local GOLDEN = {
    { "ua", 0x00, "u16", 1 }, { "ub", 0x01, "u16", 1 }, { "uc", 0x02, "u16", 1 },
    { "ia", 0x03, "u16", 1 }, { "ib", 0x04, "u16", 1 }, { "ic", 0x05, "u16", 1 },
    { "in", 0x06, "u16", 1 },
    { "p",  0x07, "i16", 1 }, { "pa", 0x08, "i16", 1 }, { "pb", 0x09, "i16", 1 },
    { "pc", 0x0A, "i16", 1 }, { "q",  0x0B, "i16", 1 }, { "qa", 0x0C, "i16", 1 },
    { "qb", 0x0D, "i16", 1 }, { "qc", 0x0E, "i16", 1 }, { "s",  0x0F, "i16", 1 },
    { "sa", 0x10, "i16", 1 }, { "sb", 0x11, "i16", 1 }, { "sc", 0x12, "i16", 1 },
    { "pf", 0x13, "i16", 1 }, { "pfa", 0x14, "i16", 1 }, { "pfb", 0x15, "i16", 1 },
    { "pfc", 0x16, "i16", 1 },
    { "uab", 0x17, "u16", 1 }, { "ubc", 0x18, "u16", 1 }, { "uca", 0x19, "u16", 1 },
    { "fa", 0x1A, "u16", 1 }, { "fb", 0x1B, "u16", 1 }, { "fc", 0x1C, "u16", 1 },
    { "energy_forward_active", 0x1D, "u32", 2, 0 },
    { "energy_reverse_active", 0x1F, "u32", 2, 2 },
    { "energy_forward_reactive", 0x21, "u32", 2 },
    { "energy_reverse_reactive", 0x23, "u32", 2 },
    { "pt", 0x27, "u16", 1 }, { "ct", 0x28, "u16", 1 },
    { "p_forward", nil, nil, nil, 4 },
    { "p_reverse", nil, nil, nil, 6 },
}

-- ============================================================
-- 1. 加载与结构
-- ============================================================
local model, err = schema.load(PT3, { strategies = registry })
check("schema.load 通过", model ~= nil, err)
if not model then
    print("FATAL: 点表校验失败，后续用例跳过")
else

    check("点位总数 = 37", #model.points == 37, "got " .. tostring(#model.points))
    check("有下行绑定的点 = 35", #model.downlinks == 35, "got " .. tostring(#model.downlinks))
    check("上行视图数 = 4", #model.views == 4, "got " .. tostring(#model.views))

    -- 顺序与旧表一致（MQTT 上报顺序依赖）
    local order_ok = true
    for i = 1, #GOLDEN do
        if model.points[i].id ~= GOLDEN[i][1] then
            order_ok = false
            check("顺序第 " .. i .. " 项应为 " .. GOLDEN[i][1], false,
                "实际=" .. tostring(model.points[i].id))
            break
        end
    end
    check("点位顺序与旧表完全一致", order_ok)

    -- ============================================================
    -- 2. 下行逐项对照
    -- ============================================================
    local dl_ok, dl_bad = 0, nil
    for _, g in ipairs(GOLDEN) do
        local tag, s_addr, dtype, count = g[1], g[2], g[3], g[4]
        local p = model.by_id[tag]
        if s_addr ~= nil then
            local d = p and p.downlink
            if not d then
                dl_bad = tag .. " 缺少 downlink"
                break
            end
            if d.dev ~= 1 or d.fc ~= 3 or d.addr ~= s_addr
                or d.type ~= dtype or d.count ~= count then
                dl_bad = string.format("%s 期望 dev1/fc3/0x%02X/%s/%d，实际 dev%s/fc%s/0x%X/%s/%s",
                    tag, s_addr, dtype, count, tostring(d.dev), tostring(d.fc),
                    d.addr or -1, tostring(d.type), tostring(d.count))
                break
            end
            dl_ok = dl_ok + 1
        end
    end
    check("35 个下行点地址/类型/字数全部一致", dl_bad == nil and dl_ok == 35,
        dl_bad or ("ok=" .. dl_ok))

    -- ============================================================
    -- 3. 上行地址展开（meter_index=1）
    -- ============================================================
    local idx, ierr = addr_index.build(model, { meter_index = 1, default_up_dev = 1 })
    check("addr_index 构建成功", idx ~= nil, ierr)
    if idx then
        check("上行映射条目 = 8（4 视图 × 2 寄存器）", idx.entry_count == 8,
            "got " .. tostring(idx.entry_count))

        local map_ok, map_bad = true, nil
        for _, g in ipairs(GOLDEN) do
            local tag, n_addr = g[1], g[5]
            if n_addr ~= nil then
                local e = idx.lookup(1, 3, 6400 + n_addr)
                if not e or e.point_id ~= tag then
                    map_ok = false
                    map_bad = tag .. " 期望 @ " .. (6400 + n_addr) ..
                        "，实际=" .. (e and e.point_id or "nil")
                    break
                end
                if e.count ~= 2 then
                    map_ok = false
                    map_bad = tag .. " 视图字数应为 2，实际 " .. tostring(e.count)
                    break
                end
                if e.type ~= "f32" then
                    map_ok = false
                    map_bad = tag .. " 上行类型应为 f32，实际 " .. tostring(e.type)
                    break
                end
            end
        end
        check("4 个上行点地址/类型全部一致", map_ok, map_bad)

        -- 仅采集点不应出现在地址索引里
        local leak = 0
        for i = 6400, 6420 do
            local e = idx.lookup(1, 3, i)
            if e and (e.point_id == "ua" or e.point_id == "pt" or e.point_id == "ct") then
                leak = leak + 1
            end
        end
        check("仅采集点不占用上行地址", leak == 0)

        -- 倍率检查
        local eE = idx.lookup(1, 3, 6400)
        check("电能倍率 k=0.8", eE and eE.view.conv.k == 0.8,
            eE and tostring(eE.view.conv.k) or "nil")
        local eP = idx.lookup(1, 3, 6404)
        check("功率倍率 k=0.08", eP and eP.view.conv.k == 0.08,
            eP and tostring(eP.view.conv.k) or "nil")

        -- meter_index=2 整体 +100
        local idx2 = addr_index.build(model, { meter_index = 2, default_up_dev = 1 })
        local e2 = idx2 and idx2.lookup(1, 3, 6500)
        check("meter_index=2 基址偏移到 6500", e2 ~= nil and e2.point_id == "energy_forward_active",
            e2 and e2.point_id or "nil")
    end

    -- ============================================================
    -- 4. 端到端数值回归（真实 pos_neg 策略）
    -- ============================================================
    local impls = registry.build_impls()
    check("pos_neg 实现已加载", impls.pos_neg ~= nil)

    if idx and impls.pos_neg then
        local ok = point_store.init(model, { strategies = impls, clock = os.time })
        check("point_store 初始化", ok == true)
        uplink_read.init(idx, point_store)

        -- 电能：raw 0x00010000 = 65536 → ×0.8 = 52428.8 kWh
        point_store.write_down("energy_forward_active", { 0x0001, 0x0000 }, 0)
        local w = uplink_read.read(1, 3, 6400, 2)
        local v = w and codec.decode("f32", w, { order = "ABCD" })
        check("电能 65536 × 0.8 = 52428.8", v ~= nil and math.abs(v - 52428.8) < 0.01,
            "got " .. tostring(v))

        -- 功率：p = 1234 W → 正向 98.72 kW，反向 0
        point_store.write_down("p", { 1234 }, 0)
        local wf = uplink_read.read(1, 3, 6404, 2)
        local vf = wf and codec.decode("f32", wf, { order = "ABCD" })
        check("正向功率 1234 × 0.08 = 98.72", vf ~= nil and math.abs(vf - 98.72) < 0.001,
            "got " .. tostring(vf))
        local wr = uplink_read.read(1, 3, 6406, 2)
        local vr = wr and codec.decode("f32", wr, { order = "ABCD" })
        check("反向功率(正向时) = 0", vr ~= nil and vr == 0, "got " .. tostring(vr))

        -- 倒送：p = -1234 → 反向 98.72，正向 0
        point_store.write_down("p", { 0xFB2E }, 0)   -- -1234
        local vf2 = codec.decode("f32", uplink_read.read(1, 3, 6404, 2), { order = "ABCD" })
        local vr2 = codec.decode("f32", uplink_read.read(1, 3, 6406, 2), { order = "ABCD" })
        check("倒送时正向 = 0", vf2 == 0, "got " .. tostring(vf2))
        check("倒送时反向 = 98.72", vr2 ~= nil and math.abs(vr2 - 98.72) < 0.001,
            "got " .. tostring(vr2))

        -- 饱和：p = -32768（补码 0x8000）→ 反向 32767 × 0.08 = 2621.36
        point_store.write_down("p", { 0x8000 }, 0)
        local vr3 = codec.decode("f32", uplink_read.read(1, 3, 6406, 2), { order = "ABCD" })
        check("p=-32768 饱和到 32767 → 2621.36",
            vr3 ~= nil and math.abs(vr3 - 2621.36) < 0.01, "got " .. tostring(vr3))

        -- MQTT 侧语义值：i16 符号正确（-1234）
        point_store.write_down("p", { 0xFB2E }, 0)
        local pv = point_store.get("p")
        check("MQTT 读 p = -1234（i16 符号）", pv == -1234, "got " .. tostring(pv))
    end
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
