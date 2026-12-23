--[[
4 号点表（热表）迁移对照测试
运行：lua tests/test_pt4_parity.lua
]]
package.path = "./?.lua;./data/?.lua;./pt/?.lua;./codec/?.lua;./strategies/?.lua;" .. package.path

log = { info = function() end, warn = function() end, error = function() end }

local schema    = require "point_schema"
local addr_index = require "addr_index"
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

-- 表 4 的 6 个点位（顺序、下行地址、类型、字数、上行偏移）
-- 2026.12.15 按上位机协议精简：只保留 6 个上位机需要的参数，
-- 原有的流速/声速/正反向累积量整数与小数分量/瞬时量小数分量等 12 个仅采集点已删除。
local GOLDEN = {
    { "flow",           0x01, "f32", 2, 6  },
    { "heat_flow",      0x03, "f32", 2, 2  },
    { "flow_net",       0x19, "u32", 2, 4  },
    { "heat_net",       0x1D, "u32", 2, 0  },
    { "temp_supply",    0x21, "f32", 2, 10 },
    { "temp_return",    0x23, "f32", 2, 8  },
}

-- ---------- 结构对照 ----------
local raw = require "pt4_heat_meter"
local model, err = schema.load(raw, { strategies = require("strategy_registry") })
check("schema.load 通过", model ~= nil, err)
check("点位总数 = 6", model and #model.points == 6, model and #model.points)
check("上行视图数 = 6", model and #model.views == 6, model and #model.views)

local order_ok, addr_ok = true, true
for i, g in ipairs(GOLDEN) do
    local p = model.points[i]
    if not p or p.id ~= g[1] then order_ok = false end
    if p then
        local dl = p.downlink
        if not dl or dl.addr ~= g[2] or dl.type ~= g[3] or (dl.count or 1) ~= g[4] then
            addr_ok = false
            print("  点位不一致: " .. tostring(p.id))
        end
        local v = p.views and p.views[1]
        local got = v and v.addr or nil
        if got ~= g[5] then
            addr_ok = false
            print("  上行偏移不一致: " .. tostring(p.id) .. " 期望 " .. tostring(g[5]) .. " 实际 " .. tostring(got))
        end
    end
end
check("点位顺序与旧表一致", order_ok)
check("6 点下行地址/类型/字数/上行偏移全部一致", addr_ok)

-- ---------- 区间与轮询块 ----------
-- 0x01~0x04（flow + heat_flow 连续）、0x19、0x1D、0x21~0x24（供水+回水连续）→ 4 块
local ok, e2 = rt.init(raw, { meter_index = 1, up_slave_addr = 1, clock = os.time })
check("runtime 装配成功", ok == true, e2)

local blocks = collector.blocks(model)
check("轮询块 = 4（两处连续段合并 + 两个独立地址）", #blocks == 4, #blocks)
check("块1 起始 0x01 / 4 寄存器 / 2 点位",
      blocks[1] and blocks[1].start == 0x01 and blocks[1].qty == 4 and #blocks[1].points == 2,
      blocks[1] and (string.format("start=0x%02X qty=%d pts=%d",
          blocks[1].start, blocks[1].qty, #blocks[1].points)))
check("块4 起始 0x21 / 4 寄存器 / 2 点位",
      blocks[4] and blocks[4].start == 0x21 and blocks[4].qty == 4 and #blocks[4].points == 2,
      blocks[4] and (string.format("start=0x%02X qty=%d pts=%d",
          blocks[4].start, blocks[4].qty, #blocks[4].points)))
local sum = 0
for _, b in ipairs(blocks) do sum = sum + b.qty end
check("轮询寄存器总数 = 12", sum == 12, sum)

-- ---------- 累计量：下行 LONG(u32) → 上行 Real(f32) 转换（按上位机协议） ----------
-- 上位机协议 44801/44805 声明为 Real，热表实际是 LONG，由网关重编码成浮点
rt.store.write_down("heat_net", { 0x1234, 0x5678 }, 0)   -- u32 = 305419896
local w, code = rt.read(1, 3, 4800, 2)
check("u32 累计热量转 f32", w and w[1] == 0x4D91 and w[2] == 0xA2B4,
      w and string.format("%04X %04X code=%s", w[1], w[2], tostring(code)))
check("u32 语义值不变", select(1, rt.get("heat_net")) == 0x12345678,
      select(1, rt.get("heat_net")))

-- f32 NaN 载荷：重编码会被规范化（低字变 0），透传必须保留原始低字
rt.store.write_down("temp_supply", { 0x7FC0, 0x0001 }, 0)
local w2 = rt.read(1, 3, 4810, 2)
check("f32 原值透传保低字", w2 and w2[1] == 0x7FC0 and w2[2] == 0x0001,
      w2 and string.format("%04X %04X", w2[1], w2[2]))

-- f32 正常值
rt.store.write_down("flow", { 0x4123, 0x4567 }, 0)   -- ≈10.204
local w3 = rt.read(1, 3, 4806, 2)
check("f32 正常值透传", w3 and w3[1] == 0x4123 and w3[2] == 0x4567,
      w3 and string.format("%04X %04X", w3[1], w3[2]))

-- 跨 6 个视图一次读（上位机常见行为）
rt.store.write_down("heat_flow", { 0x4000, 0x0000 }, 0)   -- 2.0
rt.store.write_down("flow_net",  { 0x0000, 0x03E8 }, 0)   -- 1000 → f32 0x447A 0x0000
rt.store.write_down("temp_return", { 0x4248, 0x0000 }, 0) -- 50.0
local w4 = rt.read(1, 3, 4800, 12)
check("跨 6 视图一次读成功", w4 ~= nil and #w4 == 12, w4 and #w4)
check("跨视图内容正确", w4 and w4[1] == 0x4D91 and w4[3] == 0x4000 and w4[5] == 0x447A
      and w4[9] == 0x4248,
      w4 and "首值异常")

-- ---------- meter_index 偏移 ----------
local ok2, e3 = rt.init(raw, { meter_index = 2, up_slave_addr = 1, clock = os.time })
check("meter_index=2 装配成功", ok2 == true, e3)
rt.store.write_down("heat_net", { 0, 0x03E8 }, 0)   -- u32 = 1000 → f32 0x447A 0x0000
local w5 = rt.read(1, 3, 4900, 2)
check("meter_index=2 基址 4900", w5 ~= nil and w5[1] == 0x447A,
      w5 and string.format("%04X %04X", w5[1], w5[2]))
check("meter_index=2 旧基址 4800 不映射", rt.read(1, 3, 4800, 2) == nil)

-- ---------- 只读与未映射 ----------
check("只读点写入被拒 0x02", select(2, rt.write(1, 3, 4800, { 1, 2 })) == 0x02)
check("未映射地址 0x02", select(2, rt.read(1, 3, 4900 + 12, 1)) == 0x02)

print(string.format("\n===== %s: %d/%d =====", fail == 0 and "ALL PASS" or "HAS FAIL", pass, pass + fail))
if fail > 0 then os.exit(1) end
