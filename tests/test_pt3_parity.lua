--[[
@file    tests/test_pt3_parity.lua
@summary 3 号点表迁移一致性验证：新格式表 vs 旧 EPM_TABLES[3] 金标准
@usage   在工程根目录执行：lua tests/test_pt3_parity.lua

金标准（GOLDEN）抄自旧点表（原 point_table.lua 中的 EPM_TABLES[3]）里**仍然保留**的点位。
2026.12.15 点表按上位机协议精简为 4 个上行参数（正向/反向有功电能、正向/反向有功功率），
派生源 p 保留，其余无上行视图的仅采集点（相电压/电流、分相功率、无功、视在、功率因数、
线电压、频率、正反向无功电能、PT/CT 倍率）已全部删除。
2026.12.24 现场实测功率原始值比真实值大 10 倍：采集点改名为 p_raw，新增派生点
p = p_raw × 0.1（策略 scale），p_forward / p_reverse 由 p 派生、视图不再带倍率，
使 MQTT 与 u2 的功率都是同一工程值。
因此金标准只保留下列 6 项，下行地址/类型必须与旧表逐项一致。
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
    { "p_raw",                  0x07, "i16", 1, nil },
    { "energy_forward_active",  0x1D, "u32", 2, 0   },
    { "energy_reverse_active",  0x1F, "u32", 2, 2   },
    { "p",                      nil,  nil,   nil,  nil },
    { "p_forward",              nil,  nil,   nil, 4 },
    { "p_reverse",              nil,  nil,   nil, 6 },
}

-- ============================================================
-- 1. 加载与结构
-- ============================================================
local model, err = schema.load(PT3, { strategies = registry })
check("schema.load 通过", model ~= nil, err)
if not model then
    print("FATAL: 点表校验失败，后续用例跳过")
else

    check("点位总数 = 6", #model.points == 6, "got " .. tostring(#model.points))
    check("有下行绑定的点 = 3", #model.downlinks == 3, "got " .. tostring(#model.downlinks))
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
    check("3 个下行点地址/类型/字数全部一致", dl_bad == nil and dl_ok == 3,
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

        -- 派生源 p 只有下行地址、没有上行视图，不应占用上行地址
        local leak = 0
        for i = 6400, 6420 do
            local e = idx.lookup(1, 3, i)
            if e and e.point_id == "p" then
                leak = leak + 1
            end
        end
        check("派生源 p 不占用上行地址", leak == 0)

        -- 倍率检查
        local eE = idx.lookup(1, 3, 6400)
        check("电能视图无倍率 k=1（原值）", eE and eE.view.conv.k == 1,
            eE and tostring(eE.view.conv.k) or "nil")
        local eP = idx.lookup(1, 3, 6404)
        check("功率视图无倍率 k=1（换算已在 p 的策略里）", eP and eP.view.conv.k == 1,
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
    check("scale 实现已加载", impls.scale ~= nil)

    if idx and impls.pos_neg and impls.scale then
        local ok = point_store.init(model, { strategies = impls, clock = os.time })
        check("point_store 初始化", ok == true)
        uplink_read.init(idx, point_store)

        -- 电能：raw 0x00010000 = 65536 → 原值透传 65536（现场：表显示 22095，上位机读 22095）
        point_store.write_down("energy_forward_active", { 0x0001, 0x0000 }, 0)
        local w = uplink_read.read(1, 3, 6400, 2)
        local v = w and codec.decode("f32", w, { order = "ABCD" })
        check("电能 65536 原值输出 65536", v ~= nil and math.abs(v - 65536) < 0.01,
            "got " .. tostring(v))

        -- 功率：p_raw = 1234 → 工程值 123.4；正向 123.4，反向 0
        point_store.write_down("p_raw", { 1234 }, 0)
        local wf = uplink_read.read(1, 3, 6404, 2)
        local vf = wf and codec.decode("f32", wf, { order = "ABCD" })
        check("正向功率 1234 × 0.1 = 123.4", vf ~= nil and math.abs(vf - 123.4) < 0.001,
            "got " .. tostring(vf))
        local wr = uplink_read.read(1, 3, 6406, 2)
        local vr = wr and codec.decode("f32", wr, { order = "ABCD" })
        check("反向功率(正向时) = 0", vr ~= nil and vr == 0, "got " .. tostring(vr))

        -- 倒送：p_raw = -1234 → 反向 123.4，正向 0
        point_store.write_down("p_raw", { 0xFB2E }, 0)   -- -1234
        local vf2 = codec.decode("f32", uplink_read.read(1, 3, 6404, 2), { order = "ABCD" })
        local vr2 = codec.decode("f32", uplink_read.read(1, 3, 6406, 2), { order = "ABCD" })
        check("倒送时正向 = 0", vf2 == 0, "got " .. tostring(vf2))
        check("倒送时反向 = 123.4", vr2 ~= nil and math.abs(vr2 - 123.4) < 0.001,
            "got " .. tostring(vr2))

        -- i16 下限：p_raw = -32768（补码 0x8000）→ 3276.8（工程值未达饱和上限）
        point_store.write_down("p_raw", { 0x8000 }, 0)
        local vr3 = codec.decode("f32", uplink_read.read(1, 3, 6406, 2), { order = "ABCD" })
        check("p_raw=-32768 → 反向 3276.8",
            vr3 ~= nil and math.abs(vr3 - 3276.8) < 0.01, "got " .. tostring(vr3))

        -- MQTT 侧语义值：p 已按 ×0.1 换算（-1234 → -123.4）
        point_store.write_down("p_raw", { 0xFB2E }, 0)
        local pv = point_store.get("p")
        check("MQTT 读 p = -123.4（i16 符号 + ×0.1）",
            pv ~= nil and math.abs(pv + 123.4) < 0.001, "got " .. tostring(pv))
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
