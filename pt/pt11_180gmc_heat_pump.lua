-- 11 号 EPM，大连 FS-L-R-180GMC。下行地址均为现场报文中的 PDU 地址。
-- 上行沿用 2 号表四区布局，温度为单字整数℃，第二字为只读零。
local function reg(addr, typ, rw)
    return { dev = 1, fc = 3, addr = addr, type = typ or "u16", rw = rw or "r" }
end

local function view(fc, addr, typ, dir)
    return { reg_type = fc, addr = addr, type = typ, dir = dir or "r" }
end

local function temperatures(fc, addr, dir)
    local pad = view(fc, addr + 1, "u16")
    pad.conv = { k = 0 }
    return { view(fc, addr, "i16", dir), pad }
end

local function sensor(id, addr, offset)
    local dl = reg(addr, "i16")
    dl.read_conv = { divisor = 10, preserve_min = -9999, preserve_max = -9999 }
    return { id = id, downlink = dl, views = temperatures(4, offset) }
end

return {
    meta = {
        protocol_version = "EPM_180gmc_heat_pump_1.0.0",
        slave_dev = { 1 }, up_dev_id = 1,
        up_base = { ["do"] = 3200, di = 3200, ai = 0, ao = 1600 },
        port_override = {
            u1 = { baudrate = 19200, databits = 8, stopbits = 1, parity = "N" },
        },
        -- 12.25 HP7 现场验证过的三段，模块 2~7 的详细参数不轮询。
        poll_ranges = {
            { dev = 1, fc = 3, start = 5002, qty = 13 },
            { dev = 1, fc = 3, start = 5015, qty = 17 },
            { dev = 1, fc = 3, start = 5032, qty = 15 },
        },
    },
    points = {
        { id = "cool_raw", internal = true, downlink = reg(5002, "i16", "rw") },
        { id = "heat_raw", internal = true, downlink = reg(5004, "i16", "rw") },
        { id = "power_raw", internal = true, downlink = reg(5013, "u16", "rw") },
        { id = "mode_raw", internal = true, downlink = reg(5014, "u16", "rw") },
        { id = "state_raw", internal = true, downlink = reg(5015) },
        { id = "output1", internal = true, downlink = reg(5043) },
        { id = "output2", internal = true, downlink = reg(5044) },

        { id = "unit_state", from = "state_raw", strategy = "gmc",
          args = { kind = "state", output = "output1" }, views = { view(4, 0, "u16") } },
        { id = "cool_set_temp", from = "cool_raw", strategy = "gmc",
          args = { kind = "setpoint" }, views = temperatures(3, 0, "rw") },
        { id = "heat_set_temp", from = "heat_raw", strategy = "gmc",
          args = { kind = "setpoint" }, views = temperatures(3, 2, "rw") },
        sensor("ambient_temp", 5007, 1),
        sensor("outlet_temp", 5032, 3),
        sensor("return_temp", 5006, 5),
        { id = "run_mode", from = "mode_raw", strategy = "gmc",
          args = { kind = "mode" }, views = { view(3, 4, "u16", "rw") } },
        { id = "defrost_comp_count", constant = 0, views = { view(4, 7, "u16") } },
        { id = "water_flow_switch", from = "output2", strategy = "gmc",
          args = { kind = "flow" }, views = { view(2, 0, "bool") } },
        { id = "total_run_time", constant = 0, views = { view(4, 8, "u16") } },
        { id = "comm_fault", constant = 0, views = { view(2, 1, "bool") } },

        -- 上行置位触发，清零无动作。写单寄存器由 write_485 选择 FC06。
        { id = "power_on_cmd", from = "power_raw", trigger_value = 1,
          views = { view(1, 0, "bool", "w") } },
        { id = "power_off_cmd", from = "power_raw", trigger_value = 0,
          views = { view(1, 1, "bool", "w") } },
        { id = "reset_cmd", trigger_value = 1,
          downlink = { dev = 1, fc = 5, addr = 430, type = "bool", rw = "w" },
          views = { view(1, 2, "bool", "w") } },
        { id = "module_setting", downlink = reg(5031), views = { view(3, 5, "u16") } },
    },
}
