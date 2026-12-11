--[[
@module  slave
@summary Modbus 从站（上行，走 u2 串口，两板共用）
@version 2.0
@date    2026.11.18
@usage
1. require 即启动：等 u2 上的 Modbus 请求
2. 从站地址白名单 = 点表 slave_dev 经 meta.uplink_dev 映射后的上行地址 + 广播 0x00
   EPM = {1} 映射为 {100}；EHV = {240}（未配置时地址不变）
3. 收到请求后先做 上行地址 → 下行设备号 翻译（req.n_dev），再按 (dev_id, n_addr) 查缓存
4. 写请求分流（按板型）：
   EPM：转 (dev_id, s_addr) → u1 写穿透 → 更新缓存 → 回显
   EHV：经 store 注册的本地 writer（do_write）→ 更新缓存 → 回显
5. 写多个线圈（0x0F）：地址须全为可写线圈且下行地址连续 → 一次 0x0F 穿透（EPM）
   EHV 逐个点位本地写
6. 写多个寄存器（0x10）：按点位组切分，允许一条请求跨多个组（EPM）；
   EHV 逐点位本地写
7. 失败时返回真实错误码（0x01/0x02/0x04/0x0B/从机异常）
8. 不支持的功能码直接返回 0x01（非法功能码）
]]

local board   = require "board"
local uart485 = require "hardware"
local core    = require "core"
local store   = require "store"
local rt      = require "runtime_v2"

-- 仅 EPM 有 u1 主站链路；EHV 不加载 u1 锁
local is_epm    = board.is_epm
local uart_lock = is_epm and require("uart_lock") or nil

-- ============================================================
-- 配置
-- ============================================================
local RESPONSE_TIMEOUT  = 200     -- 读请求等缓存的时间（纯查缓存，应该瞬间）
local WRITE_TIMEOUT     = 2000    -- 写穿透：单次 0x06 / 0x05 等从机的时间

-- ============================================================
-- 从站地址白名单：点表 slave_dev 经 uplink_dev 映射后的上行地址 + 广播 0x00
-- ============================================================
local accepted_dev = {}
local uplink_dev_list
if rt.ready then
    uplink_dev_list = rt.up_devs()
else
    uplink_dev_list = store.get_uplink_devs() or {}
end
for _, d in ipairs(uplink_dev_list) do
    accepted_dev[d] = true
end
accepted_dev[0] = true  -- 广播地址始终允许（但广播请求不回显）

-- 错误码优先级（越靠前越高，读请求遇到多个错误时取最高的返回）
local ERR_PRIORITY = {
    [0x02] = 5,  -- 非法地址
    [0x03] = 4,  -- 非法值
    [0x04] = 3,  -- 从站故障
    [0x05] = 2,  -- 确认
    [0x06] = 2,  -- 忙
}
local function err_priority(code)
    return ERR_PRIORITY[code] or 1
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
-- 内部：EHV 本地写（不涉及 u1，经 store 注册的 writer 落到 do_write）
-- 返回 nil 表示成功，否则返回 Modbus 异常码
-- ============================================================
local function local_write_one(dev_id, reg_type, n_addr, value)
    local reg = store.get_reg_by_b(dev_id, reg_type, n_addr)
    if not reg then
        return core.EXCEPTION_ILLEGAL_DATA_ADDRESS
    end
    if reg.rw ~= "rw" and reg.rw ~= "w" then
        return core.EXCEPTION_ILLEGAL_FUNCTION
    end
    if (reg.reg_count or 1) > 1 then
        return core.EXCEPTION_ILLEGAL_DATA_ADDRESS
    end

    local ok, reason = store.set_by_tag(dev_id, reg.tag, value)
    if ok then
        return nil
    end
    if reason == store.ERR_NOT_FOUND then
        return core.EXCEPTION_ILLEGAL_DATA_ADDRESS
    elseif reason == store.ERR_READONLY then
        return core.EXCEPTION_ILLEGAL_FUNCTION
    end
    return core.EXCEPTION_SLAVE_DEVICE_FAILURE
end

