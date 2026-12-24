--[[
@module  slave
@summary Modbus 从站（上行，走 u2 串口，两板共用；新模型 runtime_v2 单栈）
@version 3.1
@date    2026.12.23
@usage
1. require 即启动：等 u2 上的 Modbus 请求
2. 从站地址白名单 = 点表视图展开后的上行从站地址 + 广播 0x00
   EPM = up_slave_addr（默认 1 映射为 {1}）；EHV = 240
3. 读请求：rt.read(up_dev, reg_type, addr, qty)
   —— 地址索引 + 视图投影，异常码由管线给出（0x02/0x06/0x0B/0x04）
4. 写请求：rt.write(up_dev, reg_type, addr, words)
   —— 校验可写性/整段覆盖/越界，成功后由 main 注册的 writer 落到
      EPM 的 u1 写穿透或 EHV 的本机 DO，任意一段失败整帧不写
5. 写多个线圈（0x0F）：逐位归一成 0/1 后交给同一管线
6. 写多个寄存器（0x10）：允许一条请求跨多个视图（每段必须完整覆盖）
7. 不支持的功能码直接返回 0x01（非法功能码）
8. 应答延时：u2_reply_delay_ms（/s2 可调，实时生效，默认 0 = 立即回包）
   —— 处理完成后先等这么久再回 u2，用于适配要求"慢应答"的上位机
]]
local uart485 = require "hardware"
local core    = require "core"
local rt      = require "runtime_v2"
local config  = require "config"
local trace   = require "modbus_trace"

-- ============================================================
-- 从站地址白名单：点表视图展开后的上行地址 + 广播 0x00
-- ============================================================
local accepted_dev = {}
do
    local list = rt.up_devs() or {}
    for _, d in ipairs(list) do
        accepted_dev[d] = true
    end
    accepted_dev[0] = true  -- 广播地址始终允许（但广播请求不回显）
end

-- 功能码 → 寄存器类型（上行索引按 reg_type 分区，避免同地址 DI/DO 冲突）
local function fc_to_reg_type(fc)
    if fc == core.FC_READ_COILS or fc == core.FC_WRITE_SINGLE_COIL
        or fc == core.FC_WRITE_MULTIPLE_COILS then
        return 1
    elseif fc == core.FC_READ_DISCRETE_INPUTS then
        return 2
    elseif fc == core.FC_READ_HOLDING_REGISTERS
        or fc == core.FC_WRITE_SINGLE_REGISTER
        or fc == core.FC_WRITE_MULTIPLE_REGISTERS then
        return 3
    elseif fc == core.FC_READ_INPUT_REGISTERS then
        return 4
    end
    return nil
end

