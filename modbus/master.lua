--[[
@module  master
@summary Modbus 主站轮询任务（走 u1 串口；新模型 runtime_v2 单栈）
@version 2.0
@date    2026.12.12
@usage
EPM 与 EHV 共用：EPM 的 u1 接仪表/电表/热表，EHV 的 u1 接变频器。
EHV 同时还有本机 GPIO 采集（sampler），两条链路互不影响。

工作方式：
  1. 轮询块由 collector 在装配期算好（按 dev+功能码分组、连续地址合并），
     这里只负责「发请求 → 解帧 → 把整块应答交给采集调度」；
  2. core.encode_request 组帧 → hardware.u1_send → wait_response；
  3. core.decode_response 解帧 → rt.on_poll(block, words, errcode)；
  4. 缓存更新后，上行从站（u2）与 MQTT 立刻能读到新值。
]]
local uart485   = require "hardware"
local core      = require "core"
local uart_lock = require "uart_lock"
local trace = require "modbus_trace"
local rt        = require "runtime_v2"

-- ============================================================
-- 配置
-- ============================================================
local POLL_INTERVAL_MS    = 5000   -- 每轮所有设备轮完后等待多久
-- 单次请求等响应超时：9600 波特率下从机正常回帧在 50ms 内
local RESPONSE_TIMEOUT_MS = 800
local FRAME_GAP_MS        = 20     -- 同一设备两次请求之间的间隔（防总线压力）

-- ============================================================
-- 内部：轮询单个块（一次请求读一段连续寄存器）
-- 应答/失败都通过 rt.on_poll 统一回填（collector 负责拆字解码）
-- ============================================================
local function poll_block(block)
    local qty      = block.qty
    local dev_id   = block.dev
    local start    = block.start
    local qty_limit = core.is_bit_fc(block.fc) and core.MAX_READ_BITS or core.MAX_READ_REGS
    if qty < 1 or qty > qty_limit then
        log.warn("master", "qty 越界，跳过 dev=" .. tostring(dev_id))
        return false
    end

    local adu = core.encode_request({
        dev_id = dev_id,
        fc     = block.fc,
        addr   = start,
        qty    = qty,
    })
    if not adu then
        log.warn("master", "encode_request 失败 dev=" .. tostring(dev_id))
        return false
    end

    -- 获取 u1 互斥锁（写穿透可能正在用 u1，等它用完）
    if not uart_lock.lock("master_poll") then
        log.warn("master", "获取 u1 锁超时，跳过 dev=" .. tostring(dev_id))
        return false
    end

    local mark = trace.start("poll")
    local sent = uart485.u1_send(adu)
    local resp_adu, _, partial = uart485.u1_wait_response(RESPONSE_TIMEOUT_MS)
    uart_lock.unlock()

    if not resp_adu then
        trace.master(mark, sent, adu, partial, nil, nil, true)
        log.warn("master", "无响应 dev=" .. tostring(dev_id) .. " fc=" .. block.fc,
                 "qty=" .. qty)
        rt.on_poll(block, nil, core.EXCEPTION_GATEWAY_TARGET_FAILED)
        return false
    end

    local resp, err = core.decode_response(resp_adu, block.fc)
    trace.master(mark, sent, adu, resp_adu, resp, err)
    if not resp then
        log.warn("master", "decode_response 失败 dev=" .. tostring(dev_id),
                 "内部错误码=0x" .. string.format("%02X", err))
        rt.on_poll(block, nil, core.EXCEPTION_SLAVE_DEVICE_FAILURE)
        return false
    end

    if resp.is_exception then
        log.warn("master", "异常响应 dev=" .. tostring(dev_id),
                 "fc=0x" .. string.format("%02X", block.fc),
                 "异常码=0x" .. string.format("%02X", resp.exception_code))
        rt.on_poll(block, nil, resp.exception_code)
        return false
    end

    rt.on_poll(block, resp.values, 0)
    log.info("master", "轮询成功", "dev=" .. tostring(dev_id),
             "fc=0x" .. string.format("%02X", block.fc),
             "addr=" .. start, "qty=" .. qty)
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
    for _, pid in ipairs(rt.point_ids()) do
        local v = rt.get(pid)
        items[#items + 1] = tostring(pid) .. "=" .. tostring(v)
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
-- 主循环（模型已由 main 完成装配）
-- ============================================================
sys.taskInit(function()
    sys.wait(3000)

    while not rt.ready do
        sys.wait(500)
    end

    log.info("master", "主站轮询启动",
             "串口=u1",
             "轮询间隔=" .. POLL_INTERVAL_MS .. "ms",
             "块数=" .. #rt.poll_blocks())

    local round = 0
    local total_ok = 0
    local total_fail = 0
    while true do
        round = round + 1

        local blocks = rt.poll_blocks()
        log.info("master", "第 " .. round .. " 轮开始", "块数=" .. #blocks)

        local ok_count = 0
        local fail_count = 0

        trace.begin_round(round)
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

        trace.end_round()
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