-- ============================================================
-- 内部：新模型写入口（uplink_write 统一管线，失败回真实异常码）
-- ============================================================
local function v2_write(req, reg_type, addr, words, echo)
    local ok, code = rt.write(req.dev_id, reg_type, addr, words)
    if not ok then
        log.warn("slave", "写失败(新模型)",
                 "fc=0x" .. string.format("%02X", req.fc),
                 "addr=" .. addr, "qty=" .. #words,
                 "错误码=0x" .. string.format("%02X", code or 0x04))
        return core.encode_exception(req.dev_id, req.fc, code or core.EXCEPTION_SLAVE_DEVICE_FAILURE)
    end
    log.info("slave", "写成功(新模型)",
             "fc=0x" .. string.format("%02X", req.fc),
             "addr=" .. addr, "qty=" .. #words)
    return core.encode_response(echo)
end

-- ============================================================
-- 内部：处理读请求（0x01/0x02/0x03/0x04）
-- ============================================================
local function handle_read(req)
    -- 新模型：地址索引 + 视图投影，异常码由管线给出（0x02/0x06/0x0B/0x04）
    if rt.ready then
        local words, code = rt.read(req.dev_id, fc_to_reg_type(req.fc), req.addr, req.qty)
        if not words then
            log.warn("slave", "读失败(新模型)",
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

    local values = {}
    local first_err = nil
    local first_err_prio = 0

    for i = 0, req.qty - 1 do
        local n_addr = req.addr + i
        -- read_up 统一处理普通点位与派生点（派生点按来源 tag 计算）
        local slot_data, slot_err, reg = store.read_up(req.n_dev, fc_to_reg_type(req.fc), n_addr)

        if slot_data == nil and slot_err == 0x02 then
            return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_DATA_ADDRESS)
        end

        if slot_err and slot_err ~= 0 then
            local prio = err_priority(slot_err)
            if prio > first_err_prio then
                first_err = slot_err
                first_err_prio = prio
            end
        end

        -- 多寄存器点位（u32/i32/f32）：base slot 存完整值，slave 应答时按 group_offset 拆成 u16
        -- group_offset=0 → 高 16 位；group_offset=1 → 低 16 位
        -- 上行编码类型：点表写了 up_type 就按它编码（可做协议转换），否则与下行一致（原值透传）
        local dtype = (reg and reg.up_type) or (reg and reg.data_type)
        local val = slot_data or 0
        if reg and reg.reg_count and reg.reg_count > 1 then
            -- 协议转换（up_type）：取组首完整语义值（普通点读缓存、派生点按来源计算），
            -- 再乘上行倍率 up_scale，最后按目标类型重新编码
            local conv_val
            if reg.up_type then
                if (reg.group_offset or 0) == 0 then
                    conv_val = slot_data or 0
                else
                    local bv = store.read_up(reg.dev_id, reg.reg_type, reg.base_n_addr)
                    conv_val = bv or 0
                end
                if reg.up_scale and reg.up_scale ~= 1 then
                    conv_val = conv_val * reg.up_scale
                end
            end

            if dtype == "u32" or dtype == "i32" then
                local n = reg.up_type and math.floor(conv_val) or val
                if (reg.group_offset or 0) == 0 then
                    val = (n >> 16) & 0xFFFF
                else
                    val = n & 0xFFFF
                end
            elseif dtype == "f32" then
                if (reg.group_offset or 0) == 0 then
                    -- 协议转换：由换算后的语义值打包；否则原值透传
                    val = core.pack_f32_to_words(reg.up_type and conv_val or slot_data)
                elseif reg.up_type then
                    -- 协议转换：低字也由换算后的语义值打包
                    local _, lw = core.pack_f32_to_words(conv_val)
                    val = lw
                else
                    -- 原值透传：低槽就是采集到的原始低字，直接返回
                    val = slot_data or 0
                end
            end
        end

        values[#values + 1] = val
    end

    if first_err then
        return core.encode_exception(req.dev_id, req.fc, first_err)
    end

    return core.encode_response({
        dev_id = req.dev_id,
        fc     = req.fc,
        data   = values,
    })
end

-- ============================================================
-- 内部：处理写单个寄存器（0x06）
-- ============================================================
local function handle_write_single(req)
    -- 新模型：单寄存器写（视图可写性、越界、逆换算全部由管线校验）
    if rt.ready then
        return v2_write(req, 3, req.addr, { req.value }, {
            dev_id = req.dev_id, fc = req.fc, addr = req.addr, value = req.value,
        })
    end

    -- EHV：本机没有 u1，写操作落到 store 注册的本地 writer
    if not is_epm then
        local ec = local_write_one(req.n_dev, 3, req.addr, req.value)
        if ec then
            return core.encode_exception(req.dev_id, req.fc, ec)
        end
        log.info("slave", "本地写成功",
                 "dev=" .. req.dev_id, "n_addr=" .. req.addr,
                 "value=" .. req.value)
        return core.encode_response({
            dev_id = req.dev_id, fc = req.fc, addr = req.addr, value = req.value,
        })
    end

    local n_addr = req.addr

    local reg = store.get_reg_by_b(req.n_dev, 3, n_addr)
    if not reg then
        log.warn("slave", "写 非法 dev_id+n_addr=0x" .. string.format("%02X", req.dev_id)
                 .. "." .. n_addr)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_DATA_ADDRESS)
    end

    if reg.reg_type ~= 3 or (reg.rw ~= "rw" and reg.rw ~= "w") then
        log.warn("slave", "写 不可写 n_addr=" .. n_addr ..
                 " reg_type=" .. reg.reg_type .. " rw=" .. reg.rw)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_FUNCTION)
    end

    if reg.reg_count > 1 then
        log.warn("slave", "写 多寄存器点位不支持 0x06",
                 "n_addr=" .. n_addr, "reg_count=" .. reg.reg_count,
                 "请用 0x10 写整组 n_addr=" .. reg.base_n_addr)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_DATA_ADDRESS)
    end

    local adu = core.encode_request({
        dev_id = reg.dev_id,
        fc     = core.FC_WRITE_SINGLE_REGISTER,
        addr   = reg.s_addr,
        value  = req.value,
    })
    if not adu then
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_DATA_VALUE)
    end

    if not uart_lock.lock("slave_write_06") then
        log.warn("slave", "写穿透 获取 u1 锁超时")
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_GATEWAY_TARGET_FAILED)
    end

    uart485.u1_send(adu)
    local resp_adu, code = uart485.u1_wait_response(WRITE_TIMEOUT)
    uart_lock.unlock()

    if not resp_adu then
        log.warn("slave", "写穿透 超时 dev=" .. reg.dev_id .. " s_addr=" .. reg.s_addr)
        store.write_by_a(reg.dev_id, reg.s_addr, req.value, core.EXCEPTION_GATEWAY_TARGET_FAILED)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_GATEWAY_TARGET_FAILED)
    end

    local resp, err = core.decode_response(resp_adu, core.FC_WRITE_SINGLE_REGISTER)
    if not resp then
        log.warn("slave", "写穿透 解帧失败 dev=" .. reg.dev_id ..
                 " s_addr=" .. reg.s_addr .. " 内部错误=0x" .. string.format("%02X", err))
        store.write_by_a(reg.dev_id, reg.s_addr, req.value, core.EXCEPTION_SLAVE_DEVICE_FAILURE)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_SLAVE_DEVICE_FAILURE)
    end

    if resp.is_exception then
        log.warn("slave", "写穿透 从机异常 dev=" .. reg.dev_id ..
                 " s_addr=" .. reg.s_addr .. " ec=0x" .. string.format("%02X", resp.exception_code))
        store.write_by_a(reg.dev_id, reg.s_addr, req.value, resp.exception_code)
        return core.encode_exception(req.dev_id, req.fc, resp.exception_code)
    end

    store.write_by_a(reg.dev_id, reg.s_addr, req.value, 0)
    log.info("slave", "写穿透成功",
             "B.dev=" .. req.dev_id .. ".n_addr=" .. n_addr ..
             "→ A.dev=" .. reg.dev_id .. ".s_addr=" .. reg.s_addr,
             "value=0x" .. string.format("%04X", req.value))

    return core.encode_response({
        dev_id = req.dev_id,
        fc     = req.fc,
        addr   = n_addr,
        value  = req.value,
    })
