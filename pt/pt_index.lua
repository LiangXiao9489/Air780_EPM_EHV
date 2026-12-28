--[[
@module  pt_index
@summary 点表编号 → 点表模块 的静态注册表（main.lua 与 cfg.lua 共用）
@version 1.0
@date    2026.12.16
@usage
  local pt_index = require "pt_index"
  local pt = pt_index.load(5)      -- 未注册编号返回 nil

为什么用"加载函数"而不是直接放模块表：
  固件里只需要当前点表一张表常驻内存，若本文件直接 require 六张表，
  开机就会把六张点表全部读进内存。写成函数后只有被选中的那张才加载。

必须保持字面量 require：
  Luatools 打包依赖静态文本分析，写成变量形式会漏包，
  设备上运行时报 "module not found"。新增点表只在下面加一行。
  EHV 专用的 1 号点表不在本表内，由 main.lua 的 else 分支直接加载。
]]
local M = {}

M[2] = function() return require "pt2_heat_pump"  end
M[3] = function() return require "pt3_xian_meter" end
M[4] = function() return require "pt4_heat_meter" end
M[5] = function() return require "pt5_dtsu6606"  end
M[6] = function() return require "pt6_temp_sensor" end
M[7] = function() return require "pt7_cm530h"    end
M[8] = function() return require "pt8_acrel"     end
M[9] = function() return require "pt9_huanyu"    end
M[10] = function() return require "pt10_HBZ_heat_meter" end
M[11] = function() return require "pt11_180gmc_heat_pump" end

-- 按编号取点表模块；编号未注册（含 9999 哨兵值）返回 nil
function M.load(id)
    local f = M[tonumber(id)]
    if not f then return nil end
    return f()
end

return M