-- ============================================================
-- 内部：统一写入口（uplink_write 管线，失败回真实异常码）
-- ============================================================
local function v2_write(req, reg_type, addr, words, echo)
    local ok, code = rt.write(req.dev_id, reg_type, addr, words)
    if not ok then
        log.warn("slave", "写失败",
                 "fc=0x" .. string.format("%02X", req.fc),
                 "addr=" .. addr, "qty=" .. #words,
                 "错误码=0x" .. string.format("%02X", code or 0x04))
        return core.encode_exception(req.dev_id, req.fc, code or core.EXCEPTION_SLAVE_DEVICE_FAILURE)
    end
    log.info("slave", "写成功",
             "fc=0x" .. string.format("%02X", req.fc),
             "addr=" .. addr, "qty=" .. #words)
    return core.encode_response(echo)
end

-- ============================================================
-- 内部：处理读请求（0x01/0x02/0x03/0x04）
-- ============================================================
local function handle_read(req)
    local words, code = rt.read(req.dev_id, fc_to_reg_type(req.fc), req.addr, req.qty)
    if not words then
        log.warn("slave", "读失败",
                 "fc=0x" .. string.format("%02X", req.fc),
                 "addr=" .. req.addr, "qty=" .. req.qty,
                 "错误码=0x" .. string.format("%02X", code or 0x04))
        return core.encode_exception(req.dev_id, req.fc, code or core.EXCEPTION_SLAVE_DEVICE_FAILURE)
    end
    return core.encode_response({
        dev_id = req.dev_id,
        fc     = req.fc,
        data   = words,
    })
end

-- ============================================================
-- 内部：处理写单个寄存器（0x06）
-- ============================================================
local function handle_write_single(req)
    return v2_write(req, 3, req.addr, { req.value }, {
        dev_id = req.dev_id, fc = req.fc, addr = req.addr, value = req.value,
    })
end

-- ============================================================
-- 内部：处理写单个线圈（0x05）
-- ============================================================
local function handle_write_single_coil(req)
    return v2_write(req, 1, req.addr, { (req.value == 0xFF00) and 1 or 0 }, {
        dev_id = req.dev_id, fc = req.fc, addr = req.addr, value = req.value,
    })
end

-- ============================================================
-- 内部：处理写多个线圈（0x0F）
-- ============================================================
local function handle_write_multiple_coils(req)
    local words = {}
    for i = 1, req.qty do
        words[i] = (req.values[i] and req.values[i] ~= 0) and 1 or 0
    end
    return v2_write(req, 1, req.addr, words, {
        dev_id = req.dev_id, fc = req.fc, addr = req.addr, qty = req.qty,
    })
end

-- ============================================================
-- 内部：处理写多个寄存器（0x10）
-- ============================================================
local function handle_write_multiple(req)
    return v2_write(req, 3, req.addr, req.values, {
        dev_id = req.dev_id, fc = req.fc, addr = req.addr, qty = req.qty,
    })
end

-- ============================================================
-- 主循环
-- ============================================================
sys.taskInit(function()
    sys.wait(3000)

    while not rt.ready do
        sys.wait(500)
    end

    local accepted_str = {}
    for _, d in ipairs(rt.up_devs() or {}) do
        accepted_str[#accepted_str + 1] = "0x" .. string.format("%02X", d)
    end
    log.info("slave", "从站启动",
             "串口=u2",
             "接受地址=[" .. table.concat(accepted_str, ", ") .. "]",
             "广播=0x00")

    while true do
        local adu, _, partial = uart485.u2_wait_response(60000)
        if not adu then
            if partial then trace.slave(trace.start("slave"), partial, nil, "frame_timeout") end
            goto continue
        end

        local mark = trace.start("slave")
        local req, err = core.decode_request(adu)
        if not req then
            trace.slave(mark, adu, nil, nil, err)
            log.warn("slave", "解请求失败 err=0x" .. string.format("%02X", err))
            goto continue
        end

        if not accepted_dev[req.dev_id] then
            trace.slave(mark, adu, nil, "ignored")
            goto continue
        end

        local resp
        if req.fc == core.FC_READ_COILS
            or req.fc == core.FC_READ_DISCRETE_INPUTS
            or req.fc == core.FC_READ_HOLDING_REGISTERS
            or req.fc == core.FC_READ_INPUT_REGISTERS then
            resp = handle_read(req)

        elseif req.fc == core.FC_WRITE_SINGLE_COIL then
            resp = handle_write_single_coil(req)

        elseif req.fc == core.FC_WRITE_MULTIPLE_COILS then
            resp = handle_write_multiple_coils(req)

        elseif req.fc == core.FC_WRITE_SINGLE_REGISTER then
            resp = handle_write_single(req)

        elseif req.fc == core.FC_WRITE_MULTIPLE_REGISTERS then
            resp = handle_write_multiple(req)

        else
            log.warn("slave", "不支持的功能码 fc=0x" .. string.format("%02X", req.fc))
            resp = core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_FUNCTION)
        end

        if resp and not req.broadcast then
            -- 应答延时（u2_reply_delay_ms，默认 0）：处理已完成、写已落值，只是晚一点回包
            -- 等待期间接收回调照常收数（u2 不清 rx），不会丢下一笔请求
            local delay_ms = tonumber(config.get("u2_reply_delay_ms")) or 0
            if delay_ms > 0 then
                log.debug("slave", "应答延时", delay_ms .. "ms")
                sys.wait(delay_ms)
            end
            local sent = uart485.u2_send(resp)
            local status
            if not sent then status = "send_error" end
            trace.slave(mark, adu, resp, status)
        else
            trace.slave(mark, adu, nil, req.broadcast and "broadcast" or "no_reply")
        end

        ::continue::
    end
end)
