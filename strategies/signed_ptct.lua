--[[
@module  signed_ptct
@summary 策略 signed_ptct：可选符号拆分 + PT/CT 变比放大 + 工程单位换算（不可逆）
@version 1.0
@date    2026.12.22
@usage
  args = { pt = "变比点位id", ct = "变比点位id", k = 0.001, mode = "pos" | "neg" | nil, max = 32767 }
    pt / ct：变比所在点位 id（必须是有下行地址的采集点，如 9 号表的 0x29/0x2A）
    k      ：工程单位换算系数，缺省 1
    mode   ：缺省（nil）= 不做符号拆分，原值放大；"pos" 取正值、"neg" 取绝对值
    max    ：仅 mode 生效时的饱和上限（在原始单位上饱和，缺省 32767）

  forward(v, args, ctx) -> v × PT × CT × k
    v   ：源点语义值（如合相有功功率原始值，单位 W）
    ctx ：由 point_store 注入，ctx.get(pid) -> value, errcode, ts

为什么要单独一个策略：
  环宇表既要用合相有功功率的符号拆出正/反向功率，又要按 PT/CT 变比放大，
  而框架一个派生点只能挂一个策略（pos_neg 与 scale_ptct 不能串联），
  故把「符号拆分 + 变比 + 单位换算」合成一个不可逆策略。
  与 scale_ptct 的差别：多了可选符号拆分与单位系数 k。

失败语义（与 scale_ptct 一致，宁可报错不给错数，绝不按 1 静默兜底）：
  * 变比从未采集（0x08）/ 采集失败（0x0B 等） → 原样上抛
  * 变比读到 0（现场未设置）                  → 返回 0x0B 目标无响应
  * 源点值为 nil / args 缺 pt、ct              → 返回 0x0B
]]
local _M = {}

_M.name = "signed_ptct"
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

    -- 1) 符号拆分 + 饱和：必须在原始单位上做，
    --    否则变比放大后的值会被 32767 这个 i16 上限截断
    local mode = args.mode
    if mode == "pos" or mode == "neg" then
        if mode == "pos" then
            if v < 0 then v = 0 end
        else
            v = (v < 0) and -v or 0
        end
        local maxv = args.max or 32767
        if v > maxv then v = maxv end
    end

    -- 2) 变比
    local pt, pterr = ctx.get(args.pt)
    if pt == nil then return nil, pterr or ERR_NO_RESP end
    local ct, cterr = ctx.get(args.ct)
    if ct == nil then return nil, cterr or ERR_NO_RESP end
    if pt <= 0 or ct <= 0 then return nil, ERR_NO_RESP end

    -- 3) 工程单位换算：原始值 × PT × CT × k
    local k = args.k or 1
    -- 在乘变比之前转为浮点，避免 32 位整数中间结果溢出。
    return (v * 1.0) * pt * ct * k
end

return _M