end

-- ============================================================
-- 内部：处理写单个线圈（0x05）
-- ============================================================
local function handle_write_single_coil(req)
    -- 新模型：单线圈写（0xFF00 → 1，其余 → 0）
    if rt.ready then
        return v2_write(req, 1, req.addr, { (req.value == 0xFF00) and 1 or 0 }, {
            dev_id = req.dev_id, fc = req.fc, addr = req.addr, value = req.value,
        })
    end

    -- EHV：本地写线圈
    if not is_epm then
        local coil_val = (req.value == 0xFF00) and 1 or 0
        local ec = local_write_one(req.n_dev, 1, req.addr, coil_val)
        if ec then
            return core.encode_exception(req.dev_id, req.fc, ec)
        end
        log.info("slave", "本地写线圈成功",
                 "dev=" .. req.dev_id, "n_addr=" .. req.addr,
                 "value=" .. coil_val)
        return core.encode_response({
            dev_id = req.dev_id, fc = req.fc, addr = req.addr, value = req.value,
        })
    end

    local n_addr = req.addr

    local reg = store.get_reg_by_b(req.n_dev, 1, n_addr)
    if not reg then
        log.warn("slave", "写线圈 非法 dev_id+n_addr=0x" .. string.format("%02X", req.dev_id)
                 .. "." .. n_addr)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_DATA_ADDRESS)
    end

    if reg.reg_type ~= 1 or (reg.rw ~= "rw" and reg.rw ~= "w") then
        log.warn("slave", "写线圈 不可写 n_addr=" .. n_addr ..
                 " reg_type=" .. reg.reg_type .. " rw=" .. reg.rw)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_FUNCTION)
    end

    local coil_val = (req.value == 0xFF00) and 1 or 0

    local adu = core.encode_request({
        dev_id = reg.dev_id,
        fc     = core.FC_WRITE_SINGLE_COIL,
        addr   = reg.s_addr,
        value  = coil_val,
    })
    if not adu then
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_DATA_VALUE)
    end

    if not uart_lock.lock("slave_write_05") then
        log.warn("slave", "写线圈 获取 u1 锁超时")
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_GATEWAY_TARGET_FAILED)
    end

    uart485.u1_send(adu)
    local resp_adu = uart485.u1_wait_response(WRITE_TIMEOUT)
    uart_lock.unlock()

    if not resp_adu then
        log.warn("slave", "写线圈 超时 dev=" .. reg.dev_id .. " s_addr=" .. reg.s_addr)
        store.write_by_a(reg.dev_id, reg.s_addr, coil_val, core.EXCEPTION_GATEWAY_TARGET_FAILED)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_GATEWAY_TARGET_FAILED)
    end

    local resp, err = core.decode_response(resp_adu, core.FC_WRITE_SINGLE_COIL)
    if not resp then
        log.warn("slave", "写线圈 解帧失败 dev=" .. reg.dev_id .. " s_addr=" .. reg.s_addr ..
                 " 内部错误=0x" .. string.format("%02X", err))
        store.write_by_a(reg.dev_id, reg.s_addr, coil_val, core.EXCEPTION_SLAVE_DEVICE_FAILURE)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_SLAVE_DEVICE_FAILURE)
    end

    if resp.is_exception then
        log.warn("slave", "写线圈 从机异常 dev=" .. reg.dev_id .. " s_addr=" .. reg.s_addr ..
                 " ec=0x" .. string.format("%02X", resp.exception_code))
        store.write_by_a(reg.dev_id, reg.s_addr, coil_val, resp.exception_code)
        return core.encode_exception(req.dev_id, req.fc, resp.exception_code)
    end

    store.write_by_a(reg.dev_id, reg.s_addr, coil_val, 0)
    log.info("slave", "写线圈成功",
             "B.dev=" .. req.dev_id .. ".n_addr=" .. n_addr ..
             "→ A.dev=" .. reg.dev_id .. ".s_addr=" .. reg.s_addr,
             "value=" .. coil_val)

    return core.encode_response({
        dev_id = req.dev_id,
        fc     = req.fc,
        addr   = n_addr,
        value  = req.value,
    })
