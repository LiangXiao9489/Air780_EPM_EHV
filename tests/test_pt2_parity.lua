--[[
2 号点表（热泵）迁移对照测试
运行：lua tests/test_pt2_parity.lua
重点：唯一带可写点的点表 —— 写穿透 / 可写派生点 / 只写命令点
]]
package.path = "./?.lua;./data/?.lua;./pt/?.lua;./codec/?.lua;./strategies/?.lua;" .. package.path

log = { info = function() end, warn = function() end, error = function() end }

local schema    = require "point_schema"
local collector = require "collector"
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

-- 旧表 2 的 20 个点位：tag, 下行地址, 类型, 字数, 功能码, 上行 reg_type, 上行 addr
local GOLDEN = {
    { "unit_state",         768,  "u16",  1, 4, 4, 0 },
    { "cool_set_temp",      6401, "i16",  1, 3, nil, nil },
    { "heat_set_temp",      6402, "i16",  1, 3, nil, nil },
    { "ambient_temp",       6195, "i16",  1, 4, nil, nil },
    { "outlet_temp",        1203, "i16",  1, 4, nil, nil },
    { "return_temp",        6197, "i16",  1, 4, nil, nil },
    { "run_mode",           6400, "u16",  1, 3, 3, 4 },
    { "defrost_comp_count", 782,  "u16",  1, 4, 4, 7 },
    { "water_flow_switch",  81,   "bool", 1, 2, 2, 0 },
    { "total_run_time",     6178, "u16",  1, 4, 4, 8 },
    { "comm_fault",         1168, "bool", 1, 2, 2, 1 },
    { "power_on_cmd",       0,    "bool", 1, 5, 1, 0 },
    { "power_off_cmd",      1,    "bool", 1, 5, 1, 1 },
    { "reset_cmd",          8,    "bool", 1, 5, 1, 2 },
    { "module_setting",     6433, "u16",  1, 3, 3, 5 },
    { "cool_set_temp_up",   nil,  "i16",  1, nil, 3, 0 },
    { "heat_set_temp_up",   nil,  "i16",  1, nil, 3, 2 },
    { "ambient_temp_up",    nil,  "i16",  1, nil, 4, 1 },
    { "outlet_temp_up",     nil,  "i16",  1, nil, 4, 3 },
    { "return_temp_up",     nil,  "i16",  1, nil, 4, 5 },
}

