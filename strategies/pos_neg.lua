--[[
@module  pos_neg
@summary 策略 pos_neg：正/负幅值拆分（不可逆，只用于向上位机提供正向/反向两个视图）
@version 1.0
@date    2026.12.11
@usage
  args = { mode = "pos" | "neg", max = 32767 }
    mode="pos"：取正值部分（负值归零）
    mode="neg"：取绝对值（正值归零）
    max       ：饱和上限，默认 32767
  与旧 store.calc_value 的 pos/neg 行为完全一致（含 -32768 饱和到 32767）。
]]
local _M = {}

_M.name = "pos_neg"
_M.invertible = false

function _M.forward(v, args)
    local mode = (args and args.mode) or "pos"
    if mode == "pos" then
        if v < 0 then v = 0 end
    else
        v = (v < 0) and -v or 0
    end
    local maxv = (args and args.max) or 32767
    if v > maxv then v = maxv end
    return v
end

return _M
