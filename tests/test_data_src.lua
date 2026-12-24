--[[
data_src 单元测试（PC 端，无硬件）
运行：lua tests/test_data_src.lua
]]
package.path = "./?.lua;./data/?.lua;./pt/?.lua;./codec/?.lua;./strategies/?.lua;" .. package.path

-- 设备环境桩
log = { info = function() end, warn = function() end, error = function() end }

local rt = require "runtime_v2"
local ds = require "data_src"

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

-- ---------- 装配表 3 ----------
local ok, err = rt.init(require("pt3_xian_meter"), {
    meter_index = 1, up_slave_addr = 1, clock = os.time,
})
assert(ok, err)

rt.store.write_down("energy_forward_active", { 0x0001, 0xE240 }, 0)  -- 123456
rt.store.write_down("energy_reverse_active", { 0x0000, 0xFF98 }, 0)  -- 65432
rt.store.write_down("p_raw", { 0x04D2 }, 0)                         -- 1234 → 工程值 123.4

check("ds.ready()", ds.ready() == true)

-- ---------- point_values 载荷 ----------
-- 表 3 共 6 个点位：p_raw / 正向反向电能 / p（×0.1）/ 正向反向功率派生
local pv = ds.point_values()
local by = {}
for _, p in ipairs(pv) do by[p.tag] = p end

check("点位数量 = 6", #pv == 6, #pv)
check("6 个 tag 全部上报", by.p_raw and by.p and by.energy_forward_active
      and by.energy_reverse_active and by.p_forward and by.p_reverse)

-- 多寄存器点：values[1] 语义值 + values[2] 原始低字（与旧 store 载荷一致）
check("电能 values[1] = 123456", by.energy_forward_active and by.energy_forward_active.values[1] == 123456,
      by.energy_forward_active and by.energy_forward_active.values[1])
check("电能 values[2] = 原始低字 0xE240", by.energy_forward_active and by.energy_forward_active.values[2] == 0xE240,
      by.energy_forward_active and by.energy_forward_active.values[2])
check("电能 dev_id = 1", by.energy_forward_active and by.energy_forward_active.dev_id == 1)

-- 派生点：只有首值，ts 取源点
check("p_raw = 1234（原始值）", by.p_raw and by.p_raw.values[1] == 1234,
      by.p_raw and by.p_raw.values[1])
check("p = 123.4（×0.1 工程值）", by.p and math.abs(by.p.values[1] - 123.4) < 0.001,
      by.p and by.p.values[1])
check("p_forward = 123.4", by.p_forward and math.abs(by.p_forward.values[1] - 123.4) < 0.001,
      by.p_forward and by.p_forward.values[1])
check("p_forward 单值载荷", by.p_forward and #by.p_forward.values == 1,
      by.p_forward and #by.p_forward.values)
check("p_forward ts 继承源点", by.p_forward and by.p_raw.ts == by.p_forward.ts,
      tostring(by.p_raw and by.p_raw.ts) .. " vs " .. tostring(by.p_forward and by.p_forward.ts))
check("p_reverse = 0", by.p_reverse and by.p_reverse.values[1] == 0,
      by.p_reverse and by.p_reverse.values[1])

-- ---------- slot_of / has_tag ----------
local slot = ds.slot_of(1, "p")
check("slot_of 值", slot and math.abs(slot.data - 123.4) < 0.001, slot and slot.data)
check("slot_of 质量位正常", slot and slot.errcode == 0, slot and slot.errcode)
check("slot_of 时间戳 > 0", slot and (slot.ts or 0) > 0, slot and slot.ts)

check("has_tag 存在", ds.has_tag(1, "p") == true)
check("has_tag p_raw 存在", ds.has_tag(1, "p_raw") == true)
check("has_tag 不存在", ds.has_tag(1, "no_such_tag") == false)
check("has_tag dev 不存在", ds.has_tag(9, "p") == false)

-- ---------- 写入 ----------
local wok, wreason = ds.set_by_tag(1, "p", 100)
check("只读点写入被拒", (not wok) and wreason == "readonly", tostring(wreason))

local wok2, wreason2 = ds.set_by_tag(1, "no_such_tag", 100)
check("不存在 tag -> not_found", (not wok2) and wreason2 == "not_found", tostring(wreason2))

print(string.format("\n===== %s: %d/%d =====", fail == 0 and "ALL PASS" or "HAS FAIL", pass, pass + fail))
if fail > 0 then os.exit(1) end