local raw = require "pt2_heat_pump"
local model, err = schema.load(raw, { strategies = require("strategy_registry") })
check("schema.load 通过", model ~= nil, err)
check("点位总数 = 20", model and #model.points == 20, model and #model.points)
check("下行点数 = 15", model and #model.downlinks == 15, model and #model.downlinks)
check("上行视图数 = 15", model and #model.views == 15, model and #model.views)

local order_ok, cfg_ok = true, true
for i, g in ipairs(GOLDEN) do
    local p = model.points[i]
    if not p or p.id ~= g[1] then
        order_ok = false
        print("  顺序不一致 @" .. i .. " 期望 " .. tostring(g[1]) .. " 实际 " .. tostring(p and p.id))
    end
    if p then
        local dl = p.downlink
        if dl then
            if dl.addr ~= g[2] or dl.type ~= g[3] or (dl.count or 1) ~= g[4] or dl.fc ~= g[5] then
                cfg_ok = false
                print("  下行不一致: " .. tostring(p.id))
            end
        elseif g[2] ~= nil then
            cfg_ok = false
            print("  缺下行: " .. tostring(p.id))
        end
        local v = p.views and p.views[1]
        local grt = v and v.reg_type
        local ga  = v and v.addr
        if grt ~= g[6] or ga ~= g[7] then
            cfg_ok = false
            print("  上行不一致: " .. tostring(p.id) .. " 实际 " .. tostring(grt) .. "/" .. tostring(ga))
        end
    end
end
check("点位顺序与旧表一致", order_ok)
check("下行 + 上行配置全部一致", cfg_ok)

-- ---------- 装配 ----------
local ok, e2 = rt.init(raw, { meter_index = 1, up_slave_addr = 1, clock = os.time })
check("runtime 装配成功", ok == true, e2)

local blocks = collector.blocks(model)
-- FC04×6（6 块） + FC03 6400~6402(1 块) + 6433(1 块) + FC02×2（2 块） = 10 块
check("轮询块数 = 10（跳过只写命令）", #blocks == 10, #blocks)
local sum, has_fc5 = 0, false
for _, b in ipairs(blocks) do
    sum = sum + b.qty
    if b.fc == 5 then has_fc5 = true end
end
check("轮询寄存器总数 = 12", sum == 12, sum)
check("只写命令点不参与轮询", has_fc5 == false)

-- ---------- 采集 ----------
rt.store.write_down("unit_state", { 0x00A5 }, 0)
rt.store.write_down("cool_set_temp", { 22 }, 0)
rt.store.write_down("heat_set_temp", { 45 }, 0)
rt.store.write_down("ambient_temp", { 235 }, 0)   -- 23.5℃（0.1 单位，网关不换算）
rt.store.write_down("outlet_temp", { 0xFFF6 }, 0) -- -10（i16）
rt.store.write_down("return_temp", { 200 }, 0)
rt.store.write_down("run_mode", { 3 }, 0)
rt.store.write_down("defrost_comp_count", { 2 }, 0)
rt.store.write_down("water_flow_switch", { 1 }, 0)
rt.store.write_down("total_run_time", { 1234 }, 0)
rt.store.write_down("comm_fault", { 0 }, 0)
rt.store.write_down("module_setting", { 0x0102 }, 0)

check("i16 负温度采集", select(1, rt.get("outlet_temp")) == -10, select(1, rt.get("outlet_temp")))
check("派生点继承源值(制冷 22)", select(1, rt.get("cool_set_temp_up")) == 22)
check("派生点继承源值(环境 235)", select(1, rt.get("ambient_temp_up")) == 235)

-- ---------- 上行读取 ----------
local w = rt.read(1, 4, 0, 1)
check("读 AI 0 状态字", w and w[1] == 0x00A5, w and string.format("%04X", w[1]))

w = rt.read(1, 3, 1600, 2)   -- ao 1600 = 制冷设定 f32 22.0
check("读 AO 1600 制冷设定 f32", w and w[1] == 0x41B0 and w[2] == 0x0000,
      w and string.format("%04X %04X", w[1], w[2]))

w = rt.read(1, 3, 1602, 2)   -- 制热设定 f32 45.0
check("读 AO 1602 制热设定 f32", w and w[1] == 0x4234 and w[2] == 0x0000,
      w and string.format("%04X %04X", w[1], w[2]))

w = rt.read(1, 3, 1604, 1)   -- 模式
check("读 AO 1604 模式", w and w[1] == 3)

w = rt.read(1, 3, 1605, 1)   -- 模块设置
check("读 AO 1605 模块设置", w and w[1] == 0x0102, w and string.format("%04X", w[1]))

w = rt.read(1, 4, 1, 2)      -- 环境温度 f32 235.0
check("读 AI 1 环境温度 f32 235", w and w[1] == 0x436B and w[2] == 0x0000,
      w and string.format("%04X %04X", w[1], w[2]))

w = rt.read(1, 4, 3, 2)      -- 出水温度 f32 -10.0
check("读 AI 3 出水温度 f32 -10", w and w[1] == 0xC120 and w[2] == 0x0000,
      w and string.format("%04X %04X", w[1], w[2]))

-- DI / DO 区基址均为 3200（靠功能码区分）
w = rt.read(1, 2, 3200, 1)      -- 水流开关
check("读 DI 3200 水流开关", w and w[1] == 1)
w = rt.read(1, 2, 3201, 1)      -- 通讯故障
check("读 DI 3201 通讯故障", w and w[1] == 0)

-- 只写命令点读 -> 0x02
check("读只写命令点 DO 3200 -> 0x02", select(2, rt.read(1, 1, 3200, 1)) == 0x02)
check("读只写命令点 DO 3202 -> 0x02", select(2, rt.read(1, 1, 3202, 1)) == 0x02)

-- 一次读 6 个 AI 视图（0..8）
w = rt.read(1, 4, 0, 9)
check("AI 0~8 一次读 9 字", w ~= nil and #w == 9, w and #w)

-- ---------- 写穿透：可写派生点（f32 -> i16）----------
local captured = {}
rt.set_writer(function(point, words)
    captured[#captured + 1] = { id = point.id, words = words }
    return true
end)

local okw, werr = rt.write(1, 3, 1600, { 0x41B0, 0x0000 })   -- 写 22.0
check("写 AO 1600 (f32 22.0) 成功", okw == true, werr)
check("穿透目标 = cool_set_temp", captured[1] and captured[1].id == "cool_set_temp",
      captured[1] and captured[1].id)
check("穿值 = 22 (i16)", captured[1] and captured[1].words[1] == 22,
      captured[1] and captured[1].words[1])
check("缓存已回填 22", select(1, rt.get("cool_set_temp")) == 22)

-- 22.6 -> 23（远离 0 四舍五入）
captured = {}
okw = rt.write(1, 3, 1602, { 0x4234, 0xCCCD })   -- 45.2 -> 45
check("写 45.2 -> i16 45", okw == true and captured[1] and captured[1].words[1] == 45,
      captured[1] and captured[1].words[1])

-- 越界：f32 40000.0 -> i16 溢出 0x03，writer 不调用
captured = {}
local rc, rerr = rt.write(1, 3, 1600, { 0x471C, 0x4000 })  -- 40000.0
check("f32 40000 远超 i16 -> 0x03", rc == nil and rerr == 0x03, rerr)
check("越界时 writer 未被调用", #captured == 0)

-- 只读派生点写 -> 0x02
check("写只读派生点 AI 1 -> 0x02", select(2, rt.write(1, 4, 1, { 0x41B0, 0 })) == 0x02)

-- ---------- 写穿透：单寄存器点 ----------
captured = {}
okw = rt.write(1, 3, 1604, { 5 })   -- 模式 5
check("写 AO 1604 模式=5", okw == true and captured[1].id == "run_mode" and captured[1].words[1] == 5)

captured = {}
okw = rt.write(1, 3, 1605, { 0x0203 })   -- 模块设置
check("写 AO 1605 模块设置", okw == true and captured[1].words[1] == 0x0203)

-- ---------- 写穿透：只写命令点（线圈）----------
captured = {}
okw = rt.write(1, 1, 3200, { 1 })
check("写 DO 3200 启动命令", okw == true and captured[1].id == "power_on_cmd" and captured[1].words[1] == 1,
      captured[1] and captured[1].id)
captured = {}
okw = rt.write(1, 1, 3202, { 1 })
check("写 DO 3202 复位命令", okw == true and captured[1].id == "reset_cmd",
      captured[1] and captured[1].id)

-- 0xFF00（FC05 ON）归一为 1
captured = {}
okw = rt.write(1, 1, 3201, { 0xFF00 })
check("线圈 0xFF00 归一为 1", okw == true and captured[1].words[1] == 1,
      captured[1] and captured[1].words[1])

-- ---------- 一条 0x10 跨多个视图（旧固件支持，必须保留）----------
captured = {}
okw, werr = rt.write(1, 3, 1600, {
    0x4140, 0x0000,   -- 制冷 12.0
    0x4234, 0x0000,   -- 制热 45.0
    0x0001,           -- 模式 1
    0x0007,           -- 模块设置 7
})
check("0x10 跨 4 个视图整帧写入成功", okw == true, werr)
check("跨视图写 = 4 次穿透", #captured == 4, #captured)
check("段1 cool_set_temp=12", captured[1] and captured[1].id == "cool_set_temp" and captured[1].words[1] == 12,
      captured[1] and captured[1].words[1])
check("段2 heat_set_temp=45", captured[2] and captured[2].words[1] == 45)
check("段3 run_mode=1", captured[3] and captured[3].words[1] == 1)
check("段4 module_setting=7", captured[4] and captured[4].words[1] == 7)

-- 跨视图但其中一段非法（越界）-> 整帧不写
captured = {}
rc, rerr = rt.write(1, 3, 1600, {
    0x471C, 0x4000,   -- 制冷 40000.0 越界
    0x4234, 0x0000,   -- 制热 45.0
    0x0001, 0x0007,   -- 模式 / 模块
})
check("跨视图任一段越界 -> 0x03", rc == nil and rerr == 0x03, rerr)
check("越界时整帧零写入", #captured == 0, #captured)

-- 起点落在视图中间 -> 0x02
captured = {}
check("从视图中间开始写 -> 0x02", select(2, rt.write(1, 3, 1601, { 0, 0 })) == 0x02)
check("中间起点不写", #captured == 0)

-- 跨视图但包含只读视图 -> 0x02
captured = {}
check("跨只读视图写入 -> 0x02", select(2, rt.write(1, 4, 0, { 0 })) == 0x02)

-- ---------- 部分写 / 未映射 ----------
captured = {}
check("写 2 寄存器视图只给 1 个 -> 0x02", select(2, rt.write(1, 3, 1600, { 0 })) == 0x02)
check("未映射 AI 9 -> 0x02", select(2, rt.read(1, 4, 9, 1)) == 0x02)
check("未映射 DO 3203 -> 0x02", select(2, rt.read(1, 1, 3203, 1)) == 0x02)

-- ---------- MQTT 写入（走同一管线）----------
captured = {}
local mok = rt.mqtt_set(1, "cool_set_temp_up", 24.0)
check("MQTT 写派生点 24.0 -> 下行 24", mok == true and captured[1].words[1] == 24,
      captured[1] and captured[1].words[1])
captured = {}
mok = rt.mqtt_set(1, "module_setting", 300)
check("MQTT 写单寄存器点", mok == true and captured[1].words[1] == 300)
mok, werr = rt.mqtt_set(1, "power_on_cmd", 1)
check("MQTT 写只写命令点", mok == true)
mok, werr = rt.mqtt_set(1, "unit_state", 1)
check("MQTT 写只读点 -> readonly", mok == false and werr == "readonly", werr)

-- ---------- meter_index=2 偏移 100 ----------
local ok2 = rt.init(raw, { meter_index = 2, up_slave_addr = 1, clock = os.time })
check("meter_index=2 装配成功", ok2 == true)
check("AI 基址偏移到 100", select(2, rt.read(1, 4, 100, 1)) ~= 0x02)
check("原地址 0 不再映射", select(2, rt.read(1, 4, 0, 1)) == 0x02)
check("AO 基址偏移到 1700", select(2, rt.read(1, 3, 1700, 2)) ~= 0x02)

print(string.format("\n===== %s: %d/%d =====", fail == 0 and "ALL PASS" or "HAS FAIL", pass, pass + fail))
if fail > 0 then os.exit(1) end
