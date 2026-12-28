--[[
9 号点表（环宇电气数显表）对照测试
运行：lua tests/test_pt9_parity.lua
重点：
  1) 下行 37 个采集点（P 0x07 / 总正反电能 0x1D、0x1F、0x21 / 变比 0x29、0x2A）与 4 个上行视图配置一致；
  2) 电能 ×0.01，功率 ×PT×CT×0.001；
  3) MQTT 语义值与上位机数值同单位（本表把单位换算放进策略，视图 conv 不参与）；
  4) 有功电能不依赖变比，变比为 0 / 变比采集失败 → 0x0B，绝不按 1 静默兜底。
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

local function near(a, b, tol)
    return type(a) == "number" and math.abs(a - b) < (tol or 0.0001)
end

-- 表 9 的 前 11 个点位：下行地址 / 类型 / 字数 / 上行偏移（nil = 无上行视图）
local GOLDEN = {
    { "p",                     0x07, "i16", 1, nil },
    { "energy_total_raw",      0x1D, "u32", 2, nil },
    { "energy_forward_raw",    0x1F, "u32", 2, nil },
    { "energy_reverse_raw",    0x21, "u32", 2, nil },
    { "pt_ratio",              0x29, "u16", 1, nil },
    { "ct_ratio",              0x2A, "u16", 1, nil },
    { "energy_total_active",   nil, nil, nil, nil },
    { "energy_forward_active", nil,  "f32", 2, 0   },
    { "energy_reverse_active", nil,  "f32", 2, 2   },
    { "p_forward",             nil,  "f32", 2, 4   },
    { "p_reverse",             nil,  "f32", 2, 6   },
}

