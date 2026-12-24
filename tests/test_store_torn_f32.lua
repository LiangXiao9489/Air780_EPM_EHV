--[[
@file    tests/test_store_torn_f32.lua
@summary point_store 的 f32「半更新坏帧」保护测试（PC 端 Lua 5.3+ 运行）
@usage   在工程根目录执行：lua tests/test_store_torn_f32.lua

背景（现场实测）：
  舍尔德超声波热表刷新寄存器时先清零高字、再写入新值；
  读请求恰好落在两步之间时，读到「高字 0x0000 + 上一次的低字」，
  按 IEEE754 解码必然得到非规格化数（|v| < 1.18e-38），上位机显示成 e-41。
  真实样本：正确值 5.208486 应为 40 A6 AB EB，坏帧读到 00 00 91 31
           （0x9131 是 5.2052 的低字），重组后应为 0x40A6 9131 = 5.2052。
]]
-- 路径自举（模拟 LuatOS 递归 require）
if package and package.path then
    local arg0 = (arg and arg[0]) or ""
    local here = arg0:match("^(.*)[/\\][^/\\]+$")
    local root = (here and here:match("^(.*)[/\\][^/\\]+$")) or "."
    local dirs = { root, root .. "/codec", root .. "/data", root .. "/strategies" }
    local p = {}
    for _, d in ipairs(dirs) do
        p[#p + 1] = d .. "/?.lua"
        p[#p + 1] = d .. "/?/init.lua"
    end
    package.path = table.concat(p, ";") .. ";" .. package.path
end

-- LuatOS 用全局 log；PC 端测试桩
if not log then
    log = { info = function() end, warn = function() end, error = function() end }
end

local point_store = require "point_store"

local pass, fail = 0, 0
local failures = {}
local function check(name, cond, detail)
    if cond then pass = pass + 1; print("[PASS] " .. name)
    else fail = fail + 1; failures[#failures + 1] = name
        print("[FAIL] " .. name .. (detail and ("  -> " .. detail) or "")) end
end

local function near(a, b, eps)
    return type(a) == "number" and type(b) == "number" and math.abs(a - b) <= (eps or 1e-4)
end

local t_now = 1000
local function clock() t_now = t_now + 1; return t_now end

local function new_model()
    local pts = {
        { id = "heat_flow", downlink = { dev = 1, fc = 3, addr = 3, type = "f32", count = 2, rw = "r" } },
        { id = "flow",      downlink = { dev = 1, fc = 3, addr = 1, type = "f32", count = 2, rw = "r" } },
        { id = "cnt",       downlink = { dev = 1, fc = 3, addr = 5, type = "u32", count = 2, rw = "r" } },
    }
    local by_id = {}
    for _, p in ipairs(pts) do by_id[p.id] = p end
    return { points = pts, by_id = by_id }
end

-- ============================================================
-- 1. 正常帧基线
-- ============================================================
do
    point_store.init(new_model(), { clock = clock })
    local ok = point_store.write_down("heat_flow", { 0x40A6, 0xABEB }, 0)
    local v = point_store.get("heat_flow")
    check("正常帧写入成功", ok == true)
    check("正常帧 40A6ABEB = 5.208486", near(v, 5.208486), tostring(v))
end

-- ============================================================
-- 2. 半更新坏帧：用上次高字重组
-- ============================================================
do
    point_store.init(new_model(), { clock = clock })
    point_store.write_down("heat_flow", { 0x40A6, 0xABEB }, 0)   -- 上次有效帧
    local ok = point_store.write_down("heat_flow", { 0x0000, 0x9131 }, 0)
    local v = point_store.get("heat_flow")
    local raw = point_store.get_raw("heat_flow")
    check("坏帧仍按成功返回（已重组）", ok == true, tostring(ok))
    check("重组后 = 5.205224（不是 5.2e-41）", near(v, 5.2052236), tostring(v))
    check("重组后缓存高字恢复为 0x40A6", raw and raw[1] == 0x40A6,
          raw and string.format("0x%04X", raw[1] or 0))
    check("重组后缓存低字保持本次的 0x9131", raw and raw[2] == 0x9131,
          raw and string.format("0x%04X", raw[2] or 0))
end

-- ============================================================
-- 3. 负值侧的非规格化帧（高字 0x8000）同样被拦截并重组
-- ============================================================
do
    point_store.init(new_model(), { clock = clock })
    point_store.write_down("flow", { 0x438D, 0x1E63 }, 0)          -- 约 282.2
    local ok = point_store.write_down("flow", { 0x8000, 0x1234 }, 0)
    local v = point_store.get("flow")
    check("负非规格化帧按成功返回（已重组）", ok == true, tostring(ok))
    check("负非规格化帧重组后回到 282 量级", near(v, 282.14, 0.5), tostring(v))
end

-- ============================================================
-- 3b. NaN 属于合法浮点载荷，按原值透传原则不拦截
-- ============================================================
do
    point_store.init(new_model(), { clock = clock })
    point_store.write_down("heat_flow", { 0x40A6, 0xABEB }, 0)
    local ok = point_store.write_down("heat_flow", { 0x7FC0, 0x0001 }, 0)
    local raw = point_store.get_raw("heat_flow")
    check("NaN 帧写入成功且原样保留", ok == true and raw[1] == 0x7FC0 and raw[2] == 0x0001,
          raw and string.format("%04X %04X", raw[1], raw[2]))
end

-- ============================================================
-- 4. 没有上一次有效帧时：丢弃坏帧，置 0x0B，不透传坏值
-- ============================================================
do
    point_store.init(new_model(), { clock = clock })
    local ok, err = point_store.write_down("heat_flow", { 0x0000, 0x9131 }, 0)
    local v, e = point_store.get("heat_flow")
    check("无上次有效帧 → 返回 false", ok == false, tostring(ok))
    check("拒绝原因 = torn_f32", err == "torn_f32", tostring(err))
    check("丢弃后不产生语义值", v == nil, tostring(v))
    check("丢弃后错误码 = 0x0B", e == 0x0B, tostring(e))
end

-- ============================================================
-- 5. 合法 0.0 不被误判
-- ============================================================
do
    point_store.init(new_model(), { clock = clock })
    point_store.write_down("heat_flow", { 0x40A6, 0xABEB }, 0)
    local ok = point_store.write_down("heat_flow", { 0x0000, 0x0000 }, 0)
    local v, e = point_store.get("heat_flow")
    check("0.0 正常写入（不触发保护）", ok == true and v == 0 and e == 0,
          "v=" .. tostring(v) .. " e=" .. tostring(e))
end

-- ============================================================
-- 6. u32 点位不受影响（低字随机是表的真故障，不做任何"修复"）
-- ============================================================
do
    point_store.init(new_model(), { clock = clock })
    point_store.write_down("cnt", { 0x0002, 0x94FC }, 0)
    local v1 = point_store.get("cnt")
    point_store.write_down("cnt", { 0x0000, 0x9131 }, 0)
    local v2 = point_store.get("cnt")
    check("u32 首帧 = 169212", v1 == 169212, tostring(v1))
    check("u32 次帧原样保留 37169（不重组）", v2 == 37169, tostring(v2))
end

-- ============================================================
-- 7. 总线失败（errcode != 0）不走保护逻辑
-- ============================================================
do
    point_store.init(new_model(), { clock = clock })
    point_store.write_down("heat_flow", { 0x40A6, 0xABEB }, 0)
    local ok = point_store.write_down("heat_flow", { 0xFFFF, 0xFFFF }, 0x0B)
    local v, e = point_store.get("heat_flow")
    check("总线失败按失败处理", ok == true and e == 0x0B, "e=" .. tostring(e))
end

print(string.format("\n==== %d passed, %d failed ====", pass, fail))
if fail > 0 then
    print("FAILED: " .. table.concat(failures, ", "))
    os.exit(1)
end
