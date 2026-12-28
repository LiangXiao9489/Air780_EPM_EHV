-- FS-L-R-180GMC → 热泵主机标准点表。状态、流量位的源点均只读。
local M = {}

local STANDBY, RUNNING, FAULT = 0x0001, 0x0004, 0x0200
local states = {
    [1] = RUNNING, [2] = FAULT,
    [3] = STANDBY, [4] = STANDBY, [5] = STANDBY,
    [6] = STANDBY, [7] = STANDBY, [9] = RUNNING, -- 除霜
}
local modes = { [0] = 2, [1] = 1 }
local device_modes = { [2] = 0, [1] = 1 }

function M.forward(v, args, ctx)
    if args.kind == "state" then
        local word = states[v] or 0 -- 未连接、离线或未知不推断运行状态
        -- 关机时也可能有报警。仅使用总报警位，不能把控制输出当成报警。
        local output, err = ctx.get(args.output)
        if output == nil then return nil, err end -- 丢帧不能当成报警解除
        if (output & 0x0800) ~= 0 then word = word | FAULT end
        return word
    elseif args.kind == "flow" then
        return (v >> 5) & 1
    elseif args.kind == "mode" then
        return modes[v] or 0
    elseif args.kind == "setpoint" then
        if v == -9999 then return v end
        local n = math.floor(math.abs(v) / 10 + 0.5)
        return v < 0 and -n or n
    end
end

function M.backward(v, args)
    if args.kind == "mode" then return device_modes[v] end
    if args.kind == "setpoint" and v % 1 == 0 and v >= -3276 and v <= 3276 then
        return v * 10
    end
    -- 未定义的模式、非整数或超范围温度均不下发。
    return nil
end

return M