local raw = require "pt9_huanyu"
local model, err = schema.load(raw, { strategies = registry })
check("schema.load 通过", model ~= nil, err)
check("点位总数 = 48", model and #model.points == 48, model and #model.points)
check("下行绑定 = 37", model and #model.downlinks == 37, model and #model.downlinks)
check("上行视图数 = 4", model and #model.views == 4, model and #model.views)

-- ---------- 点位顺序 / 下行地址 / 上行偏移 ----------
local order_ok, addr_ok = true, true
for i, g in ipairs(GOLDEN) do
    local p = model.points[i]
    if not p or p.id ~= g[1] then order_ok = false end
    if p then
        local dl = p.downlink
        if dl then
            if dl.dev ~= 1 or dl.fc ~= 3 or dl.addr ~= g[2] or dl.type ~= g[3]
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
check("前 11 点下行/上行配置全部一致", addr_ok)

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
for _, id in ipairs({ "energy_forward_active", "energy_reverse_active", "p_forward", "p_reverse" }) do
    local v = model.by_id[id].views[1]
    check(id .. " 上行 = 保持寄存器 3 / f32 / 只读 / conv.k=1",
          v.reg_type == 3 and v.type == "f32" and v.dir == "r" and v.conv.k == 1,
          tostring(v.reg_type) .. "/" .. tostring(v.type) .. "/" .. tostring(v.dir) .. "/" .. tostring(v.conv.k))
end

-- ---------- 策略登记与实现 ----------
check("策略 signed_ptct 已注册", registry.is_registered("signed_ptct") == true)
check("策略 signed_ptct 不可逆", registry.is_invertible("signed_ptct") == false)
local impls = registry.build_impls()
check("策略 signed_ptct 实现已加载", impls.signed_ptct ~= nil and type(impls.signed_ptct.forward) == "function")
check("既有策略 pos_neg / scale_ptct 仍可用",
      impls.pos_neg ~= nil and impls.scale_ptct ~= nil)

-- ---------- 策略单元：forward 与失败码 ----------
do
    local f = impls.signed_ptct.forward
    local ok_ctx = { get = function(k) if k == "p" then return 10 else return 20 end end }
    check("功率 mode=pos：1234×10×20×0.001 = 246.8",
          near(f(1234, { mode = "pos", pt = "p", ct = "c", k = 0.001 }, ok_ctx), 246.8, 0.0001),
          f(1234, { mode = "pos", pt = "p", ct = "c", k = 0.001 }, ok_ctx))
    check("功率 mode=pos 负值归零",
          f(-1234, { mode = "pos", pt = "p", ct = "c", k = 0.001 }, ok_ctx) == 0,
          f(-1234, { mode = "pos", pt = "p", ct = "c", k = 0.001 }, ok_ctx))
    check("功率 mode=neg 取绝对值",
          near(f(-1234, { mode = "neg", pt = "p", ct = "c", k = 0.001 }, ok_ctx), 246.8, 0.0001),
          f(-1234, { mode = "neg", pt = "p", ct = "c", k = 0.001 }, ok_ctx))
    check("功率 mode=neg 正值归零",
          f(1234, { mode = "neg", pt = "p", ct = "c", k = 0.001 }, ok_ctx) == 0,
          f(1234, { mode = "neg", pt = "p", ct = "c", k = 0.001 }, ok_ctx))
    check("策略 无 mode：1234×10×20×0.01 = 2468",
          near(f(1234, { pt = "p", ct = "c", k = 0.01 }, ok_ctx), 2468, 0.0001),
          f(1234, { pt = "p", ct = "c", k = 0.01 }, ok_ctx))
    check("饱和在原始单位：32767×10×20×0.001 = 6553.4",
          near(f(40000, { mode = "pos", max = 32767, pt = "p", ct = "c", k = 0.001 }, ok_ctx), 6553.4, 0.0001),
          f(40000, { mode = "pos", max = 32767, pt = "p", ct = "c", k = 0.001 }, ok_ctx))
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
check("一块 FC03 覆盖全部 43 字", #blocks == 1 and blocks[1].dev == 1
      and blocks[1].fc == 3 and blocks[1].start == 0 and blocks[1].qty == 43)

-- ---------- 未采集：0x06 从站忙 ----------
check("未采集读 46401 → 0x06", select(2, rt.read(1, 3, 6400, 2)) == 0x06,
      select(2, rt.read(1, 3, 6400, 2)))

-- ---------- 正常采集：PT=10 / CT=20 ----------
rt.store.write_down("energy_forward_raw", { 0x0000, 0x04D2 }, 0)   -- 1234 → 12.34 kWh
rt.store.write_down("energy_reverse_raw", { 0x0000, 0x0014 }, 0)   -- 20   → 0.2 kWh
rt.store.write_down("pt_ratio", { 10 }, 0)
rt.store.write_down("ct_ratio", { 20 }, 0)
rt.store.write_down("p", { 1234 }, 0)                              -- 1234 W → 246.8 kW

local function read_f32(addr, count)
    local w = rt.read(1, 3, addr, count or 2)
    return w and codec.decode("f32", w, { order = "ABCD" })
end

check("正向有功电能 = 12.34 kWh", near(read_f32(6400), 12.34, 0.001), read_f32(6400))
check("反向有功电能 = 0.2 kWh", near(read_f32(6402), 0.2, 0.001), read_f32(6402))
check("正向有功功率 = 246.8 kW", near(read_f32(6404), 246.8, 0.001), read_f32(6404))
check("反向有功功率(正向时) = 0", read_f32(6406) == 0, read_f32(6406))

-- MQTT 语义值与上位机同单位（kWh / kW）
check("MQTT 正向电能 = 12.34（kWh，与上位机同单位）",
      near(select(1, rt.get("energy_forward_active")), 12.34, 0.001),
      select(1, rt.get("energy_forward_active")))
check("MQTT 正向功率 = 246.8（kW，与上位机同单位）",
      near(select(1, rt.get("p_forward")), 246.8, 0.001),
      select(1, rt.get("p_forward")))
check("MQTT 派生源 p 仍为原始 W（1234）", select(1, rt.get("p")) == 1234,
      select(1, rt.get("p")))

-- ---------- 倒送：p = -1234 → 反向 246.8，正向 0 ----------
rt.store.write_down("p", { 0xFB2E }, 0)
check("倒送时正向功率 = 0", read_f32(6404) == 0, read_f32(6404))
check("倒送时反向功率 = 246.8", near(read_f32(6406), 246.8, 0.001), read_f32(6406))

-- ---------- 饱和：p = -32768（补码 0x8000）→ 32767×10×20×0.001 = 6553.4 ----------
rt.store.write_down("p", { 0x8000 }, 0)
check("p=-32768 饱和到 32767 → 6553.4 kW", near(read_f32(6406), 6553.4, 0.01), read_f32(6406))

-- ---------- 无变比：PT = CT = 1 ----------
rt.store.write_down("p", { 1234 }, 0)
rt.store.write_down("pt_ratio", { 1 }, 0)
rt.store.write_down("ct_ratio", { 1 }, 0)
check("PT=CT=1 → 电能 12.34 kWh", near(read_f32(6400), 12.34, 0.0001), read_f32(6400))
check("PT=CT=1 → 功率 1.234 kW", near(read_f32(6404), 1.234, 0.0001), read_f32(6404))

-- ---------- 变比为 0：0x0B（不按 1 兜底）----------
rt.store.write_down("ct_ratio", { 0 }, 0)
check("CT=0 仍可读电能", near(read_f32(6400), 12.34))
check("CT=0 读 46405 → 0x0B", select(2, rt.read(1, 3, 6404, 2)) == 0x0B,
      select(2, rt.read(1, 3, 6404, 2)))

-- ---------- 变比采集失败：0x0B ----------
rt.store.write_down("pt_ratio", { 0xFFFF }, 0x0B)
rt.store.write_down("ct_ratio", { 20 }, 0)
check("PT 失败仍可读电能", near(read_f32(6400), 12.34))
check("PT 失败时功率报错", select(2, rt.read(1, 3, 6404, 2)) == 0x0B)

-- 现场 1 号表 #662，另注入独立的总电能样本以检查寄存器分离。
rt.store.write_down("pt_ratio", {1}, 0)
rt.store.write_down("ct_ratio", {50}, 0)
rt.store.write_down("p", {417}, 0)
rt.store.write_down("energy_total_raw", {0x0001, 0x0003}, 0)
rt.store.write_down("energy_forward_raw", {0, 0}, 0)
rt.store.write_down("energy_reverse_raw", {0x03BC, 0x13F5}, 0)
check("总电能独立读取", near(rt.get("energy_total_active"), 655.39))
check("保留方向与整数原值", rt.get("energy_reverse_raw") == 62657525 and read_f32(6400) == 0)
check("大电能不重复乘 CT", near(rt.get("energy_reverse_active"), 626575.25)
      and near(read_f32(6402), 626575.25))
check("功率仍乘 CT", near(rt.get("p_forward"), 20.85))
rt.store.write_down("ct_ratio", {40}, 0)
rt.store.write_down("energy_forward_raw", {0, 1}, 0)
rt.store.write_down("energy_reverse_raw", {0x10, 0xD34A}, 0)
check("2 号表电能", near(read_f32(6400), 0.01) and near(read_f32(6402), 11026.66, 0.001))


-- ---------- 只读 / 未映射 ----------
check("写 46401 → 0x02", select(2, rt.write(1, 3, 6400, { 1, 2 })) == 0x02)
check("写 46405 → 0x02", select(2, rt.write(1, 3, 6404, { 1, 2 })) == 0x02)
check("读未映射 6408 → 0x02", select(2, rt.read(1, 3, 6408, 1)) == 0x02)
check("读 6399（6400 之前）→ 0x02", select(2, rt.read(1, 3, 6399, 1)) == 0x02)

-- ---------- MQTT 点位清单 ----------
local ids = {}
for _, pid in ipairs(rt.point_ids()) do ids[#ids + 1] = pid end
check("MQTT tag = 48 个且原 11 点顺序不变",
      #ids == 48 and table.concat(ids, ",", 1, 11) ==
      "p,energy_total_raw,energy_forward_raw,energy_reverse_raw,pt_ratio,ct_ratio,"
      .. "energy_total_active,energy_forward_active,energy_reverse_active,p_forward,p_reverse",
      table.concat(ids, ","))

-- 单块回放：各组使用不同数值，验证零基地址、符号及单变比。
local words = {
    2249,2236,2251, 965,1087,1107,10,
    435,132,149,154, 0xFFFF,1,2,0xFFFC, 440,133,150,157,
    997,999,996,997, 3886,3889,3902, 4996,4995,4996,
    16,0xD34B,0,1,16,0xD34A, 1,3,1,2,0,1, 1,40
}
assert(#words == 43)
rt.on_poll(blocks[1], words, 0)
local ds = require "data_src"
local all = {}
for _, slot in ipairs(ds.point_values()) do all[slot.tag] = slot.values[1] end
local expected = {
    voltage_a=224.9, voltage_b=223.6, voltage_c=225.1, current_a=38.6, current_b=43.48,
    current_c=44.28, current_n=0.4, p=435, p_forward=17.4, p_reverse=0,
    power_active_a=5.28, power_active_b=5.96, power_active_c=6.16,
    power_reactive_total=-0.04, power_reactive_a=0.04, power_reactive_b=0.08, power_reactive_c=-0.16,
    power_apparent_total=17.6, power_apparent_a=5.32, power_apparent_b=6, power_apparent_c=6.28,
    pf_total=0.997, pf_a=0.999, pf_b=0.996, pf_c=0.997,
    voltage_ab_raw=3886, voltage_bc_raw=3889, voltage_ca_raw=3902, voltage_ab=388.6, voltage_bc=388.9, voltage_ca=390.2,
    frequency_a=49.96, frequency_b=49.95, frequency_c=49.96,
    energy_total_raw=1102667, energy_forward_raw=1, energy_reverse_raw=1102666,
    energy_total_active=11026.67, energy_forward_active=0.01, energy_reverse_active=11026.66,
    reactive_total_raw=65539, reactive_forward_raw=65538, reactive_reverse_raw=1,
    reactive_total=655.39, reactive_forward=655.38, reactive_reverse=0.01, pt_ratio=1, ct_ratio=40
}
for _,id in ipairs(ids) do
    check("全量与单点 " .. id, expected[id] ~= nil and near(all[id], expected[id])
        and near(ds.slot_of(1, id).data, expected[id]), all[id])
end
rt.store.write_down("pt_ratio", {2}, 0)
check("PT 只对线电压应用一次，原值不变", near(ds.slot_of(1,"voltage_ab").data,777.2)
      and ds.slot_of(1,"voltage_ab_raw").data == 3886)
check("PT 只影响电压与功率", near(ds.slot_of(1,"voltage_a").data,449.8)
      and near(ds.slot_of(1,"current_a").data,38.6) and near(ds.slot_of(1,"power_active_a").data,10.56))
rt.store.write_down("ct_ratio", {0}, 0)
check("CT 无效仅阻止依赖 CT 的换算", ds.slot_of(1,"current_a").errcode == 0x0B
      and near(ds.slot_of(1,"voltage_a").data,449.8) and near(ds.slot_of(1,"energy_total_active").data,11026.67))

-- ---------- meter_index 偏移（电表2 → 46501）----------
local ok3 = rt.init(raw, { meter_index = 2, up_slave_addr = 1, clock = os.time })
check("meter_index=2 装配成功", ok3 == true)
check("46401 不再映射", select(2, rt.read(1, 3, 6400, 2)) == 0x02)
rt.store.write_down("energy_forward_raw", { 0x0000, 0x04D2 }, 0)
rt.store.write_down("pt_ratio", { 10 }, 0)
rt.store.write_down("ct_ratio", { 20 }, 0)
check("meter_index=2 → 46501 = 12.34 kWh", near(read_f32(6500), 12.34, 0.001), read_f32(6500))

-- ---------- 点表注册 ----------
local pt_index = require "pt_index"
check("pt_index.load(9) 可用", pt_index.load(9) ~= nil)
check("pt_index.load(1) 返回 nil（EHV 专用不在本表）", pt_index.load(1) == nil)
check("pt_index.load(99) 返回 nil（未注册编号）", pt_index.load(99) == nil)

print(string.format("\n===== %s: %d/%d =====", fail == 0 and "ALL PASS" or "HAS FAIL", pass, pass + fail))
if fail > 0 then os.exit(1) end
