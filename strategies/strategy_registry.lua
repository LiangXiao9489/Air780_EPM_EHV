--[[
@module  strategy_registry
@summary 策略清单（v1）：只暴露元信息（名称 + 是否可逆），供 point_schema 启动期校验
@version 1.0
@date    2026.12.10
@usage
策略的 forward/backward 函数体在后续步骤实现（step5 正向 / step6 逆向）；
本文件只登记「有哪些策略、是否可逆」，校验器据此判断：
  * 点表引用的策略名是否存在（rule7）
  * dir 含 w 的视图引用的策略是否可逆（rule8）

identity（恒等变换）不进本清单：它用 point.from 关键字表达，内置可逆，
无需注册、无需策略文件。
]]
local _M = {}

_M.list = {
    gmc = { invertible = true }, -- 180GMC 设定值、模式、状态和水流开关
    pos_neg   = { invertible = false },   -- 正/负幅值拆分，不可逆
    scale_ptct = { invertible = false },  -- 按 PT/CT 变比放大（运行期读变比寄存器），不可逆
    signed_ptct = { invertible = false }, -- 符号拆分 + PT/CT 变比 + 单位换算（9 号表），不可逆
    scale     = { invertible = true },    -- 线性工程单位换算（3 号表功率 ×0.1），可逆
    -- 后续新增策略在此登记；函数体在 strategies/ 下以策略名命名的文件中实现
}

function _M.is_registered(name)
    return _M.list[name] ~= nil
end

function _M.is_invertible(name)
    local s = _M.list[name]
    return s ~= nil and s.invertible == true
end

-- 策略实现按需加载（未引用的策略文件不会被 require，控制固件体积）
-- 注意：必须写字面量 require，不能用 pcall(require, name) 动态拼接，
--       否则打包工具无法识别依赖，设备上会出现「策略未注入」。
local LOADERS = {
    gmc = function()
        local ok, mod = pcall(require, "gmc")
        if ok then return mod end
        if log and log.error then log.error("strategy_registry", "gmc", tostring(mod)) end
    end,
    pos_neg = function()
        local ok, mod = pcall(require, "pos_neg")
        if not ok or type(mod) ~= "table" then
            if log and log.error then
                log.error("strategy_registry", "策略文件加载失败", "pos_neg", tostring(mod))
            end
            return nil
        end
        return mod
    end,
    scale_ptct = function()
        local ok, mod = pcall(require, "scale_ptct")
        if not ok or type(mod) ~= "table" then
            if log and log.error then
                log.error("strategy_registry", "策略文件加载失败", "scale_ptct", tostring(mod))
            end
            return nil
        end
        return mod
    end,
    signed_ptct = function()
        local ok, mod = pcall(require, "signed_ptct")
        if not ok or type(mod) ~= "table" then
            if log and log.error then
                log.error("strategy_registry", "策略文件加载失败", "signed_ptct", tostring(mod))
            end
            return nil
        end
        return mod
    end,
    scale = function()
        local ok, mod = pcall(require, "scale")
        if not ok or type(mod) ~= "table" then
            if log and log.error then
                log.error("strategy_registry", "策略文件加载失败", "scale", tostring(mod))
            end
            return nil
        end
        return mod
    end,
    -- 新增策略时在此加一行 loader
}

local impls = {}

function _M.impl(name)
    local cached = impls[name]
    if cached ~= nil then
        return cached or nil
    end
    local loader = LOADERS[name]
    if not loader then
        impls[name] = false
        return nil
    end
    local mod = loader()
    impls[name] = mod or false
    return impls[name] or nil
end

-- 构建 { name = impl } 映射，供 point_store / uplink_write 注入
function _M.build_impls()
    local out = {}
    for name in pairs(_M.list) do
        local m = _M.impl(name)
        if m then out[name] = m end
    end
    return out
end

return _M
