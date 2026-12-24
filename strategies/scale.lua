--[[
@module  scale
@summary 策略 scale：线性工程单位换算（原始值 × k + b，可逆）
@version 1.0
@date    2026.12.24
@usage
  args = { k = 0.1, b = 0 }
    forward(v, args)  = v × k + b      -- 设备原值 -> 工程值
    backward(v, args) = (v - b) / k    -- 工程值 -> 设备原值

为什么需要本策略：
  点表 downlink 的解码不做量纲换算（point_store 里的语义值就是原始寄存器值），
  而 MQTT 上报取的正是语义值。要让「MQTT 与上位机同单位」，只能把单位换算
  放进策略（与 9 号表 signed_ptct 的做法一致），视图 conv 留空即可。

用法示例（3 号西安电表）：
  p_raw（0x07 i16 原始值） -> p（×0.1），p_forward / p_reverse 再由 p 派生。
]]
local _M = {}

_M.name = "scale"
_M.invertible = true

local ERR_NO_RESP = 0x0B
local ERR_PARAM   = 0x04

function _M.forward(v, args)
    if v == nil then return nil, ERR_NO_RESP end
    local k = (args and args.k) or 1
    local b = (args and args.b) or 0
    return v * k + b
end

function _M.backward(v, args)
    if v == nil then return nil, ERR_NO_RESP end
    local k = (args and args.k) or 1
    local b = (args and args.b) or 0
    if k == 0 then return nil, ERR_PARAM end
    return (v - b) / k
end

return _M
