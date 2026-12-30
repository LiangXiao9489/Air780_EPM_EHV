-- Luatools 依赖字面量 require。只加载当前型号，EPM 和 EHV 使用独立白名单。
local M = {}
local epm, vfd = {}, {}

epm[2] = function() return require "pt2_heat_pump"  end
epm[3] = function() return require "pt3_xian_meter" end
epm[4] = function() return require "pt4_heat_meter" end
epm[5] = function() return require "pt5_dtsu6606"  end
epm[6] = function() return require "pt6_temp_sensor" end
epm[8] = function() return require "pt8_acrel"     end
epm[9] = function() return require "pt9_huanyu"    end
epm[10] = function() return require "pt10_HBZ_heat_meter" end
epm[11] = function() return require "pt11_180gmc" end

vfd[7] = function() return require "pt7_cm530h" end
vfd[12] = function() return require "pt12_abb" end

function M.load(id)
    local f = epm[tonumber(id)]
    if f then return f() end
    return nil
end

function M.load_vfd(id)
    local f = vfd[tonumber(id)]
    if f then return f() end
    return nil
end

function M.pump(id)
    local compose = require "pt_compose"
    local base = require "pt1_ehv_pump"
    if id == 0 then return compose.pump(base) end
    local drive = M.load_vfd(id)
    if not drive then return nil, "无效变频器编号 " .. tostring(id) end
    return compose.pump(base, drive)
end

return M
