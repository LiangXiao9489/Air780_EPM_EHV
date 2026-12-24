-- 仅 RAM 中的限时诊断。TX/RX 一律以网关为视角。
local core = require "core"
local sender = require "sender"
local topics = require "topics"
local trace = {}
local settings = {
    modbus_trace_enable = 0,
    modbus_trace_minutes = 10,
    modbus_trace_port = "both",
}
local streams = {}
local sequence = 0
local expiry_timer, flush_timer
local MAX_FRAMES, PART_SIZE = 48, 4
local errors = {
    [core.ERR_FRAME_SHORT] = "length_error",
    [core.ERR_BYTECOUNT] = "length_error",
    [core.ERR_CRC] = "crc_error",
    [core.ERR_FC_MISMATCH] = "fc_error",
    [core.ERR_PARAM] = "param_error",
    [core.ERR_EXCEPTION_CODE] = "exception_error",
}

function trace.get(key)
    return settings[key]
end

local function enabled(port)
    return settings.modbus_trace_enable == 1 and
        (settings.modbus_trace_port == "both" or settings.modbus_trace_port == port)
end

local function batch(port, kind, round)
    if not enabled(port) then return end
    local conn = sender.trace_connection()
    if not conn then return end
    return {port=port, kind=kind, round=round, conn=conn, start=mcu.ticks(),
            frames={}, dropped=0}
end

function trace.begin_round(round)
    streams.poll = batch("u1", "poll", round)
end

function trace.start(kind)
    local port = kind == "slave" and "u2" or "u1"
    if not enabled(port) then return end
    local conn = sender.trace_connection()
    if not conn then return end
    if kind ~= "poll" and (not streams[kind] or streams[kind].conn ~= conn) then
        streams[kind] = batch(port, kind)
    end
    local b = streams[kind]
    if not b or b.conn ~= conn then return end
    return {kind=kind, session=streams, conn=conn, tick=mcu.ticks(), ts=os.time()}
end

local function record(mark, tx, rx, status, err, exception)
    if mark.session ~= streams or mark.conn ~= sender.trace_connection() then return end
    local b = streams[mark.kind]
    -- U2 处理/写穿透期间可能已跨过定时上报边界。
    if not b then
        b = batch(mark.kind == "slave" and "u2" or "u1", mark.kind)
        streams[mark.kind] = b
    end
    if #b.frames >= MAX_FRAMES then
        b.dropped = b.dropped + 1
        return
    end
    tx, rx = tx or "", rx or ""
    local req = b.port == "u1" and tx or rx
    local fc = req:byte(2)
    local qty
    if fc == 5 or fc == 6 then qty = 1
    elseif #req >= 6 then qty = core.unpack_u16(req, 5) end
    b.frames[#b.frames+1] = {
        ts=mark.ts, tick_ms=mark.tick, ms=(mcu.ticks()-mark.tick) & 0xFFFFFFFF,
        dev=req:byte(1), fc=fc, addr=#req >= 4 and core.unpack_u16(req, 3) or nil,
        qty=qty, status=status, err=err, exception=exception,
        tx=#tx > 0 and tx:sub(1,256):toHex() or "",
        rx=#rx > 0 and rx:sub(1,256):toHex() or "",
        truncated=(#tx > 256 or #rx > 256) or nil,
    }
end

function trace.master(mark, sent, tx, rx, resp, err, timed_out)
    if not mark then return end
    local status = "ok"
    if not sent then status = "send_error"
    elseif timed_out and rx then status = "frame_timeout"
    elseif not rx then status = "timeout"
    elseif not resp then status = errors[err] or "decode_error"
    elseif resp.dev_id ~= tx:byte(1) then status = "addr_error"
    elseif resp.is_exception then status = "exception"
    elseif mark.kind == "poll" then
        local qty = core.unpack_u16(tx, 5)
        local bytes = core.is_bit_fc(resp.fc) and math.ceil(qty/8) or qty*2
        if resp.byte_count ~= bytes then status = "length_error" end
    end
    record(mark, tx, rx, status, err, resp and resp.exception_code)
end

function trace.slave(mark, rx, tx, status, err)
    if not mark then return end
    local exception
    if err then status = errors[err] or "decode_error"
    elseif not status and tx and tx:byte(2) >= 128 then
        status, exception = "exception", tx:byte(3)
    end
    record(mark, tx, rx, status or "ok", err, exception)
end

local function flush(kind)
    local b = streams[kind]
    streams[kind] = nil
    if not b or #b.frames == 0 or b.conn ~= sender.trace_connection() then return end
    sequence = sequence + 1
    local msg = {
        cmd="modbusTrace", port=b.port, kind=kind, round=b.round, seq=sequence,
        ts=os.time(), cost_ms=(mcu.ticks()-b.start) & 0xFFFFFFFF,
        total=#b.frames, dropped=b.dropped, parts=math.ceil(#b.frames/PART_SIZE),
    }
    msg.ok, msg.ignored = 0, 0
    for _, frame in ipairs(b.frames) do
        if frame.status == "ok" or frame.status == "broadcast" then
            msg.ok = msg.ok + 1
        elseif frame.status == "ignored" then
            msg.ignored = msg.ignored + 1
        end
    end
    msg.fail = msg.total - msg.ok - msg.ignored
    for part=1,msg.parts do
        msg.part, msg.frames = part, {}
        for i=(part-1)*PART_SIZE+1,math.min(part*PART_SIZE,#b.frames) do
            msg.frames[#msg.frames+1] = b.frames[i]
        end
        local ok, payload = pcall(json.encode, msg)
        if not ok or type(payload) ~= "string" or not sender.publish_trace(topics.UP_TRACE, payload) then
            log.warn("trace", "drop", sequence, part)
            break
        end
    end
end

function trace.end_round()
    flush("poll")
end

local function flush_async()
    flush("write")
    flush("slave")
end

local function stop()
    settings.modbus_trace_enable = 0
    streams = {}
    if flush_timer then sys.timerStop(flush_timer) end
    flush_timer = nil
    sender.clear_trace()
end

local function expire()
    expiry_timer = nil
    stop()
    sys.publish("MODBUS_TRACE_EXPIRED")
end

function trace.configure(values)
    local active = values.modbus_trace_enable or settings.modbus_trace_enable
    if expiry_timer then sys.timerStop(expiry_timer) end
    expiry_timer = nil
    stop()
    for key, value in pairs(values) do settings[key] = value end
    settings.modbus_trace_enable = active
    if active == 1 then
        expiry_timer = sys.timerStart(expire, settings.modbus_trace_minutes * 60000)
        if not expiry_timer then
            expire()
            return false
        end
        flush_timer = sys.timerLoopStart(flush_async, 1000)
        if not flush_timer then
            sys.timerStop(expiry_timer)
            expire()
            return false
        end
    end
    return true
end

sys.subscribe("MQTT_DISCONNECTED", function() streams = {} end)

return trace
