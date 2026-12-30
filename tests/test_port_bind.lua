--[[
@module  test_port_bind
@summary 验证"换表即覆写"：点表编号变更时按点表生效值整组写串口参数
@version 1.0
@date    2026.12.16
@usage   lua tests/test_port_bind.lua

测的是真实 config.lua（含 set_many / bind_port_params），
文件层用 io.open 重定向到 tests 下的临时文件，避免写系统盘根目录。
]]
package.path = "./?.lua;./data/?.lua;./board/?.lua;./pt/?.lua;"
            .. "./wireless/mqtt/?.lua;./wireless/mqtt/protocol/?.lua;" .. package.path

-- ===== 环境桩 =====
log = { info = function() end, warn = function() end, error = function() end, debug = function() end }
sys = { taskInit = function() end, subscribe = function() end, publish = function() end, wait = function() end }
rtos = { reboot = function() end, bsp = function() return "air780e" end }
json = { encode = function() return "{}" end, decode = function() return nil end }

-- 文件层重定向：把根目录路径映射到 tests 下的临时文件，并统计写盘次数
local TMP_GW   = "tests/._tmp_gateway.json"
local TMP_SITE = "tests/._tmp_site.json"
local real_open = io.open
local write_count = 0
io.open = function(path, mode)
    if path == "/gateway_cfg.json" then
        if mode and mode:find("w") then write_count = write_count + 1 end
        return real_open(TMP_GW, mode)
    end
    if path == "/site_cfg.json" then
        return real_open(TMP_SITE, mode)
    end
    return real_open(path, mode)
end

-- board 桩：EPM 板型，u1/u2 启用、u3 未启用，默认值取真实 profile
package.preload["board"] = function()
    return {
        is_epm = true, is_ehv = false, name = "EPM", is_known = true,
        profile = {
            model = "EPM",
            write_enable_key = "write_through_en",
            ports = {
                u1 = { enabled = true,  baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
                u2 = { enabled = true,  baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
                u3 = { enabled = false, baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
            },
        },
    }
end

local pt_index = require "pt_index"
local config   = require "config"

local pass, fail = 0, 0
local function check(name, cond, detail)
    if cond then pass = pass + 1; print("[PASS] " .. name)
    else fail = fail + 1; print("[FAIL] " .. name .. (detail and ("  -> " .. tostring(detail)) or "")) end
end

local function snap()
    return {
        u1_b = config.get("u1_baudrate"), u1_d = config.get("u1_databits"),
        u1_s = config.get("u1_stopbits"), u1_p = config.get("u1_parity"),
        u2_b = config.get("u2_baudrate"),
    }
end

-- ===== 1. 模块注册表 =====
check("pt_index.load(5) 有返回", pt_index.load(5) ~= nil)
check("pt_index.load(9999) 返回 nil（哨兵值不覆写）", pt_index.load(9999) == nil)
check("pt_index.load(1) 返回 nil（EHV 专用不在本表）", pt_index.load(1) == nil)
check("pt_index.load(99) 返回 nil（未注册编号）", pt_index.load(99) == nil)

-- ===== 2. 干净设备选 pt5（2400）：四字段全量写入，u2 不动 =====
local pt5 = pt_index.load(5)
check("pt5 自带 port_override", pt5.meta.port_override ~= nil)

write_count = 0
local changed = config.bind_port_params(pt5.meta)
local s = snap()
check("选 pt5 后 u1 波特率 = 2400", s.u1_b == 2400, s.u1_b)
check("选 pt5 后 u1 按点表绑定数据位、停止位和校验位", s.u1_d == 8 and s.u1_s == 1 and s.u1_p == pt5.meta.port_override.u1.parity,
      tostring(s.u1_d) .. "/" .. tostring(s.u1_s) .. "/" .. tostring(s.u1_p))
check("选 pt5 后 u1_baudrate 已显式落盘", config.has("u1_baudrate") == true)
check("u2 不受点表影响（仍无显式 key）", config.has("u2_baudrate") == false and s.u2_b == 9600)
check("只写盘一次（不是逐字段写）", write_count == 1, write_count)

local has_baud = false
for _, k in ipairs(changed) do if k == "u1_baudrate" then has_baud = true end end
check("变更列表包含 u1_baudrate（供 change 上报）", has_baud)

-- ===== 3. 重复绑定同一张表：幂等，无变化 =====
changed = config.bind_port_params(pt5.meta)
check("同表重复绑定无变化字段", #changed == 0, #changed)

-- ===== 4. 从 pt5 换到无 port_override 的 pt6：必须回落到默认 9600 =====
local pt6 = pt_index.load(6)
check("pt6 没有 port_override", pt6.meta.port_override == nil)
changed = config.bind_port_params(pt6.meta)
s = snap()
check("换 pt6 后 u1 波特率回到 9600（不残留 2400）", s.u1_b == 9600, s.u1_b)

local has_back = false
for _, k in ipairs(changed) do if k == "u1_baudrate" then has_back = true end end
check("9600 回落被识别为变化", has_back)

-- ===== 5. pt7：8N2 =====
local pt7 = pt_index.load_vfd(7)
config.bind_port_params(pt7.meta)
s = snap()
check("换 pt7 后 u1 = 9600/8/2/N",
      s.u1_b == 9600 and s.u1_d == 8 and s.u1_s == 2 and s.u1_p == "N",
      tostring(s.u1_b) .. "/" .. tostring(s.u1_d) .. "/" .. tostring(s.u1_s) .. "/" .. tostring(s.u1_p))
check("pt7 停止位已显式落盘", config.has("u1_stopbits") == true)

-- ===== 6. 点表显式声明 u2 时才碰 u2 =====
local fake = { port_override = { u2 = { baudrate = 19200 } } }
changed = config.bind_port_params(fake)
check("点表声明 u2 后 u2 波特率生效", config.get("u2_baudrate") == 19200)
s = snap()
check("同时 u1 仍按默认补齐", s.u1_b == 9600 and s.u1_s == 1, tostring(s.u1_b) .. "/" .. tostring(s.u1_s))

-- ===== 7. 现场手改 u1 后再换表：手改值被新表整组覆盖（设计预期）=====
config.set("u1_baudrate", 4800)
config.set("u1_stopbits", 1)
check("手改生效", config.get("u1_baudrate") == 4800)
config.bind_port_params(pt5.meta)
check("换表后手改值被覆盖为 2400", config.get("u1_baudrate") == 2400)

-- ===== 8. 大连 180GMC 仅覆盖下行口 =====
local before_u2 = config.get("u2_baudrate")
config.bind_port_params(pt_index.load(11).meta)
s = snap()
check("换 pt11 后 u1 = 19200/8/1/N",
      s.u1_b == 19200 and s.u1_d == 8 and s.u1_s == 1 and s.u1_p == "N")
check("pt11 保留上行波特率", config.get("u2_baudrate") == before_u2)

-- ===== 清理临时文件 =====
io.open = real_open
os.remove(TMP_GW)
os.remove(TMP_SITE)

print(string.format("\n换表即覆写: %d PASS / %d FAIL", pass, fail))
os.exit(fail == 0 and 0 or 1)