end

-- ============================================================
-- 内部：处理写多个线圈（0x0F）
-- ============================================================
local function handle_write_multiple_coils(req)
    -- 新模型：多线圈写（逐位归一后交给统一管线）
    if rt.ready then
        local words = {}
        for i = 1, req.qty do
            words[i] = (req.values[i] and req.values[i] ~= 0) and 1 or 0
        end
        return v2_write(req, 1, req.addr, words, {
            dev_id = req.dev_id, fc = req.fc, addr = req.addr, qty = req.qty,
        })
    end

    -- EHV：逐点位本地写线圈
    if not is_epm then
        for i = 0, req.qty - 1 do
            local v = (req.values[i + 1] and req.values[i + 1] ~= 0) and 1 or 0
            local ec = local_write_one(req.n_dev, 1, req.addr + i, v)
            if ec then
                return core.encode_exception(req.dev_id, req.fc, ec)
            end
        end
        log.info("slave", "本地写线圈(多)成功",
                 "dev=" .. req.dev_id, "n_addr=" .. req.addr, "qty=" .. req.qty)
        return core.encode_response({
            dev_id = req.dev_id, fc = req.fc, addr = req.addr, qty = req.qty,
        })
    end

    local first_err = nil
    local regs = {}

    for i = 0, req.qty - 1 do
        local reg = store.get_reg_by_b(req.n_dev, 1, req.addr + i)
        if not reg then
            first_err = core.EXCEPTION_ILLEGAL_DATA_ADDRESS
            break
        end
        if reg.reg_type ~= 1 or (reg.rw ~= "rw" and reg.rw ~= "w") then
            first_err = core.EXCEPTION_ILLEGAL_FUNCTION
            break
        end
        regs[i + 1] = reg
    end

    if not first_err then
        for i = 2, req.qty do
            if regs[i].dev_id ~= regs[1].dev_id
                or regs[i].s_addr ~= regs[1].s_addr + (i - 1)
            then
                first_err = core.EXCEPTION_ILLEGAL_DATA_ADDRESS
                break
            end
        end
    end

    if first_err then
        log.warn("slave", "写线圈(多) 校验失败 错误码=0x" .. string.format("%02X", first_err),
                 "B.dev=" .. req.dev_id .. ".n_addr=" .. req.addr .. " qty=" .. req.qty)
        return core.encode_exception(req.dev_id, req.fc, first_err)
    end

    local values = req.values

    local adu = core.encode_request({
        dev_id = regs[1].dev_id,
        fc     = core.FC_WRITE_MULTIPLE_COILS,
        addr   = regs[1].s_addr,
        qty    = req.qty,
        values = values,
    })
    if not adu then
        log.warn("slave", "写线圈(多) 组帧失败 qty=" .. req.qty)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_DATA_VALUE)
    end

    if not uart_lock.lock("slave_write_0f") then
        log.warn("slave", "写线圈(多) 获取 u1 锁超时")
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_GATEWAY_TARGET_FAILED)
    end

    uart485.u1_send(adu)
    local resp_adu = uart485.u1_wait_response(WRITE_TIMEOUT)
    uart_lock.unlock()

    if not resp_adu then
        log.warn("slave", "写线圈(多) 超时 dev=" .. regs[1].dev_id ..
                 " s_addr=" .. regs[1].s_addr .. " qty=" .. req.qty)
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_GATEWAY_TARGET_FAILED)
    end

    local resp, err = core.decode_response(resp_adu, core.FC_WRITE_MULTIPLE_COILS)
    if not resp then
        log.warn("slave", "写线圈(多) 解帧失败 内部错误=0x" .. string.format("%02X", err))
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_SLAVE_DEVICE_FAILURE)
    end

    if resp.is_exception then
        log.warn("slave", "写线圈(多) 从机异常 ec=0x" .. string.format("%02X", resp.exception_code))
        return core.encode_exception(req.dev_id, req.fc, resp.exception_code)
    end

    for i = 1, req.qty do
        store.write_by_a(regs[i].dev_id, regs[i].s_addr,
                         (values[i] and values[i] ~= 0) and 1 or 0, 0)
    end

    log.info("slave", "写线圈(多)成功",
             "B.dev=" .. req.dev_id .. ".n_addr=" .. req.addr .. " qty=" .. req.qty)
    return core.encode_response({
        dev_id = req.dev_id,
        fc     = req.fc,
        addr   = req.addr,
        qty    = req.qty,
    })
