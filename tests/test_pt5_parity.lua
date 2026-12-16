--[[
5 号点表（德力西电表）迁移对照测试
运行：lua tests/test_pt5_parity.lua
重点：同一 pos_neg 策略，表 5 用 u32 视图（表 3 用 f32），上行编码不同
]]
package.path = "./?.lua;./data/?.lua;./pt/?.lua;./codec/?.lua;./strategies/?.lua;" .. package.path

log = { info = function() end, warn = function() end, error = function() end }

local schema     = require "point_schema"
local collector  = require "collector"
local rt         = require "runtime_v2"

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

-- 表 5 保留的 5 个点位（顺序 / 下行地址 / 类型 / 字数 / 上行偏移）
-- 2026.12.15 按上位机协议精简：只保留 4 个上行参数 + 派生源 p，
-- 原有分相电压电流、分相功率、无功/视在、功率因数、频率、参数区等仅采集点已删除。
local GOLDEN = {
    { "energy_forward_active",  0x000A, "u32", 2, 0  },
    { "energy_reverse_active",  0x0014, "u32", 2, 2  },
    { "p",                      0x0309, "i16", 1, nil },
    { "p_forward",              nil,    "u32", 2, 4  },
    { "p_reverse",              nil,    "u32", 2, 6  },
}

local raw = require "pt5_dtsu6606"
local model, err = schema.load(raw, { strategies = require("strategy_registry") })
check("schema.load 通过", model ~= nil, err)
check("点位总数 = 5", model and #model.points == 5, model and #model.points)
check("上行视图数 = 4", model and #model.views == 4, model and #model.views)

local order_ok, addr_ok = true, true
for i, g in ipairs(GOLDEN) do
    local p = model.points[i]
    if not p or p.id ~= g[1] then order_ok = false end
    if p then
        local dl = p.downlink
        if dl then
            if dl.addr ~= g[2] or dl.type ~= g[3] or (dl.count or 1) ~= g[4] then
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
check("点位顺序与旧表一致", order_ok)
check("5 点下行/上行配置全部一致", addr_ok)

-- ---------- 装配与轮询块 ----------
local ok, e2 = rt.init(raw, { meter_index = 1, up_slave_addr = 1, clock = os.time })
check("runtime 装配成功", ok == true, e2)
local blocks = collector.blocks(model)
-- 0x000A / 0x0014 / 0x0309 三段互不连续，各成一块
check("轮询块数 = 3", #blocks == 3, #blocks)
local sum = 0
for _, b in ipairs(blocks) do sum = sum + b.qty end
check("轮询寄存器总数 = 5", sum == 5, sum)

-- ---------- 电能原值透传（u32 高位在前）----------
rt.store.write_down("energy_forward_active", { 0x0001, 0xE240 }, 0)  -- 123456
local w = rt.read(1, 3, 6400, 2)
check("电能原值透传", w and w[1] == 0x0001 and w[2] == 0xE240,
      w and string.format("%04X %04X", w[1], w[2]))
check("电能语义值", select(1, rt.get("energy_forward_active")) == 123456,
      select(1, rt.get("energy_forward_active")))

-- ---------- 派生功率：u32 视图（表 3 是 f32）----------
rt.store.write_down("p", { 0xFE0C }, 0)   -- -500
local wf = rt.read(1, 3, 6404, 2)
check("p=-500 正向功率 = 0", wf and wf[1] == 0 and wf[2] == 0,
      wf and string.format("%04X %04X", wf[1], wf[2]))
local wr = rt.read(1, 3, 6406, 2)
check("p=-500 反向功率 = 500", wr and wr[1] == 0x0000 and wr[2] == 0x01F4,
      wr and string.format("%04X %04X", wr[1], wr[2]))

rt.store.write_down("p", { 0x01F4 }, 0)   -- 500
local wf2 = rt.read(1, 3, 6404, 2)
check("p=500 正向功率 = 500", wf2 and wf2[2] == 0x01F4,
      wf2 and string.format("%04X %04X", wf2[1], wf2[2]))
local wr2 = rt.read(1, 3, 6406, 2)
check("p=500 反向功率 = 0", wr2 and wr2[1] == 0 and wr2[2] == 0,
      wr2 and string.format("%04X %04X", wr2[1], wr2[2]))

-- 饱和：p = -32768 -> 反向 32767
rt.store.write_down("p", { 0x8000 }, 0)
local wr3 = rt.read(1, 3, 6406, 2)
check("p=-32768 饱和 32767", wr3 and wr3[2] == 32767, wr3 and string.format("%04X", wr3[2]))

-- ---------- 跨视图读 ----------
rt.store.write_down("energy_reverse_active", { 0x0000, 0xFF98 }, 0)  -- 65432
local wall = rt.read(1, 3, 6400, 8)
check("跨 4 视图一次读 8 字", wall ~= nil and #wall == 8, wall and #wall)

-- 未采集点位导致的整帧异常（ts==0 -> 0x06）
rt.store.write_down("energy_forward_active", { 0xDEAD, 0 }, 0x0B)  -- 制造一次采集失败
check("采集失败 -> 0x0B", select(2, rt.read(1, 3, 6400, 2)) == 0x0B)

-- ---------- 只读 / 未映射 ----------
check("只读拒写 0x02", select(2, rt.write(1, 3, 6400, { 1, 2 })) == 0x02)
check("未映射 0x02", select(2, rt.read(1, 3, 6410, 1)) == 0x02)

-- ---------- i16 负值采集 ----------
rt.store.write_down("p", { 0xFFF6 }, 0)   -- -10
check("i16 负值带符号", select(1, rt.get("p")) == -10, select(1, rt.get("p")))

print(string.format("\n===== %s: %d/%d =====", fail == 0 and "ALL PASS" or "HAS FAIL", pass, pass + fail))
if fail > 0 then os.exit(1) end
