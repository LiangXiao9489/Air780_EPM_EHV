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
    pos_neg = { invertible = false },   -- 正/负幅值拆分，不可逆
    -- 后续新增策略在此登记；函数体在 strategies/ 下以策略名命名的文件中实现
}

function _M.get(name)
    return _M.list[name]
end

function _M.is_registered(name)
    return _M.list[name] ~= nil
end

function _M.is_invertible(name)
    local s = _M.list[name]
    return s ~= nil and s.invertible == true
end

return _M
