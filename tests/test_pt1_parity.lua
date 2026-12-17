--[[
1 号点表（EHV 循环泵 = 3DI/1DO + CM530H 变频器）合并对照测试
运行：lua tests/test_pt1_parity.lua
重点：同一台虚拟设备两种值源（local_gpio / modbus_rtu）共存、
      地址分区、本地采样入库、变频器轮询入库、线圈写、AO 写穿透、只读拒写
（PC 端不需要 GPIO / 485：采样与写穿透都用桩替代）
]]
package.path = "./?.lua;./data/?.lua;./pt/?.lua;./codec/?.lua;./strategies/?.lua;" .. package.path

log = { info = function() end, warn = function() end, error = function() end }

local schema    = require "point_schema"
local collector = require "collector"
local codec     = require "mb_codec"
local rt        = require "runtime_v2"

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

-- 前 4 个本机 IO 点的金标准（与合并前完全一致）：tag, 下行 ch, 下行 rw, 上行 reg_type, 上行 PDU
local GOLDEN = {
    { "run_state_fb",    1, "r",  2, 0 },
    { "fault_alarm",     2, "r",  2, 1 },
    { "onoff_src_stat",  3, "r",  2, 2 },
    { "onoff_cmd",       1, "rw", 1, 0 },
}

local raw = require "pt1_ehv_pump"
local model, err = schema.load(raw, { strategies = require("strategy_registry") })
check("schema.load 通过", model ~= nil, err)
check("点位总数 = 6", model and #model.points == 6, model and #model.points)
check("下行点数 = 6", model and #model.downlinks == 6, model and #model.downlinks)
check("上行视图数 = 6", model and #model.views == 6, model and #model.views)

local order_ok, cfg_ok = true, true
for i, g in ipairs(GOLDEN) do
    local p = model.points[i]
    if not p or p.id ~= g[1] then
        order_ok = false
        print("  顺序不一致 @" .. i .. " 期望 " .. tostring(g[1]) .. " 实际 " .. tostring(p and p.id))
    end
    if p then
        local dl = p.downlink
        if not dl or dl.kind ~= "local_gpio" or dl.ch ~= g[2] or dl.rw ~= g[3] or dl.type ~= "bool" then
            cfg_ok = false
            print("  下行不一致: " .. tostring(p.id))
        end
        local v = p.views and p.views[1]
        if not v or v.reg_type ~= g[4] or v.addr ~= g[5] then
            cfg_ok = false
            print("  视图不一致: " .. tostring(p.id))
        end
    end
end
check("前 4 个本机 IO 点顺序与旧表一致", order_ok)
check("前 4 个本机 IO 点下行/视图字段与旧表一致", cfg_ok)

-- ---------- 新增的 2 个变频器点 ----------
local ffb = model.points[5]
check("第 5 点 = freq_fb",
      ffb and ffb.id == "freq_fb", ffb and ffb.id)
check("freq_fb 下行 = modbus dev1 fc3 0x1002 u16 r",
      ffb and ffb.downlink.kind == "modbus_rtu" and ffb.downlink.dev == 1
      and ffb.downlink.fc == 3 and ffb.downlink.addr == 0x1002
      and ffb.downlink.type == "u16" and ffb.downlink.rw == "r",
      ffb and (ffb.downlink.kind .. "/" .. tostring(ffb.downlink.addr)))
check("freq_fb 视图 = 输入寄存器 3200 / f32 / k=0.01 / 只读",
      ffb and ffb.views[1].reg_type == 4 and ffb.views[1].addr == 0
      and ffb.views[1].type == "f32" and ffb.views[1].dir == "r"
      and ffb.views[1].conv and ffb.views[1].conv.k == 0.01)

local fsp = model.points[6]
check("第 6 点 = freq_sp", fsp and fsp.id == "freq_sp", fsp and fsp.id)
check("freq_sp 下行 = modbus dev1 fc3 0x9000 u16 rw",
      fsp and fsp.downlink.kind == "modbus_rtu" and fsp.downlink.dev == 1
      and fsp.downlink.fc == 3 and fsp.downlink.addr == 0x9000
      and fsp.downlink.type == "u16" and fsp.downlink.rw == "rw",
      fsp and tostring(fsp.downlink.addr))
check("freq_sp 视图 = 保持寄存器 0 / f32 / k=0.01 / 读写",
      fsp and fsp.views[1].reg_type == 3 and fsp.views[1].addr == 0
      and fsp.views[1].type == "f32" and fsp.views[1].dir == "rw"
      and fsp.views[1].conv and fsp.views[1].conv.k == 0.01)

-- ============================================================
-- 1. 装配（meter_index=1）
-- ============================================================
local ok, ierr = rt.init(raw, { meter_index = 1, up_slave_addr = nil, clock = os.time })
check("runtime_v2 装配成功", ok == true, ierr)
check("ready 标记", rt.ready == true)
check("上行从站地址 = 240", rt.up_devs()[1] == 240, rt.up_devs()[1])
check("本地采集块 = 4（3DI + DO 回读）", #rt.local_blocks() == 4, #rt.local_blocks())

local blocks = collector.blocks(model)
check("Modbus 轮询块 = 2", #blocks == 2, #blocks)
check("块1 = 0x1002 qty1（freq_fb）",
      blocks[1] and blocks[1].start == 0x1002 and blocks[1].qty == 1
      and blocks[1].points[1].pid == "freq_fb",
      blocks[1] and string.format("start=0x%04X qty=%d", blocks[1].start, blocks[1].qty))
check("块2 = 0x9000 qty1（freq_sp）",
      blocks[2] and blocks[2].start == 0x9000 and blocks[2].qty == 1
      and blocks[2].points[1].pid == "freq_sp",
      blocks[2] and string.format("start=0x%04X qty=%d", blocks[2].start, blocks[2].qty))
check("两块的下行设备号都是 1（变频器）",
      blocks[1] and blocks[1].dev == 1 and blocks[2] and blocks[2].dev == 1,
      blocks[1] and tostring(blocks[1].dev))

-- 地址展开：DI 0/1/2，DO 0，都在 240 下
local names = {}
for a = 0, 2 do
    local e = rt.index.lookup(240, 2, a)
    names[#names + 1] = e and e.point_id or "nil"
end
check("DI 0..2 逐地址映射", table.concat(names, ",") == "run_state_fb,fault_alarm,onoff_src_stat",
      table.concat(names, ","))
local rdo = rt.index.resolve(240, 1, 0, 1, "r")
check("DO 0 → onoff_cmd", rdo and rdo[1].point_id == "onoff_cmd", rdo and rdo[1].point_id)

local e_ai = rt.index.lookup(240, 4, 3200)
check("AI 3200 → freq_fb", e_ai and e_ai.point_id == "freq_fb", e_ai and e_ai.point_id)
local e_ao = rt.index.lookup(240, 3, 0)
check("AO 0 → freq_sp", e_ao and e_ao.point_id == "freq_sp", e_ao and e_ao.point_id)
check("AI 基址之外未映射", rt.index.lookup(240, 4, 3202) == nil)
check("AO 1 未映射（f32 只占 0..1）", rt.index.lookup(240, 3, 2) == nil)

-- ============================================================
-- 2. 未采集前：读应返回 0x06（从站忙，尚未采集）
-- ============================================================
local w, c = rt.read(240, 2, 0, 1)
check("未采样读 DI → 0x06", w == nil and c == 0x06, "code=" .. tostring(c))

-- ============================================================
-- 3. 本地采样入库（sampler 的同一条路径）
-- ============================================================
local DI_VAL = { run_state_fb = 1, fault_alarm = 0, onoff_src_stat = 1 }
for _, blk in ipairs(rt.local_blocks()) do
    local pid = blk.points[1].pid
    local v = DI_VAL[pid]
    if v == nil then v = 0 end   -- DO 走 do.get，初始 0
    rt.on_poll(blk, { v }, 0)
end

local di0 = rt.read(240, 2, 0, 3)
check("采样后读 DI 0..2", di0 and di0[1] == 1 and di0[2] == 0 and di0[3] == 1,
      di0 and table.concat(di0, ","))
check("语义值 run_state_fb = 1", rt.get("run_state_fb") == 1, rt.get("run_state_fb"))

-- ============================================================
-- 4. 变频器轮询入库：0x1002 = 5000 → 33201 读出 50.0Hz
-- ============================================================
check("未轮询读 33201 → 0x06", select(2, rt.read(240, 4, 3200, 2)) == 0x06)
rt.store.write_down("freq_fb", { 5000 }, 0)
local wf = rt.read(240, 4, 3200, 2)
local vf = wf and codec.decode("f32", wf, { order = "ABCD" })
check("33201 解码 = 50.0Hz", vf and math.abs(vf - 50.0) < 0.0001, vf)

-- ============================================================
-- 5. 写：本机线圈 FC05 → writer 桩 → 回填缓存
-- ============================================================
local wrote = {}
rt.set_writer(function(p, words)
    wrote[#wrote + 1] = { id = p.id, kind = p.downlink.kind, ch = p.downlink.ch,
                          addr = p.downlink.addr, dev = p.downlink.dev, v = words[1] }
    return true
end)

local okw = rt.write(240, 1, 0, { 1 })
check("FC05 写线圈成功", okw == true)
check("writer 收到 local_gpio ch=1 v=1", wrote[1] and wrote[1].id == "onoff_cmd"
      and wrote[1].kind == "local_gpio" and wrote[1].ch == 1 and wrote[1].v == 1,
      wrote[1] and (wrote[1].id .. "/" .. tostring(wrote[1].ch) .. "/" .. tostring(wrote[1].v)))
local wr = rt.read(240, 1, 0, 1)
check("写后读回 = 1", wr and wr[1] == 1, wr and wr[1])

-- ============================================================
-- 6. 写：频率给定 FC10 写 2 寄存器（f32 45.0）→ 写穿透 0x9000
-- ============================================================
wrote = {}
local okf, ferr = rt.write(240, 3, 0, { 0x4234, 0x0000 })   -- f32 45.0
check("FC10 写 40001 (f32 45.0) 成功", okf == true, ferr)
check("writer 收到 modbus_rtu 0x9000 u16=4500",
      wrote[1] and wrote[1].id == "freq_sp" and wrote[1].kind == "modbus_rtu"
      and wrote[1].dev == 1 and wrote[1].addr == 0x9000 and wrote[1].v == 4500,
      wrote[1] and (wrote[1].kind .. "/" .. tostring(wrote[1].addr) .. "/" .. tostring(wrote[1].v)))

local wrb = rt.read(240, 3, 0, 2)
local vrb = wrb and codec.decode("f32", wrb, { order = "ABCD" })
check("写后回读 40001 = 45.0（开放回读）", vrb and math.abs(vrb - 45.0) < 0.0001, vrb)

-- ============================================================
-- 7. MQTT 通道：两种值源都归到设备号 1
-- ============================================================
local mok, mreason = rt.mqtt_set(1, "onoff_cmd", 0)
check("MQTT 写 onoff_cmd 成功", mok == true, mreason)
check("MQTT 写后读回 = 0", (rt.read(240, 1, 0, 1) or {})[1] == 0)

local ds1 = require "data_src"
check("点表声明 up_dev_id = 1", rt.model.meta.up_dev_id == 1, rt.model.meta.up_dev_id)
check("local 点 MQTT 设备号 = 1（不是 240）",
      ds1.dev_of(rt.get_point("run_state_fb")) == 1, ds1.dev_of(rt.get_point("run_state_fb")))
check("modbus 点 MQTT 设备号同样 = 1",
      ds1.dev_of(rt.get_point("freq_fb")) == 1, ds1.dev_of(rt.get_point("freq_fb")))
check("has_tag(1,'freq_fb') = true", ds1.has_tag(1, "freq_fb") == true)
check("has_tag(240,'run_state_fb') = false（240 不进 MQTT）", ds1.has_tag(240, "run_state_fb") == false)

-- ============================================================
-- 8. 非法写：只读 DI / 只读频率反馈 / 未映射地址 / 未知 tag
-- ============================================================
local wok, wcode = rt.write(240, 2, 0, { 1 })
check("写只读 DI → 0x02", wok == nil and wcode == 0x02, "code=" .. tostring(wcode))

local wok4, wcode4 = rt.write(240, 4, 3200, { 0x4248, 0x0000 })
check("写只读频率反馈 33201 → 0x02", wok4 == nil and wcode4 == 0x02, "code=" .. tostring(wcode4))

local wok2, wcode2 = rt.write(240, 1, 5, { 1 })
check("写未映射线圈地址 → 0x02", wok2 == nil and wcode2 == 0x02, "code=" .. tostring(wcode2))

local wok3, wcode3 = rt.write(240, 1, 0, { 1, 0 })
check("跨到未映射地址(0,1) → 0x02", wok3 == nil and wcode3 == 0x02, "code=" .. tostring(wcode3))

local mok2, mreason2 = rt.mqtt_set(1, "no_such_tag", 1)
check("MQTT 未知 tag → not_found", mok2 == false and mreason2 == "not_found", tostring(mreason2))

-- ============================================================
-- 9. meter_index=2 → 四区基址全部 +100，下行设备号不变
-- ============================================================
local ok2 = rt.init(raw, { meter_index = 2, clock = os.time })
check("meter_index=2 装配", ok2 == true)
local e2 = rt.index.lookup(240, 2, 100)
check("DI 基址偏移到 100", e2 ~= nil and e2.point_id == "run_state_fb")
check("DI 0 已不再映射", rt.index.lookup(240, 2, 0) == nil)
check("DO 基址偏移到 100", rt.index.lookup(240, 1, 100) ~= nil)
check("AI 基址偏移到 3300", rt.index.lookup(240, 4, 3300) ~= nil)
check("AO 基址偏移到 100", rt.index.lookup(240, 3, 100) ~= nil)
local b2 = collector.blocks(model)
check("meter_index 不影响下行设备号（仍是 1）", b2[1] and b2[1].dev == 1, b2[1] and b2[1].dev)

print("")
if fail == 0 then print(string.format("===== ALL PASS: %d/%d =====", pass, pass))
else
    print(string.format("===== RESULT: %d passed, %d FAILED =====", pass, fail))
    if os and os.exit then os.exit(1) end
end