end

-- ============================================================
-- 内部：校验可写派生点（上行 2 个寄存器 Real → 源点 1 个 int16）
-- 返回：错误码, 源点寄存器, 取整后的写入值
-- ============================================================
local function check_calc_write(grp)
    local calc_reg = grp.regs[1]
    local src_tag  = calc_reg.calc and calc_reg.calc.from
    local src_reg  = src_tag and store.get_reg_by_tag(calc_reg.dev_id, src_tag)
    if not src_reg or not src_reg.s_addr
        or src_reg.reg_type ~= 3
        or (src_reg.rw ~= "rw" and src_reg.rw ~= "w") then
        log.warn("slave", "写穿透(多) 派生点源点不可写",
                 "tag=" .. tostring(src_tag))
        return core.EXCEPTION_ILLEGAL_DATA_ADDRESS
    end
    if calc_reg.up_type ~= "f32" then
        log.warn("slave", "写穿透(多) 派生点仅支持 f32 写回",
                 "tag=" .. tostring(calc_reg.tag))
        return core.EXCEPTION_ILLEGAL_DATA_VALUE
    end
    if #grp.values ~= 2 then
        log.warn("slave", "写穿透(多) 派生点必须写 2 个寄存器",
                 "tag=" .. tostring(calc_reg.tag) .. " qty=" .. #grp.values)
        return core.EXCEPTION_ILLEGAL_DATA_VALUE
    end

    local fv = core.unpack_f32(grp.values[1], grp.values[2], true)
    if type(fv) ~= "number" or fv ~= fv
        or fv == math.huge or fv == -math.huge then
        return core.EXCEPTION_ILLEGAL_DATA_VALUE
    end

    -- 四舍五入（负值按远离 0 处理）
    local iv
    if fv >= 0 then iv = math.floor(fv + 0.5) else iv = math.ceil(fv - 0.5) end
    if iv < -32768 or iv > 32767 then
        log.warn("slave", "写穿透(多) 派生点越界",
                 "tag=" .. tostring(calc_reg.tag) .. " value=" .. tostring(fv))
        return core.EXCEPTION_ILLEGAL_DATA_VALUE
    end

    return nil, src_reg, iv
end

-- ============================================================
-- 内部：处理写多个寄存器（0x10）
-- ============================================================
local function handle_write_multiple(req)
    -- 新模型：多寄存器写（整帧预校验由管线保证，失败整帧不写）
    if rt.ready then
        return v2_write(req, 3, req.addr, req.values, {
            dev_id = req.dev_id, fc = req.fc, addr = req.addr, qty = req.qty,
        })
    end

    -- EHV：逐点位本地写寄存器
    if not is_epm then
        for i = 0, req.qty - 1 do
            local ec = local_write_one(req.n_dev, 3, req.addr + i, req.values[i + 1])
            if ec then
                return core.encode_exception(req.dev_id, req.fc, ec)
            end
        end
        log.info("slave", "本地写寄存器(多)成功",
                 "dev=" .. req.dev_id, "n_addr=" .. req.addr, "qty=" .. req.qty)
        return core.encode_response({
            dev_id = req.dev_id, fc = req.fc, addr = req.addr, qty = req.qty,
        })
    end

    local regs = {}
    for i = 0, req.qty - 1 do
        local n_addr = req.addr + i
        local reg = store.get_reg_by_b(req.n_dev, 3, n_addr)

        if not reg then
            log.warn("slave", "写穿透(多) 校验失败 错误码=0x02",
                     "B.dev=" .. req.dev_id .. ".n_addr=" .. n_addr .. " 未配置")
            return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_DATA_ADDRESS)
        end
        if reg.reg_type ~= 3 or (reg.rw ~= "rw" and reg.rw ~= "w") then
            log.warn("slave", "写穿透(多) 校验失败 错误码=0x01",
                     "B.dev=" .. req.dev_id .. ".n_addr=" .. n_addr ..
                     " reg_type=" .. reg.reg_type .. " rw=" .. tostring(reg.rw))
            return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_FUNCTION)
        end
        regs[i + 1] = reg
    end

    local groups = {}
    local cur = nil
    for i = 1, req.qty do
        local reg  = regs[i]
        local base = reg.base_n_addr or reg.n_addr
        if not cur or cur.base_n_addr ~= base then
            cur = {
                base_n_addr = base,
                base_s_addr = reg.base_s_addr or reg.s_addr,
                reg_count   = reg.reg_count or 1,
                regs        = {},
                values      = {},
            }
            groups[#groups + 1] = cur
        end
        cur.regs[#cur.regs + 1]     = reg
        cur.values[#cur.values + 1] = req.values[i]
    end

    for _, grp in ipairs(groups) do
        if grp.regs[1].n_addr ~= grp.base_n_addr or #grp.regs ~= grp.reg_count then
            log.warn("slave", "写穿透(多) 校验失败 错误码=0x02",
                     "B.dev=" .. req.dev_id .. ".n_addr=" .. req.addr .. " qty=" .. req.qty ..
                     " 组首=" .. grp.base_n_addr .. " 覆盖首=" .. grp.regs[1].n_addr ..
                     " 覆盖数=" .. #grp.regs .. " 组大小=" .. grp.reg_count)
            return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_ILLEGAL_DATA_ADDRESS)
        end
    end

    -- 第一遍：只校验所有组，任何一组非法则整帧不写
    for _, grp in ipairs(groups) do
        if grp.regs[1].calc then
            local err, src_reg, iv = check_calc_write(grp)
            if err then
                log.warn("slave", "写穿透(多) 预校验失败 整帧不写 错误码=0x" ..
                         string.format("%02X", err),
                         "B.dev=" .. req.dev_id .. ".n_addr=" .. req.addr .. " qty=" .. req.qty)
                return core.encode_exception(req.dev_id, req.fc, err)
            end
            grp.calc_src = src_reg
            grp.calc_int = iv
        end
    end

    if not uart_lock.lock("slave_write_10") then
        log.warn("slave", "写穿透(多) 获取 u1 锁超时")
        return core.encode_exception(req.dev_id, req.fc, core.EXCEPTION_GATEWAY_TARGET_FAILED)
    end

    local first_err = nil

    for _, grp in ipairs(groups) do
        if grp.regs[1].calc then
            -- 可写派生点：上行 2 个寄存器(Real) → 解成数值 → 四舍五入 → 写回源点 1 个 int16 寄存器
            local calc_reg = grp.regs[1]
            local src_tag  = calc_reg.calc and calc_reg.calc.from
            local src_reg  = src_tag and store.get_reg_by_tag(calc_reg.dev_id, src_tag)
            if not src_reg or not src_reg.s_addr
                or src_reg.reg_type ~= 3
                or (src_reg.rw ~= "rw" and src_reg.rw ~= "w") then
                log.warn("slave", "写穿透(多) 派生点源点不可写",
                         "tag=" .. tostring(src_tag))
                first_err = core.EXCEPTION_ILLEGAL_DATA_ADDRESS
                break
            end
            if calc_reg.up_type ~= "f32" then
                log.warn("slave", "写穿透(多) 派生点仅支持 f32 写回",
                         "tag=" .. tostring(calc_reg.tag))
                first_err = core.EXCEPTION_ILLEGAL_DATA_VALUE
                break
            end
            if #grp.values ~= 2 then
                log.warn("slave", "写穿透(多) 派生点必须写 2 个寄存器",
                         "tag=" .. tostring(calc_reg.tag) .. " qty=" .. #grp.values)
                first_err = core.EXCEPTION_ILLEGAL_DATA_VALUE
                break
            end

            local fv = core.unpack_f32(grp.values[1], grp.values[2], true)
            if type(fv) ~= "number" or fv ~= fv
                or fv == math.huge or fv == -math.huge then
                first_err = core.EXCEPTION_ILLEGAL_DATA_VALUE
                break
            end

            -- 四舍五入（负值按远离 0 处理）
            local iv
            if fv >= 0 then iv = math.floor(fv + 0.5) else iv = math.ceil(fv - 0.5) end
            if iv < -32768 or iv > 32767 then
                log.warn("slave", "写穿透(多) 派生点越界",
                         "tag=" .. tostring(calc_reg.tag) .. " value=" .. tostring(fv))
                first_err = core.EXCEPTION_ILLEGAL_DATA_VALUE
                break
            end

            local adu = core.encode_request({
                dev_id = src_reg.dev_id,
                fc     = core.FC_WRITE_SINGLE_REGISTER,
                addr   = src_reg.s_addr,
                value  = iv & 0xFFFF,
            })
            if not adu then
                first_err = core.EXCEPTION_ILLEGAL_DATA_VALUE
                break
            end

            uart485.u1_send(adu)
            local resp_adu = uart485.u1_wait_response(WRITE_TIMEOUT)
            if not resp_adu then
                first_err = core.EXCEPTION_GATEWAY_TARGET_FAILED
                break
            end

            local resp, err = core.decode_response(resp_adu, core.FC_WRITE_SINGLE_REGISTER)
            if not resp then
                first_err = core.EXCEPTION_SLAVE_DEVICE_FAILURE
                break
            end
            if resp.is_exception then
                first_err = resp.exception_code
                break
            end

            -- 缓存存有符号值（与 master 对 i16 的处理一致）
            store.write_by_a(src_reg.dev_id, src_reg.s_addr, iv, 0)
        elseif grp.reg_count > 1 then
            local adu = core.encode_request({
                dev_id = grp.regs[1].dev_id,
                fc     = core.FC_WRITE_MULTIPLE_REGISTERS,
                addr   = grp.base_s_addr,
                qty    = grp.reg_count,
                values = grp.values,
            })
            if not adu then
                first_err = core.EXCEPTION_ILLEGAL_DATA_VALUE
                break
            end

            uart485.u1_send(adu)
            local resp_adu = uart485.u1_wait_response(WRITE_TIMEOUT)

            if not resp_adu then
                first_err = core.EXCEPTION_GATEWAY_TARGET_FAILED
                break
            end

            local resp, err = core.decode_response(resp_adu, core.FC_WRITE_MULTIPLE_REGISTERS)
            if not resp then
                first_err = core.EXCEPTION_SLAVE_DEVICE_FAILURE
                log.warn("slave", "写穿透(多) 解帧失败 内部错误=0x" ..
                         string.format("%02X", err))
                break
            end
            if resp.is_exception then
                first_err = resp.exception_code
                break
            end

            for k, reg in ipairs(grp.regs) do
                store.write_by_a(reg.dev_id, reg.s_addr, grp.values[k], 0)
            end
        else
            local reg = grp.regs[1]
            local adu = core.encode_request({
                dev_id = reg.dev_id,
                fc     = core.FC_WRITE_SINGLE_REGISTER,
                addr   = reg.s_addr,
                value  = grp.values[1],
            })
            if not adu then
                first_err = core.EXCEPTION_ILLEGAL_DATA_VALUE
                break
            end

            uart485.u1_send(adu)
            local resp_adu = uart485.u1_wait_response(WRITE_TIMEOUT)

            if not resp_adu then
                first_err = core.EXCEPTION_GATEWAY_TARGET_FAILED
                break
            end

            local resp, err = core.decode_response(resp_adu, core.FC_WRITE_SINGLE_REGISTER)
            if not resp then
                first_err = core.EXCEPTION_SLAVE_DEVICE_FAILURE
                break
            end
            if resp.is_exception then
                first_err = resp.exception_code
                break
            end

            store.write_by_a(reg.dev_id, reg.s_addr, grp.values[1], 0)
        end
    end

    uart_lock.unlock()

    if first_err then
        log.warn("slave", "写穿透(多) 失败 错误码=0x" .. string.format("%02X", first_err),
                 "B.dev=" .. req.dev_id .. ".n_addr=" .. req.addr .. " qty=" .. req.qty)
        return core.encode_exception(req.dev_id, req.fc, first_err)
    end

    log.info("slave", "写穿透(多)成功",
             "B.dev=" .. req.dev_id .. ".n_addr=" .. req.addr .. " qty=" .. req.qty ..
             " 组数=" .. #groups)
    return core.encode_response({
        dev_id = req.dev_id,
        fc     = req.fc,
        addr   = req.addr,
        qty    = req.qty,
    })
end

-- ============================================================
-- 主循环
-- ============================================================
sys.taskInit(function()
    sys.wait(3000)

    if not rt.ready then
        while store.get_all_regs() == nil or #store.get_all_regs() == 0 do
            sys.wait(500)
        end
    end

    local accepted_str = {}
    for _, d in ipairs(uplink_dev_list) do
        accepted_str[#accepted_str + 1] = "0x" .. string.format("%02X", d)
    end
    log.info("slave", "从站启动",
             "串口=u2",
             "接受地址=[" .. table.concat(accepted_str, ", ") .. "]",
             "广播=0x00")

    while true do
        local adu = uart485.u2_wait_response(60000)
        if not adu then
            goto continue
        end

        local req, err = core.decode_request(adu)
        if not req then
            log.warn("slave", "解请求失败 err=0x" .. string.format("%02X", err))
            goto continue
        end

        if not accepted_dev[req.dev_id] then
            goto continue
        end

        -- 上行地址 → 下行设备号：store 内部统一按下行设备号寻址
        -- 广播 0x00 不做映射，保持原有行为；新模型直接以 up_dev 为索引键，无需翻译
        if not rt.ready then
            req.n_dev = store.get_down_dev(req.dev_id) or req.dev_id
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
            uart485.u2_send(resp)
        end

        ::continue::
    end
end)
