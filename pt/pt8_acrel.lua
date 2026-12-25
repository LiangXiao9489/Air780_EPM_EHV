-- 8 号点表：安科瑞 DTSD1352/KC，按现场从站 59 的 U1 抓包验证。
-- 0x0000 为总有功电能，沿用项目正向电量标签。0x000A 为时钟。
-- U2 仅映射 46401，电量按原有业务约定乘 PT、CT。现场两者均为 1。
return {
    meta = {
        protocol_name    = "安科瑞 DTSD1352/KC",
        protocol_version = "EPM_acrel_2.1.0",
        slave_dev        = { 59 },
        separate_reads   = true,  -- 保持现场验证的十条 FC03 请求，不合并连续地址
        up_dev_id        = 1,                 -- MQTT 报文 d 的 key（与下行从机地址解耦）
        up_base          = 6400,              -- 上位机规划区起始（PDU，对应 46401）
        up_slave_addr    = 1,                 -- 兜底上行从站地址（site_cfg 优先）
        stride           = 100,               -- 同类设备每台步进
        -- 现场使用 9600/8N1：选本点表时覆盖 u1 串口参数（不落盘）
        port_override    = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
        },
    },

    points = {
        -- ===== 内部采集：总有功电能 0x0000（u32，高字在前，0.01kWh）=====
        { id = "energy_forward_raw", mqtt_unit = "kWh", mqtt_conv = { k = 0.01 },
          downlink = { dev = 59, fc = 3, addr = 0x0000, type = "u32", order = "ABCD", rw = "r" } },

        -- ===== 内部采集：变比 0x0037 / 0x0038（u16，分别读取）=====
        { id = "pt_ratio",
          downlink = { dev = 59, fc = 3, addr = 0x0037, type = "u16", rw = "r" } },
        { id = "ct_ratio",
          downlink = { dev = 59, fc = 3, addr = 0x0038, type = "u16", rw = "r" } },

        -- ===== 唯一上行点：正向有功电能 → 保持寄存器 6400（规约 46401）=====
        { id = "energy_forward_active", mqtt_unit = "kWh", mqtt_conv = { k = 0.01 },
          from = "energy_forward_raw", strategy = "scale_ptct",
          args = { pt = "pt_ratio", ct = "ct_ratio" },
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "r", conv = { k = 0.01 } } } },

        -- 以下仅 MQTT，按现场验证的单位换算，功率保留符号。
        { id = "power_active_total", mqtt_unit = "kW", label = "总有功功率", mqtt_conv = { k = 0.001 },
          downlink = { dev = 59, fc = 3, addr = 0x006B, type = "i32", order = "ABCD", rw = "r" } },
        { id = "voltage_a", mqtt_unit = "V", label = "A 相电压", mqtt_conv = { k = 0.1 },
          downlink = { dev = 59, fc = 3, addr = 0x002E, type = "u16", rw = "r" } },
        { id = "current_a", mqtt_unit = "A", label = "A 相电流", mqtt_conv = { k = 0.01 },
          downlink = { dev = 59, fc = 3, addr = 0x0031, type = "u16", rw = "r" } },
        { id = "power_active_a", mqtt_unit = "kW", label = "A 相有功功率", mqtt_conv = { k = 0.001 },
          downlink = { dev = 59, fc = 3, addr = 0x0065, type = "i32", order = "ABCD", rw = "r" } },
        { id = "power_active_b", mqtt_unit = "kW", label = "B 相有功功率", mqtt_conv = { k = 0.001 },
          downlink = { dev = 59, fc = 3, addr = 0x0067, type = "i32", order = "ABCD", rw = "r" } },
        { id = "power_active_c", mqtt_unit = "kW", label = "C 相有功功率", mqtt_conv = { k = 0.001 },
          downlink = { dev = 59, fc = 3, addr = 0x0069, type = "i32", order = "ABCD", rw = "r" } },
        { id = "frequency", mqtt_unit = "Hz", label = "电网频率", mqtt_conv = { k = 0.01 },
          downlink = { dev = 59, fc = 3, addr = 0x0081, type = "i16", rw = "r" } },
    },
}
