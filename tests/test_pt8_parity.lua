--[[
8 号点表（安科瑞电表）迁移对照测试
运行：lua tests/test_pt8_parity.lua
重点：
  1) 下行 10 个采集点（0x0000 电能 + 0x0037/0x0038 变比 + 0x006B 功率）与上行唯一视图的配置一致；
  2) 上行值 = 原始值 × 0.01 × PT × CT（手册算例 1234×0.01×10×20 = 2468.00 kWh）；
  3) 变比为 0 / 变比采集失败 → 0x0B，绝不按 1 静默兜底（Q15-B）。
]]
package.path = "./?.lua;./data/?.lua;./pt/?.lua;./codec/?.lua;./strategies/?.lua;" .. package.path

log = { info = function() end, warn = function() end, error = function() end }

local schema     = require "point_schema"
local collector  = require "collector"
local rt         = require "runtime_v2"
local codec      = require "mb_codec"
local registry   = require "strategy_registry"

local pass, fail = 0, 0
local function check(name, cond, detail)
    if cond then
        pass = pass + 1
        print("[PASS] " .. name)
    else
        fail = fail + 1
        print("[FAIL] " .. name .. (detail and ("  -> " .. tostring(detail)) or ""))
    end
end

-- 表 8 的 11 个点位：下行地址 / 类型 / 字数 / 上行偏移（nil = 无上行视图）
local GOLDEN = {
    { "energy_forward_raw",    0x0000, "u32", 2, nil },
    { "pt_ratio",              0x0037, "u16", 1, nil },
    { "ct_ratio",              0x0038, "u16", 1, nil },
    { "energy_forward_active", nil,    "f32", 2, 0   },
    { "power_active_total",    0x006B, "i32", 2, nil },
    { "voltage_a",             0x002E, "u16", 1, nil },
    { "current_a",             0x0031, "u16", 1, nil },
    { "power_active_a",        0x0065, "i32", 2, nil },
    { "power_active_b",        0x0067, "i32", 2, nil },
    { "power_active_c",        0x0069, "i32", 2, nil },
    { "frequency",             0x0081, "i16", 1, nil },
}

