-- lua tests/test_pt10_parity.lua
package.path = "./?.lua;./data/?.lua;./pt/?.lua;./codec/?.lua;./strategies/?.lua;" .. package.path
log = { info = function() end, warn = function() end, error = function() end }

local pt = assert(require("pt_index").load(10))
local rt = require "runtime_v2"
local src = require "data_src"
local u1 = pt.meta.port_override.u1
assert(u1.baudrate == 9600 and u1.databits == 8 and u1.stopbits == 1 and u1.parity == "N")

-- 模拟 FC03 应答中的寄存器字，按手册 CDAB 排列，累计量含小数。
local replies = {
    { 0,   { 0x0651, 0x3F9E, 0, 0xC020 } }, -- 流量、瞬时热量
    { 32,  { 0, 0x4284, 0, 0x4210 } },      -- 供水 66、回水 36
    { 112, { 0x2000, 0x447A } },            -- 1000.5 m³
    { 118, { 0x8000, 0x42F6 } },            -- 123.25 GJ
}
local expected = {
    heat_net = 123.25, heat_flow = -2.5, flow_net = 1000.5,
    flow = 1.2345678, temp_return = 36, temp_supply = 66,
}
local u2 = { 0x42F6, 0x8000, 0xC020, 0, 0x447A, 0x2000,
             0x3F9E, 0x0651, 0x4210, 0, 0x4284, 0 }

for index = 1, 4 do
    assert(rt.init(pt, { meter_index = index, up_slave_addr = 1, clock = os.time }))
    local blocks = rt.poll_blocks()
    assert(#blocks == #replies)
    for i, block in ipairs(blocks) do
        local addr, words = table.unpack(replies[i])
        assert(block.dev == 1 and block.fc == 3 and block.start == addr and block.qty == #words)
        assert(rt.on_poll(block, words, 0))
    end
    local points, seen = src.point_values(), {}
    assert(#points == 6)
    for _, p in ipairs(points) do
        assert(p.dev_id == 1 and p.errcode == 0 and not seen[p.tag])
        assert(math.abs(p.values[1] - expected[p.tag]) < 0.000001, p.tag)
        seen[p.tag] = true
        assert(not rt.mqtt_set(1, p.tag, 1))
    end
    local base = 4800 + (index - 1) * 100
    local words = assert(rt.read(1, 3, base, 12))
    for i, word in ipairs(u2) do assert(words[i] == word, "U2 word " .. i) end
    assert(not rt.write(1, 3, base, { 0, 0 }))
end
print("[PASS] PT10 U1 CDAB / MQTT / U2 ABCD HM-1..4")
