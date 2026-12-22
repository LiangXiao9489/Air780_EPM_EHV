--[[
9 号点表（环宇电气数显表）对照测试
运行：lua tests/test_pt9_parity.lua
重点：
  1) 下行 5 个采集点（P 0x07 / 正反电能 0x1F、0x21 / 变比 0x29、0x2A）与 4 个上行视图配置一致；
  2) 上电值 = 原始值 × PT × CT × k（电能 k=0.01 → kWh，功率 k=0.001 → kW）；
  3) MQTT 语义值与上位机数值同单位（本表把单位换算放进策略，视图 conv 不参与）；
  4) 变比为 0 / 变比采集失败 → 0x0B，绝不按 1 静默兜底。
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

-- 表 9 的 9 个点位：下行地址 / 类型 / 字数 / 上行偏移（nil = 无上行视图）
local GOLDEN = {
    { "p",                     0x07, "i16", 1, nil },
    { "energy_forward_raw",    0x1F, "u32", 2, nil },
    { "energy_reverse_raw",    0x21, "u32", 2, nil },
    { "pt_ratio",              0x29, "u16", 1, nil },
    { "ct_ratio",              0x2A, "u16", 1, nil },
    { "energy_forward_active", nil,  "f32", 2, 0   },
    { "energy_reverse_active", nil,  "f32", 2, 2   },
    { "p_forward",             nil,  "f32", 2, 4   },
    { "p_reverse",             nil,  "f32", 2, 6   },
}

local raw = require "pt9_huanyu"
local model, err = schema.load(raw, { strategies = registry })
check("schema.load 通过", model ~= nil, err)
check("点位总数 = 9", model and #model.points == 9, model and #model.points)
check("下行绑定 = 5", model and #model.downlinks == 5, model and #model.downlinks)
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
check("9 点下行/上行配置全部一致", addr_ok)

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
    check("电能 无 mode：1234×10×20×0.01 = 2468",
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
check("轮询块数 = 3", #blocks == 3, #blocks)
local sum = 0
for _, b in ipairs(blocks) do sum = sum + b.qty end
check("轮询寄存器总数 = 7", sum == 7, sum)
check("块1 = 0x07 qty1（合相有功功率）",
      blocks[1] and blocks[1].start == 0x07 and blocks[1].qty == 1,
      blocks[1] and string.format("start=0x%04X qty=%d", blocks[1].start, blocks[1].qty))
check("块2 = 0x1F qty4（正/反电能地址连续自动合并）",
      blocks[2] and blocks[2].start == 0x1F and blocks[2].qty == 4,
      blocks[2] and string.format("start=0x%04X qty=%d", blocks[2].start, blocks[2].qty))
check("块3 = 0x29 qty2（PT/CT 地址连续自动合并）",
      blocks[3] and blocks[3].start == 0x29 and blocks[3].qty == 2,
      blocks[3] and string.format("start=0x%04X qty=%d", blocks[3].start, blocks[3].qty))

-- ---------- 未采集：0x06 从站忙 ----------
check("未采集读 46401 → 0x06", select(2, rt.read(1, 3, 6400, 2)) == 0x06,
      select(2, rt.read(1, 3, 6400, 2)))

-- ---------- 正常采集：PT=10 / CT=20 ----------
rt.store.write_down("energy_forward_raw", { 0x0000, 0x04D2 }, 0)   -- 1234 → 2468 kWh
rt.store.write_down("energy_reverse_raw", { 0x0000, 0x0014 }, 0)   -- 20   → 40 kWh
rt.store.write_down("pt_ratio", { 10 }, 0)
rt.store.write_down("ct_ratio", { 20 }, 0)
rt.store.write_down("p", { 1234 }, 0)                              -- 1234 W → 246.8 kW

local function read_f32(addr, count)
    local w = rt.read(1, 3, addr, count or 2)
    return w and codec.decode("f32", w, { order = "ABCD" })
end

check("正向有功电能 = 2468 kWh", near(read_f32(6400), 2468, 0.001), read_f32(6400))
check("反向有功电能 = 40 kWh", near(read_f32(6402), 40, 0.001), read_f32(6402))
check("正向有功功率 = 246.8 kW", near(read_f32(6404), 246.8, 0.001), read_f32(6404))
check("反向有功功率(正向时) = 0", read_f32(6406) == 0, read_f32(6406))

-- MQTT 语义值与上位机同单位（kWh / kW）
check("MQTT 正向电能 = 2468（kWh，与上位机同单位）",
      near(select(1, rt.get("energy_forward_active")), 2468, 0.001),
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
check("CT=0 读 46401 → 0x0B", select(2, rt.read(1, 3, 6400, 2)) == 0x0B,
      select(2, rt.read(1, 3, 6400, 2)))
check("CT=0 读 46405 → 0x0B", select(2, rt.read(1, 3, 6404, 2)) == 0x0B,
      select(2, rt.read(1, 3, 6404, 2)))

-- ---------- 变比采集失败：0x0B ----------
rt.store.write_down("pt_ratio", { 0xFFFF }, 0x0B)
rt.store.write_down("ct_ratio", { 20 }, 0)
check("PT 采集失败 → 0x0B", select(2, rt.read(1, 3, 6400, 2)) == 0x0B,
      select(2, rt.read(1, 3, 6400, 2)))

-- ---------- 只读 / 未映射 ----------
check("写 46401 → 0x02", select(2, rt.write(1, 3, 6400, { 1, 2 })) == 0x02)
check("写 46405 → 0x02", select(2, rt.write(1, 3, 6404, { 1, 2 })) == 0x02)
check("读未映射 6408 → 0x02", select(2, rt.read(1, 3, 6408, 1)) == 0x02)
check("读 6399（6400 之前）→ 0x02", select(2, rt.read(1, 3, 6399, 1)) == 0x02)

-- ---------- MQTT 点位清单 ----------
local ids = {}
for _, pid in ipairs(rt.point_ids()) do ids[#ids + 1] = pid end
check("MQTT tag = 9 个且顺序一致",
      #ids == 9 and table.concat(ids, ",") ==
      "p,energy_forward_raw,energy_reverse_raw,pt_ratio,ct_ratio,"
      .. "energy_forward_active,energy_reverse_active,p_forward,p_reverse",
      table.concat(ids, ","))

-- ---------- meter_index 偏移（电表2 → 46501）----------
local ok3 = rt.init(raw, { meter_index = 2, up_slave_addr = 1, clock = os.time })
check("meter_index=2 装配成功", ok3 == true)
check("46401 不再映射", select(2, rt.read(1, 3, 6400, 2)) == 0x02)
rt.store.write_down("energy_forward_raw", { 0x0000, 0x04D2 }, 0)
rt.store.write_down("pt_ratio", { 10 }, 0)
rt.store.write_down("ct_ratio", { 20 }, 0)
check("meter_index=2 → 46501 = 2468 kWh", near(read_f32(6500), 2468, 0.001), read_f32(6500))

-- ---------- 点表注册 ----------
local pt_index = require "pt_index"
check("pt_index.load(9) 可用", pt_index.load(9) ~= nil)
check("pt_index.load(1) 返回 nil（EHV 专用不在本表）", pt_index.load(1) == nil)
check("pt_index.load(99) 返回 nil（未注册编号）", pt_index.load(99) == nil)

print(string.format("\n===== %s: %d/%d =====", fail == 0 and "ALL PASS" or "HAS FAIL", pass, pass + fail))
if fail > 0 then os.exit(1) end
