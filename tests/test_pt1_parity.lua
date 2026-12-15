--[[
1 号点表（EHV 本机 4DI/4DO）迁移对照测试
运行：lua tests/test_pt1_parity.lua
重点：local_gpio 下行、地址展开、本地采样入库、线圈写、只读视图拒写
（PC 端不需要 GPIO：采样与写穿透都用桩替代）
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

-- 旧 EHV 点表金标准：tag, 下行 ch, 下行 rw, 上行 reg_type, 上行 PDU
local GOLDEN = {
    { "run_state_fb",    1, "r",  2, 0 },
    { "fault_alarm",     2, "r",  2, 1 },
    { "onoff_src_stat",  3, "r",  2, 2 },
    { "onoff_cmd",       1, "rw", 1, 0 },
}

local raw = require "pt1_ehv_pump"
local model, err = schema.load(raw, { strategies = require("strategy_registry") })
check("schema.load 通过", model ~= nil, err)
check("点位总数 = 4", model and #model.points == 4, model and #model.points)
check("下行点数 = 4", model and #model.downlinks == 4, model and #model.downlinks)
check("上行视图数 = 4", model and #model.views == 4, model and #model.views)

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
check("点位顺序与旧表一致", order_ok)
check("下行/视图字段与旧表一致", cfg_ok)

-- ============================================================
-- 1. 装配（meter_index=1）
-- ============================================================
local ok, ierr = rt.init(raw, { meter_index = 1, up_slave_addr = nil, clock = os.time })
check("runtime_v2 装配成功", ok == true, ierr)
check("ready 标记", rt.ready == true)
check("上行从站地址 = 240", rt.up_devs()[1] == 240, rt.up_devs()[1])
check("无 Modbus 轮询块", #rt.poll_blocks() == 0, #rt.poll_blocks())
check("本地采集块 = 4", #rt.local_blocks() == 4, #rt.local_blocks())

-- 地址展开：DI 0/1/2，DO 0，都在 240 下
-- 注意：3 个 DI 是 3 个独立视图，一次读跨越它们由 rt.read 逐地址求值支持，
--       addr_index.resolve（写用）会按"跨视图"拒绝，这里用 lookup 逐地址验证
local names = {}
for a = 0, 2 do
    local e = rt.index.lookup(240, 2, a)
    names[#names + 1] = e and e.point_id or "nil"
end
check("DI 0..2 逐地址映射", table.concat(names, ",") == "run_state_fb,fault_alarm,onoff_src_stat",
      table.concat(names, ","))
local rdo = rt.index.resolve(240, 1, 0, 1, "r")
check("DO 0 → onoff_cmd", rdo and rdo[1].point_id == "onoff_cmd", rdo and rdo[1].point_id)

-- ============================================================
-- 2. 未采样前：读应返回 0x06（从站忙，尚未采集）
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
-- 4. 写：Modbus FC05 → writer 桩 → 回填缓存
-- ============================================================
local wrote = {}
rt.set_writer(function(p, words)
    wrote[#wrote + 1] = { id = p.id, ch = p.downlink.ch, v = words[1] }
    return true
end)

local okw = rt.write(240, 1, 0, { 1 })
check("FC05 写线圈成功", okw == true)
check("writer 收到 ch=1 v=1", wrote[1] and wrote[1].id == "onoff_cmd"
      and wrote[1].ch == 1 and wrote[1].v == 1,
      wrote[1] and (wrote[1].id .. "/" .. tostring(wrote[1].ch) .. "/" .. tostring(wrote[1].v)))
local wr = rt.read(240, 1, 0, 1)
check("写后读回 = 1", wr and wr[1] == 1, wr and wr[1])

-- MQTT 通道写同一个点（MQTT 设备号 = up_dev_id = 1 / tag=onoff_cmd）
local mok, mreason = rt.mqtt_set(1, "onoff_cmd", 0)
check("MQTT 写 onoff_cmd 成功", mok == true, mreason)
check("MQTT 写后读回 = 0", (rt.read(240, 1, 0, 1) or {})[1] == 0)

-- ============================================================
-- 5. 非法写：只读 DI / 未映射地址 / 未知 tag
-- ============================================================
local wok, wcode = rt.write(240, 2, 0, { 1 })
check("写只读 DI → 0x02", wok == nil and wcode == 0x02, "code=" .. tostring(wcode))

local wok2, wcode2 = rt.write(240, 1, 5, { 1 })
check("写未映射线圈地址 → 0x02", wok2 == nil and wcode2 == 0x02, "code=" .. tostring(wcode2))

local wok3, wcode3 = rt.write(240, 1, 0, { 1, 0 })
check("跨到未映射地址(0,1) → 0x02", wok3 == nil and wcode3 == 0x02, "code=" .. tostring(wcode3))

local mok2, mreason2 = rt.mqtt_set(1, "no_such_tag", 1)
check("MQTT 未知 tag → not_found", mok2 == false and mreason2 == "not_found", tostring(mreason2))

-- MQTT 设备号恒为 1（up_dev_id），与下行 local_gpio 标签 240 解耦
local ds1 = require "data_src"
check("点表声明 up_dev_id = 1", rt.model.meta.up_dev_id == 1, rt.model.meta.up_dev_id)
check("data_src 设备号 = 1（不是 240）",
      ds1.dev_of(rt.get_point("run_state_fb")) == 1, ds1.dev_of(rt.get_point("run_state_fb")))
check("has_tag(1,'run_state_fb') = true", ds1.has_tag(1, "run_state_fb") == true)
check("has_tag(240,'run_state_fb') = false（240 不进 MQTT）", ds1.has_tag(240, "run_state_fb") == false)

-- ============================================================
-- 6. meter_index=2 → 全体地址 +100
-- ============================================================
local ok2 = rt.init(raw, { meter_index = 2, clock = os.time })
check("meter_index=2 装配", ok2 == true)
local e2 = rt.index.lookup(240, 2, 100)
check("DI 基址偏移到 100", e2 ~= nil and e2.point_id == "run_state_fb")
check("DI 0 已不再映射", rt.index.lookup(240, 2, 0) == nil)
check("DO 基址偏移到 100", rt.index.lookup(240, 1, 100) ~= nil)

print("")
if fail == 0 then print(string.format("===== ALL PASS: %d/%d =====", pass, pass))
else
    print(string.format("===== RESULT: %d passed, %d FAILED =====", pass, fail))
    if os and os.exit then os.exit(1) end
end
