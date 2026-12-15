--[[
6 号点表（WS1x0 温度传感器）对照测试
运行：lua tests/test_pt6_parity.lua
重点：
  * 单点位，下行 FC03 只读保持寄存器 0x04D9，从机 17（0x11）
  * 上行 AI 输入寄存器 34801 -> PDU 4800，f32（Real 2 寄存器），(raw-400)/10
  * meter_index 展开：第 2 台 -> 34901（PDU 4900）
]]
package.path = "./?.lua;./data/?.lua;./pt/?.lua;./codec/?.lua;./strategies/?.lua;" .. package.path

log = { info = function() end, warn = function() end, error = function() end }

local schema    = require "point_schema"
local collector = require "collector"
local rt        = require "runtime_v2"
local codec     = require "mb_codec"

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

-- ============================================================
-- 1. 结构与点表内容
-- ============================================================
local raw = require "pt6_temp_sensor"
local model, err = schema.load(raw, { strategies = require("strategy_registry") })
check("schema.load 通过", model ~= nil, err)
check("点位总数 = 1", model and #model.points == 1, model and #model.points)
check("上行视图数 = 1", model and #model.views == 1, model and #model.views)

local p = model and model.points[1]
check("点位 id = temp", p and p.id == "temp", p and p.id)
check("下行 dev = 17（0x11）", p and p.downlink.dev == 17, p and p.downlink.dev)
check("下行 fc = 3（保持寄存器）", p and p.downlink.fc == 3, p and p.downlink.fc)
check("下行 addr = 0x04D9（1241）", p and p.downlink.addr == 0x04D9, p and p.downlink.addr)
check("下行 type = u16，占 1 寄存器", p and p.downlink.type == "u16" and p.downlink.count == 1,
      p and (p.downlink.type .. "/" .. tostring(p.downlink.count)))
check("下行只读 rw = r", p and p.downlink.rw == "r", p and p.downlink.rw)

local v1 = p and p.views[1]
check("视图 reg_type = 4（输入寄存器）", v1 and v1.reg_type == 4, v1 and v1.reg_type)
check("视图 type = f32（Real，2 寄存器）", v1 and v1.type == "f32" and v1.count == 2,
      v1 and (v1.type .. "/" .. tostring(v1.count)))
check("视图 dir = r", v1 and v1.dir == "r", v1 and v1.dir)
check("视图换算 k=0.1 b=-40", v1 and v1.conv.k == 0.1 and v1.conv.b == -40,
      v1 and (tostring(v1.conv.k) .. "/" .. tostring(v1.conv.b)))

-- ============================================================
-- 2. 地址展开（meter_index）
-- ============================================================
-- f32 在 PC(double) 下解码会带单精度误差，比较用容差
local function decode_f32(words, want)
    if not words or #words < 2 then return false end
    local v = codec.decode("f32", { words[1], words[2] })
    if v == nil then return false end
    return math.abs(v - want) < 0.01
end

local ok1, e1 = rt.init(raw, { meter_index = 1, up_slave_addr = 1, clock = os.time })
check("meter_index=1 装配成功", ok1 == true, e1)

-- ============================================================
-- 3. 采集块（依赖 runtime 装配后的内部状态）
-- ============================================================
local blocks = collector.blocks(model)
check("轮询块数 = 1", #blocks == 1, #blocks)
check("轮询 dev = 17 / fc = 3", blocks[1] and blocks[1].dev == 17 and blocks[1].fc == 3,
      blocks[1] and (tostring(blocks[1].dev) .. "/" .. tostring(blocks[1].fc)))
check("轮询起始 0x04D9，长度 1", blocks[1] and blocks[1].start == 0x04D9 and blocks[1].qty == 1,
      blocks[1] and (string.format("0x%04X/%d", blocks[1].start, blocks[1].qty)))
check("未采集 -> 0x06（从站忙）", select(2, rt.read(1, 4, 4800, 2)) == 0x06,
      select(2, rt.read(1, 4, 4800, 2)))

-- 采集：25.3℃ -> raw = 653
rt.store.write_down("temp", { 653 }, 0)
local w1 = rt.read(1, 4, 4800, 2)
check("4800 两寄存器 = f32 25.3", decode_f32(w1, 25.3),
      w1 and string.format("%04X %04X", w1[1], w1[2]))
check("语义值 = 原始值 653（换算只在视图层）", select(1, rt.get("temp")) == 653,
      select(1, rt.get("temp")))

-- 边界值
rt.store.write_down("temp", { 400 }, 0)
check("raw=400 -> 0.0℃", decode_f32(rt.read(1, 4, 4800, 2), 0))
rt.store.write_down("temp", { 0 }, 0)
check("raw=0 -> -40.0℃", decode_f32(rt.read(1, 4, 4800, 2), -40))
rt.store.write_down("temp", { 1250 }, 0)
check("raw=1250 -> 85.0℃", decode_f32(rt.read(1, 4, 4800, 2), 85))

-- ============================================================
-- 4. 异常码
-- ============================================================
rt.store.write_down("temp", { 0xFFFF }, 0x0B)
check("采集失败 -> 0x0B", select(2, rt.read(1, 4, 4800, 2)) == 0x0B,
      select(2, rt.read(1, 4, 4800, 2)))
rt.store.write_down("temp", { 653 }, 0)

check("未映射地址 4802 -> 0x02", select(2, rt.read(1, 4, 4802, 1)) == 0x02)
check("跨区读（保持寄存器 4800）-> 0x02", select(2, rt.read(1, 3, 4800, 1)) == 0x02)
check("只读视图写 -> 0x02", select(2, rt.write(1, 4, 4800, { 0, 0 })) == 0x02)

-- ============================================================
-- 5. meter_index = 2 -> 34901（第 2 台网关；下行从机号仍是 17）
-- ============================================================
local ok2, e2 = rt.init(raw, { meter_index = 2, up_slave_addr = 1, clock = os.time })
check("meter_index=2 装配成功", ok2 == true, e2)
check("meter_index 不改变下行从机号（仍为 17）",
      rt.get_point("temp").downlink.dev == 17, rt.get_point("temp").downlink.dev)
rt.store.write_down("temp", { 653 }, 0)
check("第 2 台地址 4900 = f32 25.3", decode_f32(rt.read(1, 4, 4900, 2), 25.3),
      select(2, rt.read(1, 4, 4900, 2)))
check("第 2 台 4800 无映射 -> 0x02", select(2, rt.read(1, 4, 4800, 2)) == 0x02)

-- ============================================================
-- 6. 上行从站地址（site_cfg 优先）
-- ============================================================
local ok3 = rt.init(raw, { meter_index = 1, up_slave_addr = 240, clock = os.time })
check("up_slave_addr=240 装配成功", ok3 == true)
rt.store.write_down("temp", { 653 }, 0)
check("从站 240 可读", decode_f32(rt.read(240, 4, 4800, 2), 25.3))
check("从站 1 不应答 -> 0x02", select(2, rt.read(1, 4, 4800, 2)) == 0x02)

-- ============================================================
-- 7. MQTT 设备号（d 的 key）= up_dev_id = 1，与下行 dev=17 解耦
-- ============================================================
local ds = require "data_src"
rt.init(raw, { meter_index = 1, up_slave_addr = 1, clock = os.time })
rt.store.write_down("temp", { 653 }, 0)

check("点表声明 up_dev_id = 1", rt.model.meta.up_dev_id == 1, rt.model.meta.up_dev_id)
check("data_src 设备号 = 1（不是 17）", ds.dev_of(rt.get_point("temp")) == 1,
      ds.dev_of(rt.get_point("temp")))
local pv = ds.point_values()
check("上报载荷 dev_id = 1", pv[1] and pv[1].dev_id == 1, pv[1] and pv[1].dev_id)
check("has_tag(1,'temp') = true", ds.has_tag(1, "temp") == true)
check("has_tag(17,'temp') = false（17 不进 MQTT）", ds.has_tag(17, "temp") == false)
check("slot_of(1,'temp') 可查", ds.slot_of(1, "temp") ~= nil)

print(string.format("\n===== %s: %d/%d =====", fail == 0 and "ALL PASS" or "HAS FAIL", pass, pass + fail))
if fail > 0 then os.exit(1) end
