--[[
@module  scale_ptct
@summary 策略 scale_ptct：按 PT/CT 变比放大（运行期读变比寄存器，不可逆）
@version 1.0
@date    2026.12.21
@usage
  args = { pt = "变比点位id", ct = "变比点位id" }
    pt / ct：变比所在点位 id（必须是有下行地址的采集点，如 8 号表的 0x008D/0x008E）

  forward(v, args, ctx) -> v * PT * CT
    v   ：源点语义值（如电能原始值，单位 0.01kWh）
    ctx ：由 point_store 注入，ctx.get(pid) -> value, errcode, ts

失败语义（宁可报错不给错数，绝不按 1 静默兜底）：
  * 变比从未采集（errcode=0x08）   → 原样上抛，上行读按惯例回 0x06 从站忙
  * 变比采集失败（0x0B/0x04 等）   → 原样上抛，上行读回对应异常码（通信类归 0x0B）
  * 变比读到 0（现场未设置）        → 返回 0x0B 目标无响应
  * 源点值为 nil                    → 返回 0x0B
  本策略不可逆：只用于"设备原值 → 上位机工程值"单向换算，不接受写回。
]]
local _M = {}

_M.name = "scale_ptct"
_M.invertible = false

local ERR_NO_RESP = 0x0B

function _M.forward(v, args, ctx)
    if v == nil then return nil, ERR_NO_RESP end
    if type(args) ~= "table" or args.pt == nil or args.ct == nil then
        return nil, ERR_NO_RESP
    end
    if type(ctx) ~= "table" or type(ctx.get) ~= "function" then
        return nil, ERR_NO_RESP
    end

    local pt, pterr = ctx.get(args.pt)
    if pt == nil then return nil, pterr or ERR_NO_RESP end

    local ct, cterr = ctx.get(args.ct)
    if ct == nil then return nil, cterr or ERR_NO_RESP end

    -- 变比为 0 视为现场未设置：不推算，直接报错，避免上位机拿到偏小的电量
    if pt <= 0 or ct <= 0 then return nil, ERR_NO_RESP end

    return v * pt * ct
end

return _M
