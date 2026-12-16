local c = dofile("modbus/core.lua")
local function check(decode, body)
    -- Recompute CRC so the decoder must actually check the length.
    assert(decode(c.adu_add_crc(body)))
    assert(not decode(c.adu_add_crc(body .. "x")))
    assert(not decode(c.adu_add_crc(body:sub(1, -2))))
end

for fc = 1, 6 do
    local body = string.char(1, fc, 0, 1, 0, fc == 5 and 0 or 1)
    check(c.decode_request, body)
    if fc >= 5 then
        check(c.decode_response, body)
    else
        local n = fc <= 2 and 1 or 2
        check(c.decode_response, string.char(1, fc, n) .. string.rep("a", n))
        check(c.decode_response, string.char(1, fc, 250) .. string.rep("a", 250))
        assert(not c.decode_response(c.adu_add_crc(string.char(1, fc, 0))))
        assert(not c.decode_response(c.adu_add_crc(string.char(1, fc, 252) .. string.rep("a", 252))))
        if fc >= 3 then
            assert(not c.decode_response(c.adu_add_crc(string.char(1, fc, 1, 42))))
        end
    end
end
for _, fc in ipairs({15, 16}) do
    local header = string.char(1, fc, 0, 1, 0, 1)
    local n = fc == 15 and 1 or 2
    check(c.decode_request, header .. string.char(n) .. string.rep("a", n))
    check(c.decode_response, header)
end
local exception = string.char(1, 0x83, 2)
check(c.decode_response, exception)
check(c.decode_exception, exception)
