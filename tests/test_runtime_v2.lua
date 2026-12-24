--[[
@file    tests/test_runtime_v2.lua
@summary runtime_v2 装配与接口单元测试
@usage   lua tests/test_runtime_v2.lua
]]
if package and package.path then
    local arg0 = (arg and arg[0]) or ""
    local here = arg0:match("^(.*)[/\\][^/\\]+$")
    local root = (here and here:match("^(.*)[/\\][^/\\]+$")) or "."
    local dirs = { root, root .. "/codec", root .. "/data", root .. "/pt", root .. "/strategies" }
    local p = {}
    for _, d in ipairs(dirs) do
        p[#p + 1] = d .. "/?.lua"
        p[#p + 1] = d .. "/?/init.lua"
    end
    package.path = table.concat(p, ";") .. ";" .. package.path
end
if not log then log = { info = function() end, warn = function() end } end

local codec = require "mb_codec"
local rt = require "runtime_v2"
local PT3 = require "pt3_xian_meter"

local pass, fail = 0, 0
local function check(n, c, d)
    if c then pass = pass + 1; print("[PASS] " .. n)
    else fail = fail + 1; print("[FAIL] " .. n .. (d and ("  -> " .. d) or "")) end
end

-- 1. 格式识别
check("pt3 识别为新格式", rt.is_new(PT3) == true)
check("旧格式(有 regs) 识别为旧", rt.is_new({ meta = {}, regs = {} }) == false)
check("nil 不是新格式", rt.is_new(nil) == false)

-- 2. 装配
local ok, err = rt.init(PT3, { meter_index = 1, up_slave_addr = 1, clock = os.time })
check("runtime_v2 装配成功", ok == true, err)
check("ready 标记", rt.ready == true)
check("点位 6", #rt.model.points == 6)
check("轮询块 2", #rt.poll_blocks() == 2, "got " .. #rt.poll_blocks())

-- 3. 采集 -> 缓存 -> 上位机读
-- 块按起始地址取：0x07（p_raw，1 寄存器）、0x1D（正/反向电能连续，4 寄存器）
local blk_p, blk_e
for _, b in ipairs(rt.poll_blocks()) do
    if b.start == 0x07 then blk_p = b
    elseif b.start == 0x1D then blk_e = b end
end
check("块 0x07 与 0x1D 均存在", blk_p ~= nil and blk_e ~= nil)

rt.on_poll(blk_p, { 0xFB2E }, 0)                      -- p_raw = -1234（倒送）
rt.on_poll(blk_e, { 0x0001, 0x0000, 0x0000, 0x0000 }, 0)  -- 正向电能 65536

check("MQTT 读 p = -123.4（×0.1）",
      math.abs((rt.get("p") or 0) + 123.4) < 0.001, "got " .. tostring(rt.get("p")))
local wf = rt.read(1, 3, 6404, 2)
local vf = wf and codec.decode("f32", wf, { order = "ABCD" })
check("上位机读正向功率 0（倒送）", vf == 0, "got " .. tostring(vf))
local wr = rt.read(1, 3, 6406, 2)
local vr = wr and codec.decode("f32", wr, { order = "ABCD" })
check("上位机读反向功率 123.4", vr ~= nil and math.abs(vr - 123.4) < 0.001, "got " .. tostring(vr))
local we = rt.read(1, 3, 6400, 2)
local ve = we and codec.decode("f32", we, { order = "ABCD" })
check("上位机读电能 65536（原值）", ve ~= nil and math.abs(ve - 65536) < 0.01, "got " .. tostring(ve))

-- 4. 表3 全只读：MQTT 写应被拒
local wok, reason = rt.mqtt_set(1, "energy_forward_active", 220)
check("表3 MQTT 写只读点被拒", wok == false and reason == "readonly", "reason=" .. tostring(reason))
check("未知 tag", (rt.mqtt_set(1, "nope", 1)) == false)

-- 5. 未映射地址 -> 0x02
local w6, c6 = rt.read(1, 3, 6410, 2)   -- 6410 及之后未映射
check("未映射地址 -> 0x02", w6 == nil and c6 == 0x02, "code=" .. tostring(c6))

-- 6. 运行期绑定 writer 不报错（表3 无写点，仅验证接口）
check("set_writer 可用", rt.set_writer(function() return true end) == true)

-- 7. 二次装配使用 meter_index=2
local ok2 = rt.init(PT3, { meter_index = 2, up_slave_addr = 1, clock = os.time })
check("meter_index=2 装配", ok2 == true)
local e2 = rt.index.lookup(1, 3, 6500)
check("索引基址 6500", e2 ~= nil and e2.point_id == "energy_forward_active")
check("6400 已不再映射", rt.index.lookup(1, 3, 6400) == nil)

print("")
if fail == 0 then print(string.format("===== ALL PASS: %d/%d =====", pass, pass))
else
    print(string.format("===== RESULT: %d passed, %d FAILED =====", pass, fail))
    if os and os.exit then os.exit(1) end
end
