--[[
@module  master
@summary Modbus 主站轮询任务（EPM 专用，走 u1 串口）
@version 1.1
@date    2026.11.18
@usage
与旧版差异：
  1. store.init 已上移到 main.lua，本模块不再负责初始化缓存
  2. 锁模块由 downlink_uart_lock 改名为 uart_lock
  3. 仅在 EPM 板型下由 main 加载（EHV 没有主站链路）

工作方式：
  1. 按 (dev_id, reg_type, s_addr) 排序后，把同一设备同一类型的连续 s_addr 合并成一次请求
  2. core.encode_request 组帧 → hardware.u1_send → wait_response
  3. core.decode_response 解帧 → store.write_by_a 更新缓存
  4. 缓存更新后，上行从站（u2）立刻能读到新值
]]

local uart485   = require "hardware"
local core      = require "core"
local store     = require "store"
local uart_lock = require "uart_lock"
-- 新模型运行时：表 3 等新格式点表时由 main 完成装配，此处按 ready 自动切换
local rt        = require "runtime_v2"

-- 统一轮询块的字段（兼容旧 {dev_id,start_addr,regs} 与新 {dev,start,points}）
local function blk_dev(b)   return b.dev_id or b.dev end
local function blk_start(b) return b.start_addr or b.start end
local function blk_qty(b)   return b.qty or #b.regs end

-- 采集失败：把错误码写到该块覆盖的全部点位
local function fail_block(block, code)
    if rt.ready then
        rt.on_poll(block, nil, code)
    else
        for _, r in ipairs(block.regs) do
            store.write_by_a(r.dev_id, r.s_addr, 0xFFFF, code)
        end
    end
end

-- ============================================================
-- 配置
-- ============================================================
local POLL_INTERVAL_MS    = 5000   -- 每轮所有设备轮完后等待多久
-- 单次请求等响应超时：9600 波特率下从机正常回帧在 50ms 内
local RESPONSE_TIMEOUT_MS = 800
local FRAME_GAP_MS        = 20     -- 同一设备两次请求之间的间隔（防总线压力）

-- reg_type → Modbus 读功能码映射（reg_type 数字 = 功能码数字，业界惯例）
local REG_TYPE_TO_FC = {
    [1] = core.FC_READ_COILS,              -- 1:coil      → 0x01
    [2] = core.FC_READ_DISCRETE_INPUTS,    -- 2:discrete  → 0x02
    [3] = core.FC_READ_HOLDING_REGISTERS,  -- 3:holding   → 0x03
    [4] = core.FC_READ_INPUT_REGISTERS,    -- 4:input     → 0x04
}

