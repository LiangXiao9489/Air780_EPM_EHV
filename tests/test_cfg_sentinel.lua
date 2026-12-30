--[[
@module  test_cfg_sentinel
@summary 验证 point_table_id=9999（出厂未配置哨兵值）能被平台 set 接受，
         而 1/100 等非法值被拒绝。PC 端无硬件，用桩加载 cfg.lua。
@version 1.0
@date    2026.12.14
@usage   lua tests/test_cfg_sentinel.lua
]]
package.path = "./?.lua;./data/?.lua;./modbus/?.lua;./board/?.lua;./pt/?.lua;./wireless/mqtt/?.lua;./wireless/mqtt/protocol/?.lua;" .. package.path

-- ===== 设备环境桩 =====
log     = { info = function() end, warn = function() end, error = function() end, debug = function() end }
sys     = { taskInit = function() end, taskInitEx = function() end, subscribe = function() end,
            publish = function() end, wait = function() end }
mobile  = { imei = function() return "" end, iccid = function() return "" end, csq = function() return 0 end }
socket  = { localIP = function() return "0.0.0.0" end, LWIP_GP = 1 }
mcu     = { ticks = function() return 0 end, unique_id = function() return { toHex = function() return "DEADBEEF" end } end }
rtos    = { reboot = function() end, bsp = function() return "air780e" end }
VERSION = "1.261214.3"

-- board 桩：EPM 板型，u1/u2 启用
local board_stub = {
    is_epm = true, is_ehv = false, name = "EPM",
    profile = {
        model = "EPM",
        write_enable_key = "write_through_en",
        ports = {
            u1 = { enabled = true },
            u2 = { enabled = true },
        },
    },
}
package.preload["board"] = function() return board_stub end

-- config 桩：记录 set，get 返回当前值
local cfg_mem = {}
local config_stub = {
    get = function(k) return cfg_mem[k] end,
    set = function(k, v) cfg_mem[k] = v end,
    has = function() return false end,
    -- 换表即覆写的落盘逻辑在 test_port_bind.lua 单独验证，这里只关心 set 校验
    bind_port_params = function() return {} end,
}
package.preload["config"] = function() return config_stub end

-- topics 桩
package.preload["topics"] = function() return { SN = "DEADBEEF" } end

-- up / ack / sender 桩：捕获 setack 的 r
local captured_setack = nil
package.preload["up"] = function()
    return { with_time = function(t, ti, d) return { t = t, ti = ti, d = d } end }
end
package.preload["ack"] = function()
    return { build = function(kind, dev, r, mid)
        if kind == "setack" then captured_setack = { dev = dev, r = r, mid = mid } end
        return kind
    end }
end
package.preload["sender"] = function()
    return { publish = function() end }
end

-- 装载待测模块
local cfg = require "cfg"

local pass, fail = 0, 0
local function check(name, cond, detail)
    if cond then pass = pass + 1; print("[PASS] " .. name)
    else fail = fail + 1; print("[FAIL] " .. name .. (detail and ("  -> " .. tostring(detail)) or "")) end
end

local function set_one(tag, val)
    captured_setack = nil
    cfg_mem = {}
    cfg.on_set("DEADBEEF", { [tag] = val, mid = 1 })
    return captured_setack
end

-- 合法已注册编号
local r = set_one("point_table_id", 6)
check("set point_table_id=6 成功", r and r.r and r.r.success == "all", tostring(r and r.r))
check("set point_table_id=6 落盘", cfg_mem.point_table_id == 6)

-- 哨兵值 9999 应放行
r = set_one("point_table_id", 9999)
check("set point_table_id=9999 成功（哨兵放行）", r and r.r and r.r.success == "all", tostring(r and r.r))
check("set point_table_id=9999 落盘", cfg_mem.point_table_id == 9999)

-- 非法值：1（归 EHV）、100（越界）、0、负数、小数
for _, v in ipairs({ 1, 7, 12, 88, 99, 100, 0, -1, 9998, 10000, 3.5 }) do
    r = set_one("point_table_id", v)
    local rejected = r and r.r and r.r.fail and (function()
        for _, f in ipairs(r.r.fail) do if f == "point_table_id" then return true end end
        return false
    end)()
    check("set point_table_id=" .. tostring(v) .. " 被拒绝", rejected, tostring(r and r.r))
    check("非法值未落盘 point_table_id=" .. tostring(v), cfg_mem.point_table_id == nil)
end

-- 已注册的 EPM 点表
for _, v in ipairs({ 2, 11 }) do
    r = set_one("point_table_id", v)
    check("set point_table_id=" .. v .. " 成功", r and r.r and r.r.success == "all", tostring(r and r.r))
end

print(string.format("\ncfg 哨兵值校验: %d PASS / %d FAIL", pass, fail))
os.exit(fail == 0 and 0 or 1)
