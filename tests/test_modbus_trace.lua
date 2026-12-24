-- lua tests/test_modbus_trace.lua
-- 用真实 cfg、sender、主从站和 Modbus 编解码器，替换硬件与 LuatOS 调度。
package.path = "./modbus/?.lua;./wireless/mqtt/?.lua;./wireless/mqtt/protocol/?.lua;" .. package.path
local function noop() end
local events, timers, tasks, packets, encoded = {}, {}, {}, {}, {}
local tick, sender_task = 0, nil
log = {info=noop, warn=noop, error=noop, debug=noop}
mcu = {ticks=function() return tick end, unique_id=function() return "AB" end}
function string.toHex(s)
    return (s:gsub(".", function(c) return string.format("%02X", c:byte()) end))
end
json = {encode=function(obj)
    local copy = {}
    for k,v in pairs(obj) do copy[k] = v end
    encoded[#encoded+1] = copy
    return tostring(#encoded)
end}
local function timer(fn, ms) timers[ms] = fn return ms end
sys = {
    subscribe=function(name, fn) events[name] = fn end,
    publish=function(name) if events[name] then events[name]() end end,
    timerStart=timer, timerLoopStart=timer, timerStop=function(id) timers[id] = nil end,
    taskInit=function(fn) tasks[#tasks+1] = coroutine.create(fn) end,
    taskInitEx=function(fn) sender_task = coroutine.create(fn) end,
    waitMsg=coroutine.yield, sendMsg=noop, wait=coroutine.yield,
}
local function resume(co, ...)
    local ok, value = coroutine.resume(co, ...)
    assert(ok, value)
    return value
end
local client = {publish=function(_, topic, payload, qos, retain)
    packets[#packets+1] = {topic=topic, data=encoded[tonumber(payload)], qos=qos, retain=retain}
    return #packets
end}
local function event(name, value) resume(sender_task, {"MQTT_EVENT",name,value}) end
package.loaded.board = {is_epm=true, profile={ports={}, write_enable_key="write_through_en"}}
package.loaded.pt_index = {}
package.loaded.config = {get=function() return 0 end, set=function() error("trace persisted") end}
local core = require "core"
local cfg = require "cfg"
local trace = require "modbus_trace"
local sender = require "sender"
resume(sender_task)
event("CONNECT_OK", client)
assert(trace.get("modbus_trace_enable") == 0 and not trace.start("slave"))
cfg.on_set("4142", {modbus_trace_enable=1, modbus_trace_minutes=61})
assert(trace.get("modbus_trace_enable") == 0 and #encoded[1].d["4142"].r.fail == 2)
cfg.on_set("4142", {modbus_trace_enable="1", modbus_trace_minutes="1", modbus_trace_port="both"})
cfg.on_call("4142", {ts={"modbus_trace_enable","modbus_trace_port"}})
assert(encoded[4].d["4142"].modbus_trace_enable.v == "1" and timers[60000])

local tx = core.encode_request{dev_id=1,fc=3,addr=10,qty=1}
local rx = core.encode_response{dev_id=1,fc=3,data={42}}
local bad = rx:sub(1,-2) .. string.char(rx:byte(-1) ~ 1)
local replies = {rx, bad, false, core.encode_exception(1,3,2),
    core.encode_response{dev_id=2,fc=3,data={42}}}
local blocks = {}
for i=1,5 do blocks[i] = {dev=1,fc=3,start=10,qty=1} end
package.loaded.runtime_v2 = {
    ready=true, poll_blocks=function() return blocks end, on_poll=noop,
    point_ids=function() return {} end, up_devs=function() return {1} end,
    read=function() return {42} end,
}
package.loaded.uart_lock = {lock=function() return true end, unlock=noop, has_waiter=noop}
local sent
package.loaded.hardware = {
    u1_send=function(data) assert(data == tx) return true end,
    u1_wait_response=function() tick = tick+40 return table.remove(replies,1) or nil end,
    u2_wait_response=function() return coroutine.yield("read") end,
    u2_send=function(data) sent=data return true end,
}
require "master"
require "slave"
local master, slave = tasks[1], tasks[2]
assert(resume(master) == 3000)
for i=1,5 do assert(resume(master) == 20) end
assert(resume(master) == 5000)
event("PUBLISH_REQ")
assert(#packets == 1 and packets[1].topic == "/d2/4142")
for i=1,4 do event("PUBLISH_OK", i) end
local first = packets[5].data
assert(packets[5].topic == "/d4/4142" and packets[5].qos == 0 and packets[5].retain == 0)
assert(first.round == 1 and first.parts == 2 and first.total == 5 and first.fail == 4)
assert(first.frames[1].tx == tx:toHex() and first.frames[1].ms == 40)
assert(first.frames[2].status == "crc_error" and first.frames[2].rx == bad:toHex())
assert(first.frames[3].status == "timeout" and first.frames[3].rx == "")
assert(first.frames[4].exception == 2 and packets[6].data.frames[1].status == "addr_error")

assert(resume(slave) == 3000 and resume(slave) == "read")
assert(resume(slave, tx) == "read" and sent == rx)
resume(slave, bad)
resume(slave, core.encode_request{dev_id=2,fc=3,addr=10,qty=1})
timers[1000]()
event("PUBLISH_REQ")
local u2 = packets[7].data
assert(u2.port == "u2" and u2.frames[1].rx == tx:toHex() and u2.frames[1].tx == rx:toHex())
assert(u2.frames[2].status == "crc_error" and u2.frames[3].status == "ignored")
assert(u2.ignored == 1 and u2.fail == 1)

trace.configure{modbus_trace_port="u1"}
assert(not trace.start("slave"))
local write = core.encode_request{dev_id=1,fc=6,addr=10,value=42}
trace.master(trace.start("write"), true, write, write, core.decode_response(write,6))
timers[1000]()
event("PUBLISH_REQ")
assert(packets[8].data.kind == "write" and packets[8].data.frames[1].qty == 1)
trace.begin_round(2)
for i=1,50 do trace.master(trace.start("poll"), true, tx, nil) end
trace.end_round()
assert(encoded[#encoded].dropped == 2)
assert(not sender.publish_trace("x",string.rep("x",16385)))
event("DISCONNECTED")
assert(not trace.start("write"))
event("CONNECT_OK", client)
event("PUBLISH_REQ")
assert(#packets == 8)
timers[60000]()
assert(trace.get("modbus_trace_enable") == 0 and not timers[1000])
assert(encoded[#encoded].d["4142"].modbus_trace_enable.v == "0")
-- 处理时间跨过 1 秒汇总边界时，保留请求开始时刻。
cfg.on_set("4142", {modbus_trace_enable=1, modbus_trace_port="u2"})
trace.begin_round(3)
assert(not trace.start("poll"))
local pending = trace.start("slave")
timers[1000]()
tick = tick + 1200
trace.slave(pending, tx, rx)
timers[1000]()
assert(encoded[#encoded].frames[1].ms == 1200)
pending = trace.start("slave")
cfg.on_set("4142", {modbus_trace_enable=0})
assert(not timers[1000] and not timers[60000] and not trace.start("slave"))
local count = #encoded
trace.slave(pending, tx, rx)
trace.end_round()
assert(#encoded == count)
-- 保留未结束的残帧并限制异常输入长度。
trace.configure{modbus_trace_enable=1, modbus_trace_port="both"}
trace.begin_round(4)
trace.master(trace.start("poll"), true, tx, string.rep("x",257), nil, nil, true)
trace.end_round()
local partial = encoded[#encoded].frames[1]
assert(partial.status == "frame_timeout" and partial.truncated and #partial.rx == 512)
print("PASS modbus trace")