-- ============================================================
-- 内部：把点表按 (dev_id, reg_type) 分块，连续 s_addr 合并
-- ============================================================
local function build_poll_blocks(all_regs)
    -- 派生点（无 s_addr）和只写点（rw="w"）不参与轮询
    local list = {}
    for _, r in ipairs(all_regs) do
        if r.s_addr ~= nil and r.rw ~= "w" then list[#list + 1] = r end
    end
    table.sort(list, function(a, b)
        if a.dev_id ~= b.dev_id then return a.dev_id < b.dev_id end
        if a.reg_type ~= b.reg_type then return a.reg_type < b.reg_type end
        return a.s_addr < b.s_addr
    end)

    local blocks = {}
    local current_block = nil

    for _, r in ipairs(list) do
        local fc = REG_TYPE_TO_FC[r.reg_type]

        if not fc then
            log.warn("master", "reg_type=" .. tostring(r.reg_type) .. " 不支持，跳过 dev_id=" .. r.dev_id)
        else
            local qty_limit = core.is_bit_fc(fc) and core.MAX_READ_BITS or core.MAX_READ_REGS

            if not current_block
                or current_block.dev_id ~= r.dev_id
                or current_block.fc ~= fc
                or r.s_addr ~= current_block.start_addr + #current_block.regs
                or #current_block.regs >= qty_limit
            then
                current_block = {
                    dev_id     = r.dev_id,
                    fc         = fc,
                    start_addr = r.s_addr,
                    regs       = { r },
                }
                blocks[#blocks + 1] = current_block
            else
                current_block.regs[#current_block.regs + 1] = r
            end
        end
    end

    return blocks
end

-- ============================================================
-- 内部：轮询单个块（一次请求读一段连续寄存器）
-- ============================================================
local function poll_block(block)
    local qty = blk_qty(block)
    local dev_id = blk_dev(block)
    local start_addr = blk_start(block)
    local qty_limit = core.is_bit_fc(block.fc) and core.MAX_READ_BITS or core.MAX_READ_REGS
    if qty < 1 or qty > qty_limit then
        log.warn("master", "qty 越界，跳过 dev=" .. dev_id)
        return false
    end

    local adu = core.encode_request({
        dev_id = dev_id,
        fc     = block.fc,
        addr   = start_addr,
        qty    = qty,
    })
    if not adu then
        log.warn("master", "encode_request 失败 dev=" .. dev_id)
        return false
    end

    -- 获取 u1 互斥锁（写穿透可能正在用 u1，等它用完）
    if not uart_lock.lock("master_poll") then
        log.warn("master", "获取 u1 锁超时，跳过 dev=" .. dev_id)
        return false
    end

    uart485.u1_send(adu)
    local resp_adu, code = uart485.u1_wait_response(RESPONSE_TIMEOUT_MS)
    uart_lock.unlock()

    if not resp_adu then
        log.warn("master", "无响应 dev=" .. dev_id .. " fc=" .. block.fc,
                 "qty=" .. qty)
        fail_block(block, core.EXCEPTION_GATEWAY_TARGET_FAILED)
        return false
    end

    local resp, err = core.decode_response(resp_adu, block.fc)
    if not resp then
        log.warn("master", "decode_response 失败 dev=" .. dev_id,
                 "内部错误码=0x" .. string.format("%02X", err))
        fail_block(block, core.EXCEPTION_SLAVE_DEVICE_FAILURE)
        return false
    end

    if resp.is_exception then
        log.warn("master", "异常响应 dev=" .. dev_id,
                 "fc=0x" .. string.format("%02X", block.fc),
                 "异常码=0x" .. string.format("%02X", resp.exception_code))
        fail_block(block, resp.exception_code)
        return false
    end

    -- 新模型：整块应答交给采集调度，按点位偏移拆字 + 解码
    if rt.ready then
        rt.on_poll(block, resp.values, 0)
        log.info("master", "轮询成功", "dev=" .. dev_id,
                 "fc=0x" .. string.format("%02X", block.fc),
                 "addr=" .. start_addr, "qty=" .. qty, "模型=v2")
        return true
    end

    -- 写回缓存：按 reg_count 决定写 1 个还是组合写
    -- u32（reg_count=2）高位在前，拼成一个值后写到 base_s_addr；第 2 个 reg 对象跳过
    local i = 1
    while i <= #block.regs do
        local reg = block.regs[i]
        local raw = resp.values[i]
        if raw == nil then
            log.warn("master", "响应缺值 dev=" .. block.dev_id,
                     "s_addr=" .. reg.s_addr .. " 期望第" .. i .. "个值")
            store.write_by_a(reg.dev_id, reg.s_addr, 0xFFFF, core.EXCEPTION_SLAVE_DEVICE_FAILURE)
            i = i + 1
        elseif reg.reg_count and reg.reg_count > 1
           and (reg.group_offset == 0)
           and (reg.data_type == "u32" or reg.data_type == "i32" or reg.data_type == "f32") then
            -- 32 位值（u32 / i32 / f32）：高位寄存器在前（Modbus 大端）
            local low = resp.values[i + 1]
            if low == nil then
                log.warn("master", reg.data_type .. " 缺低位 dev=" .. block.dev_id .. " s_addr=" .. reg.s_addr)
                store.write_by_a(reg.dev_id, reg.s_addr, 0xFFFF, core.EXCEPTION_SLAVE_DEVICE_FAILURE)
            else
                local val
                if reg.data_type == "f32" then
                    -- REAL4：两个寄存器解成 IEEE 754 浮点
                    val = core.unpack_f32(raw, low)
                else
                    val = (raw * 65536) + low
                    -- i32 取负数（最高位=1 时）
                    if reg.data_type == "i32" and val >= 0x80000000 then
                        val = val - 0x100000000
                    end
                end
                -- base slot 存完整值（MQTT callack 取这个）
                store.write_by_a(reg.dev_id, reg.s_addr, val, 0)
                -- 同时把低位 slot 的 errcode 清零，避免 slave 读低字时因未初始化而返回异常
                store.write_by_a(reg.dev_id, reg.s_addr + 1, low, 0)
            end
            i = i + reg.reg_count  -- 跳过后续 group_offset 的 reg 对象
        else
            -- 单寄存器：按 data_type 处理符号（i16 需要把补码转成有符号数）
            local val = raw
            if reg.data_type == "i16" and val >= 0x8000 then
                val = val - 0x10000
            end
            store.write_by_a(reg.dev_id, reg.s_addr, val, 0)
            i = i + 1
        end
    end

    log.info("master", "轮询成功",
             "dev=" .. block.dev_id,
             "fc=0x" .. string.format("%02X", block.fc),
             "addr=" .. block.start_addr,
             "qty=" .. qty)
    return true
end

-- ============================================================
-- 调试：每轮轮询结束后打印当前点表全部 tag 的值
-- 关闭时把 DEBUG_DUMP_POINTS 改成 false 即可
-- ============================================================
local DEBUG_DUMP_POINTS = true
local DEBUG_DUMP_PER_LINE = 8      -- 每行打印多少个 tag

local function dump_point_snapshot()
    local items = {}
    if rt.ready then
        for _, pid in ipairs(rt.point_ids()) do
            local v = rt.get(pid)
            items[#items + 1] = tostring(pid) .. "=" .. tostring(v)
        end
    else
        for _, p in ipairs(store.get_point_values()) do
            local v = p.values and p.values[1]
            items[#items + 1] = tostring(p.tag) .. "=" .. tostring(v)
        end
    end
    if #items == 0 then
        log.info("master", "点表快照", "(空)")
        return
    end
    for i = 1, #items, DEBUG_DUMP_PER_LINE do
        local seg = {}
        local last = math.min(i + DEBUG_DUMP_PER_LINE - 1, #items)
        for j = i, last do seg[#seg + 1] = items[j] end
        log.info("master", "点表快照", table.concat(seg, ", "))
    end
end

-- ============================================================
-- 主循环（cache 已由 main.init 完成）
-- ============================================================
sys.taskInit(function()
    sys.wait(3000)

    log.info("master", "主站轮询启动",
             "串口=u1",
             "轮询间隔=" .. POLL_INTERVAL_MS .. "ms")

    local round = 0
    local total_ok = 0
    local total_fail = 0
    while true do
        round = round + 1

        local blocks
        if rt.ready then
            blocks = rt.poll_blocks()
        else
            blocks = build_poll_blocks(store.get_all_regs())
        end

        log.info("master", "第 " .. round .. " 轮开始", "块数=" .. #blocks)

        local ok_count = 0
        local fail_count = 0

        for _, block in ipairs(blocks) do
            -- 有上行写穿透在等 u1 时，先让出总线
            local wait_tick = 0
            while uart_lock.has_waiter() and wait_tick < 200 do
                sys.wait(10)
                wait_tick = wait_tick + 10
            end

            if poll_block(block) then
                ok_count = ok_count + 1
            else
                fail_count = fail_count + 1
            end
            sys.wait(FRAME_GAP_MS)
        end

        total_ok   = total_ok + ok_count
        total_fail = total_fail + fail_count
        local total = total_ok + total_fail
        local rate = (total > 0) and (total_ok * 100.0 / total) or 0

        log.info("master", "第 " .. round .. " 轮结束",
                 "成功=" .. ok_count, "失败=" .. fail_count,
                 "累计成功=" .. total_ok, "累计失败=" .. total_fail,
                 "成功率=" .. string.format("%.2f%%", rate))

        if DEBUG_DUMP_POINTS then
            dump_point_snapshot()
        end

        sys.wait(POLL_INTERVAL_MS)
    end
end)