local raw = require "pt8_acrel"
-- 现场改表地址时只需改点表：下行从站地址以 downlink.dev 为准，且必须与 meta.slave_dev 声明一致
local DEV = raw.meta.slave_dev[1]
local model, err = schema.load(raw, { strategies = registry })
check("schema.load 通过", model ~= nil, err)
check("点位总数 = 11", model and #model.points == 11, model and #model.points)
check("上行视图数 = 1", model and #model.views == 1, model and #model.views)

-- ---------- 点位顺序 / 下行地址 / 上行偏移 ----------
local order_ok, addr_ok = true, true
for i, g in ipairs(GOLDEN) do
    local p = model.points[i]
    if not p or p.id ~= g[1] then order_ok = false end
    if p then
        local dl = p.downlink
        if dl then
            if dl.dev ~= DEV or dl.fc ~= 3 or dl.addr ~= g[2] or dl.type ~= g[3]
                or (dl.count or 1) ~= g[4] or dl.rw ~= "r" then
                addr_ok = false
                print("  下行不一致: " .. tostring(p.id))
            end
        elseif g[2] ~= nil then
            addr_ok = false
            print("  缺少下行: " .. tostring(p.id))
        end
        local v = p.views and p.views[1]
        local got = v and v.addr or nil
        if got ~= g[5] then
            addr_ok = false
            print("  上行不一致: " .. tostring(p.id) .. " 期望 " .. tostring(g[5]) .. " 实际 " .. tostring(got))
        end
    end
end
check("点位顺序与设计一致", order_ok)
check("11 点下行/上行配置全部一致", addr_ok)

-- ---------- meta ----------
local meta = model.meta
check("up_base = 6400（对应规约 46401）", meta.up_base == 6400, meta.up_base)
check("stride = 100（电表2/3/4 → 46501/46601/46701）", meta.stride == 100, meta.stride)
check("up_dev_id = 1（MQTT 设备号与下行地址解耦）", meta.up_dev_id == 1, meta.up_dev_id)
local ov = meta.port_override and meta.port_override.u1
check("port_override.u1 = 9600/8/1/N",
      ov and ov.baudrate == 9600 and ov.databits == 8 and ov.stopbits == 1 and ov.parity == "N",
      ov and (tostring(ov.baudrate) .. "/" .. tostring(ov.databits) .. "/" .. tostring(ov.stopbits) .. "/" .. tostring(ov.parity)))

-- ---------- 上行视图 ----------
local v = model.by_id["energy_forward_active"].views[1]
check("上行 = 保持寄存器 reg_type 3", v.reg_type == 3, v.reg_type)
check("上行 f32 / 只读 / k=0.01", v.type == "f32" and v.dir == "r" and v.conv.k == 0.01,
      tostring(v.type) .. "/" .. tostring(v.dir) .. "/" .. tostring(v.conv.k))

-- ---------- 策略登记与实现 ----------
check("策略 scale_ptct 已注册", registry.is_registered("scale_ptct") == true)
check("策略 scale_ptct 不可逆", registry.is_invertible("scale_ptct") == false)
local impls = registry.build_impls()
check("策略 scale_ptct 实现已加载", impls.scale_ptct ~= nil and type(impls.scale_ptct.forward) == "function")
check("既有策略 pos_neg 仍可用", impls.pos_neg ~= nil and impls.pos_neg.forward ~= nil)

-- ---------- 策略单元：forward 与失败码 ----------
do
    local f = impls.scale_ptct.forward
    local ok_ctx = { get = function(k) if k == "p" then return 10 else return 20 end end }
    check("forward 1234×10×20 = 246800", f(1234, { pt = "p", ct = "c" }, ok_ctx) == 246800,
          f(1234, { pt = "p", ct = "c" }, ok_ctx))
    local e1 = select(2, f(1234, { pt = "p", ct = "c" }, { get = function() return nil, 0x0B end }))
    check("forward 变比读失败 → 0x0B", e1 == 0x0B, e1)
    local e2 = select(2, f(1234, { pt = "p", ct = "c" },
        { get = function(k) if k == "p" then return 0 else return 20 end end }))
    check("forward PT=0 → 0x0B", e2 == 0x0B, e2)
    local e3 = select(2, f(1234, nil, ok_ctx))
    check("forward args 缺失 → 0x0B", e3 == 0x0B, e3)
end

-- ---------- 装配与轮询块 ----------
local ok, e2 = rt.init(raw, { meter_index = 1, up_slave_addr = 1, clock = os.time })
check("runtime 装配成功", ok == true, e2)

local blocks = collector.blocks()
local addresses = {0,46,49,55,56,101,103,105,107,129}
local qty = {2,1,1,1,1,2,2,2,2,1}
check("独立轮询 10 块", #blocks == 10)
for i, addr in ipairs(addresses) do
    local b = blocks[i]
    check("FC03 " .. addr, b and b.dev == DEV and b.fc == 3 and b.start == addr and b.qty == qty[i])
end

-- ---------- 未采集：0x06 从站忙 ----------
check("未采集读 46401 → 0x06", select(2, rt.read(1, 3, 6400, 2)) == 0x06,
      select(2, rt.read(1, 3, 6400, 2)))

-- ---------- 手册算例：1234 × 0.01 × 10 × 20 = 2468.00 kWh ----------
rt.store.write_down("energy_forward_raw", { 0x0000, 0x04D2 }, 0)   -- 1234
rt.store.write_down("pt_ratio", { 10 }, 0)
rt.store.write_down("ct_ratio", { 20 }, 0)

local w = rt.read(1, 3, 6400, 2)
local val = w and codec.decode("f32", w, { order = "ABCD" })
check("手册算例 = 2468.0 kWh", val and math.abs(val - 2468.0) < 0.001, val)
check("派生点语义值 = 246800", select(1, rt.get("energy_forward_active")) == 246800,
      select(1, rt.get("energy_forward_active")))
check("原始采集点语义值 = 1234（未乘变比）", select(1, rt.get("energy_forward_raw")) == 1234,
      select(1, rt.get("energy_forward_raw")))

local ds = require "data_src"
local power = blocks[9]
check("块9 = FC03 0x006B qty2", power and power.dev == DEV and power.fc == 3
      and power.start == 0x006B and power.qty == 2)
rt.on_poll(power, {0xFFFF, 0xFB2E}, 0)  -- -1234
local all = ds.point_values()
check("MQTT 原始电量 = 12.34 kWh", math.abs(all[1].values[1] - 12.34) < 1e-6
      and ds.slot_of(1, "energy_forward_raw").data == all[1].values[1])
check("MQTT 第五点 = -1.234 kW", all[5].tag == "power_active_total"
      and math.abs(all[5].values[1] + 1.234) < 1e-6
      and ds.slot_of(1, "power_active_total").data == all[5].values[1])
check("MQTT 正向有功电能含变比，单位 kWh", all[4].values[1] == 2468 and ds.slot_of(1, "energy_forward_active").data == 2468)
rt.on_poll(power, nil, 0x0B)
check("功率失败不影响 U2 电能", ds.slot_of(1, "power_active_total").errcode == 0x0B
      and rt.read(1, 3, 6400, 2) ~= nil)
rt.on_poll(power, {1, 2}, 0)

-- ---------- 无变比：PT = CT = 1 ----------
rt.store.write_down("pt_ratio", { 1 }, 0)
rt.store.write_down("ct_ratio", { 1 }, 0)
check("功率高字在前，单位 kW", math.abs(ds.slot_of(1, "power_active_total").data - 65.538) < 1e-6)
local w1 = rt.read(1, 3, 6400, 2)
local v1 = w1 and codec.decode("f32", w1, { order = "ABCD" })
check("PT=CT=1 → 12.34 kWh", v1 and math.abs(v1 - 12.34) < 0.0001, v1)

-- ---------- 变比为 0：0x0B（不按 1 兜底）----------
rt.store.write_down("ct_ratio", { 0 }, 0)
check("功率独立于变比读数", ds.point_values()[5].errcode == 0 and ds.slot_of(1, "power_active_total").data ~= nil)
check("CT=0 → 0x0B", select(2, rt.read(1, 3, 6400, 2)) == 0x0B,
      select(2, rt.read(1, 3, 6400, 2)))

-- ---------- 变比采集失败：0x0B ----------
rt.store.write_down("ct_ratio", { 0xFFFF }, 0x0B)
check("CT 采集失败 → 0x0B", select(2, rt.read(1, 3, 6400, 2)) == 0x0B,
      select(2, rt.read(1, 3, 6400, 2)))
rt.store.write_down("pt_ratio", { 0xFFFF }, 0x0B)
rt.store.write_down("ct_ratio", { 20 }, 0)
check("PT 采集失败 → 0x0B", select(2, rt.read(1, 3, 6400, 2)) == 0x0B,
      select(2, rt.read(1, 3, 6400, 2)))

-- ---------- 只读 / 未映射 ----------
check("写 46401 → 0x02", select(2, rt.write(1, 3, 6400, { 1, 2 })) == 0x02)
check("读未映射 6402 → 0x02", select(2, rt.read(1, 3, 6402, 1)) == 0x02)
check("读 46400（6400 之前）→ 0x02", select(2, rt.read(1, 3, 6399, 1)) == 0x02)

-- ---------- MQTT 点位清单（Q14：接受多报内部点）----------
local ids = {}
for _, pid in ipairs(rt.point_ids()) do ids[#ids + 1] = pid end
check("MQTT tag = 11 个且顺序一致",
      #ids == 11 and table.concat(ids, ",") == "energy_forward_raw,pt_ratio,ct_ratio,energy_forward_active,power_active_total,voltage_a,current_a,power_active_a,power_active_b,power_active_c,frequency",
      table.concat(ids, ","))

-- ---------- meter_index 偏移（电表2 → 46501）----------
local ok3 = rt.init(raw, { meter_index = 2, up_slave_addr = 1, clock = os.time })
check("meter_index=2 装配成功", ok3 == true)
check("46401 不再映射", select(2, rt.read(1, 3, 6400, 2)) == 0x02)
rt.store.write_down("energy_forward_raw", { 0x0000, 0x04D2 }, 0)
rt.store.write_down("pt_ratio", { 10 }, 0)
rt.store.write_down("ct_ratio", { 20 }, 0)
local w2 = rt.read(1, 3, 6500, 2)
local v2 = w2 and codec.decode("f32", w2, { order = "ABCD" })
check("meter_index=2 → 46501 = 2468.0", v2 and math.abs(v2 - 2468.0) < 0.001, v2)

-- ---------- 点表注册 ----------
local pt_index = require "pt_index"
check("pt_index.load(8) 可用", pt_index.load(8) ~= nil)
check("pt_index.load(9) 可用", pt_index.load(9) ~= nil)
check("pt_index.load(1) 返回 nil（EHV 专用不在本表）", pt_index.load(1) == nil)
check("pt_index.load(99) 返回 nil（未注册编号）", pt_index.load(99) == nil)

-- 回放现场 12-25 09:21:06 第 3 轮，验证各点的上报和单点查询。
local samples = {{0,0x16EA},{0x090A},{0x086C},{1},{1},{0,0x10CF},{0,0x1022},{0,0x1059},{0,0x314B},{0x138B}}
for i, b in ipairs(rt.poll_blocks()) do rt.on_poll(b, samples[i], 0) end
local values = ds.point_values()
for i, expected in ipairs({58.66,1,1,58.66,12.619,231.4,21.56,4.303,4.130,4.185,50.03}) do
    local tag = GOLDEN[i][1]
    local slot = ds.slot_of(1, tag)
    check("现场回放 " .. tag, values[i].tag == tag and slot.errcode == 0
          and math.abs(slot.data - expected) < 1e-6 and values[i].values[1] == slot.data)
end
local energy = rt.read(1, 3, 6500, 2)
check("现场回放 U2 电量 58.66 kWh", math.abs(codec.decode("f32", energy, {order="ABCD"})-58.66)<0.001)

rt.on_poll(rt.poll_blocks()[1], {0, 6417}, 0)
local active = ds.slot_of(1, "energy_forward_active")
local u2 = codec.decode("f32", rt.read(1, 3, 6500, 2), {order="ABCD"})
check("6417 → MQTT 查询、上报和 U2 均为 64.17 kWh",
      math.abs(active.data - 64.17) < 1e-6 and active.data == ds.point_values()[4].values[1]
      and math.abs(u2 - 64.17) < 1e-5 and rt.get("energy_forward_active") == 6417)

print(string.format("\n===== %s: %d/%d =====", fail == 0 and "ALL PASS" or "HAS FAIL", pass, pass + fail))
if fail > 0 then os.exit(1) end
