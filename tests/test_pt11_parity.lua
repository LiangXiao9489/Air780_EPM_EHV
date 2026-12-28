-- lua tests/test_pt11_parity.lua
package.path = "./data/?.lua;./pt/?.lua;./codec/?.lua;./strategies/?.lua;./modbus/?.lua;" .. package.path
log = { info = function() end, warn = function() end, error = error }

local rt = require "runtime_v2"
local core = require "core"
local pt = assert(require("pt_index").load(11))
local function bytes(hex)
    return (hex:gsub("%s", ""):gsub("..", function(s) return string.char(tonumber(s,16)) end))
end
local sent = {}
local function writer(p, words)
    local d = p.downlink
    assert(#words == 1 and d.dev == 1)
    sent[#sent+1] = assert(core.encode_request({
        dev_id = d.dev, fc = d.type == "bool" and 5 or 6, addr = d.addr, value = words[1],
    }))
    return true
end
local function read(fc, addr, expected, dev)
    local values = assert(rt.read(dev or 1, fc, addr, #expected))
    assert(#values == #expected)
    for i, v in ipairs(expected) do
        assert(values[i] == v, ("FC%d addr=%d expected=%d got=%s"):format(fc, addr+i-1, v, tostring(values[i])))
    end
end
local function write(fc, addr, v, hex)
    local n = #sent
    assert(rt.write(1, fc, addr, {v}))
    if hex then
        assert(#sent == n+1 and sent[n+1] == bytes(hex), hex)
    else
        assert(#sent == n)
    end
end
local function reject(fc, addr, values, code)
    local n = #sent
    local ok, err = rt.write(1, fc, addr, values)
    assert(not ok and err == code and #sent == n)
end

assert(pt.meta.port_override.u1.baudrate == 19200)
assert(rt.init(pt, { meter_index = 1, up_slave_addr = 1, writer = writer }))
assert(#rt.point_ids() == 15 and #rt.model.views == 20)
read(4, 7, {0,0})
read(2, 3201, {0})

-- HP7 12.25 11:25:47~49，原始收发帧（含 CRC）。
local requests = {"0103138A000DA161", "01031397001130AE", "010313A8000F80AA"}
local responses = {
    "01 03 1A 00 78 00 14 01 C2 00 14 01 48 D8 F1 00 64 00 7D 00 3C 00 05 00 32 00 00 00 01 06 34",
    "01 03 22 00 07 00 08 00 08 00 08 00 08 00 08 00 08 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 07 C9 79",
    "01 03 1E 01 46 FF BA FF F0 FF BB 00 33 FF B6 FF AF FF AF 00 36 00 02 00 00 09 00 00 20 00 00 00 00 58 24",
}
local function replay()
    local blocks = rt.poll_blocks()
    assert(#blocks == 3)
    for i,b in ipairs(blocks) do
        assert(core.encode_request({dev_id=b.dev, fc=b.fc, addr=b.start, qty=b.qty}) == bytes(requests[i]))
        local resp = assert(core.decode_response(bytes(responses[i]), b.fc))
        assert(#resp.values == b.qty)
        assert(rt.on_poll(b, resp.values, 0))
    end
end
replay()
read(4, 0, {0x201,0xD8F1,0,33,0,33,0,0,0})
read(3, 1600, {12,0,45,0,1,7})
read(2, 3200, {1,0})
assert(rt.get("ambient_temp") == -9999)
assert(not rt.read(1, 1, 3200, 1))

local function sample(id, v) assert(rt.store.write_down(id, {v}, 0)) end
sample("output1", 0x0100)
for i, word in ipairs({0,4,512,1,1,1,1,1,0,4,0}) do
    sample("state_raw", i-1)
    read(4, 0, {word})
end
sample("output2", 0x40)
read(2, 3200, {0})
sample("outlet_temp", -75)
sample("ambient_temp", -74)
sample("return_temp", 324)
read(4, 1, {0xFFF9,0,0xFFF8,0,32,0})
sample("cool_raw", 128)
read(3, 1600, {13,0})
write(3, 1600, 12, "0106138A0078AC86")
write(3, 1602, 44, "0106138C01B84D47")
write(3, 1604, 2, "0106139600006D62")
read(3, 1600, {12,0,44,0,2,7})
write(3, 1604, 1, "010613960001ACA2")
reject(3, 1604, {0}, 3)
reject(3, 1604, {3}, 3)
reject(3, 1605, {1}, 2)
reject(3, 1600, {3277}, 3)
reject(3, 1600, {12,0}, 2)
reject(1, 3200, {1,1,0}, 3)
write(1, 3200, 1, "0106139500015CA2")
assert(rt.get("power_on_cmd") == 0 and rt.get("power_off_cmd") == 0)
assert(rt.get("power_raw") == 1)
write(1, 3201, 1, "0106139500009D62")
assert(rt.get("power_raw") == 0)
write(1, 3202, 1, "010501AEFF00EC27")
for a=3200,3202 do write(1, a, 0) end
local n = #sent
assert(rt.write(1, 1, 3200, {0,1,0}))
assert(#sent == n+1 and sent[n+1] == bytes("0106139500009D62"))
assert(rt.mqtt_set(1, "heat_set_temp", 45))
assert(sent[#sent] == bytes("0106138C01C2CCA4"))
assert(rt.mqtt_set(1, "run_mode", 2))
assert(sent[#sent] == bytes("0106139600006D62"))
assert(not rt.mqtt_set(1, "mode_raw", 1))
assert(not rt.mqtt_set(1, "comm_fault", 1))
assert(not rt.mqtt_set(1, "module_setting", 1))
assert(not rt.mqtt_set(1, "power_on_cmd", 2))
rt.set_writer(function() return nil, 11 end)
reject(3, 1604, {1}, 11)
read(3, 1604, {2})
assert(not rt.on_poll(rt.poll_blocks()[3], nil, 11))
local state, alarm_err = rt.read(1, 4, 0, 1)
assert(not state and alarm_err == 11)
replay()
assert(not rt.on_poll(rt.poll_blocks()[2], nil, 11))
read(4, 7, {0,0})
read(2, 3201, {0})
local v, err = rt.read(1, 4, 0, 1)
assert(not v and err == 11)
assert(rt.init(pt, {meter_index=7, up_slave_addr=12}))
replay()
read(3, 2200, {12,0,45,0,1,7}, 12)
read(4, 600, {0x201}, 12)
read(2, 3800, {1,0}, 12)
-- 显式分块配置错误必须在启动阶段发现。
local ranges = pt.meta.poll_ranges
ranges[3].qty = 12
assert(not rt.init(pt, {}))
ranges[3].qty = 15
ranges[4] = ranges[3]
assert(not rt.init(pt, {}))
ranges[4] = nil
print("PASS pt11 180GMC")
