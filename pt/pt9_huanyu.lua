--[[
@module  pt9_huanyu
@summary 9 号点表（新格式）：环宇电气数显表（三相多功能电表），FC03 只读，PT/CT 动态变比
@version 1.2
@date    2026.12.28

接口来源：
  * 下行寄存器表：厂家《环宇电气数显表通讯规约 V1.2》附录一「表4.2 功能码 03H 所映射的数据区」
  * 上行映射：_extra/20261123 设备点位表「12-电能表」每台 4 点
    46401 正向有功电能 / 46403 反向有功电能 / 46405 正向有功功率 / 46407 反向有功功率

U1 每轮 FC03 一块：0x00 起连续 43 字。电能高字在前。
  现场 10.451 秒内电能增加 6 个计数，约 20.67 kW，与功率 20.85 kW 相符。
  总、正、反电能直接 ×0.01 kWh，保留厂家方向定义，原始计数供 MQTT 核对。
  仅功率按符号拆分并乘 PT × CT × 0.001，变比异常仅影响依赖它的点。
U2 从 6400 起，每台步进 100，保留四个 f32 只读视图。总电能仅通过 MQTT 上报。
]]
return {
    meta = {
        protocol_version = "EPM_huanyu_1.2.0",
        slave_dev        = { 1 },
        up_dev_id        = 1,                 -- MQTT 报文 d 的 key（与下行从机地址解耦）
        up_base          = 6400,              -- 上位机规划区起始（PDU，对应 46401）
        up_slave_addr    = 1,                 -- 兜底上行从站地址（site_cfg 优先）
        stride           = 100,               -- 同类设备每台步进
        -- 电表只支持 9600/8N1：选本点表时覆盖 u1 串口参数（不落盘）
        port_override    = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
        },
    },

    points = {
        -- ===== 派生源：合相有功功率 0x07（i16，单位 W，正=用电 / 负=倒送）=====
        { id = "p",
          downlink = { dev = 1, fc = 3, addr = 0x07, type = "i16", rw = "r" } },

        -- ===== 电能原值（u32，2 寄存器，高字在前，0.01kWh）=====
        { id = "energy_total_raw", label = "总电能原值 (0x1D, 0.01 kWh)",
          downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", order = "ABCD", rw = "r" } },
        { id = "energy_forward_raw", label = "正向电能原值 (0x1F, 0.01 kWh)",
          downlink = { dev = 1, fc = 3, addr = 0x1F, type = "u32", order = "ABCD", rw = "r" } },
        { id = "energy_reverse_raw", label = "反向电能原值 (0x21, 0.01 kWh)",
          downlink = { dev = 1, fc = 3, addr = 0x21, type = "u32", order = "ABCD", rw = "r" } },

        -- ===== 变比 0x29 / 0x2A（u16，地址连续会自动合并成一块）=====
        { id = "pt_ratio",
          downlink = { dev = 1, fc = 3, addr = 0x29, type = "u16", rw = "r" } },
        { id = "ct_ratio",
          downlink = { dev = 1, fc = 3, addr = 0x2A, type = "u16", rw = "r" } },

        { id = "energy_total_active", label = "总有功电能 (kWh)",
          from = "energy_total_raw", strategy = "scale", args = { k = 0.01 },
          views = {} },

        -- ===== 上位机映射 4 点（单位换算已在策略内完成，视图只做透传）=====
        { id = "energy_forward_active",
          from = "energy_forward_raw", strategy = "scale", args = { k = 0.01 },
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "r" } } },   -- 正向有功电能 kWh

        { id = "energy_reverse_active",
          from = "energy_reverse_raw", strategy = "scale", args = { k = 0.01 },
          views = { { reg_type = 3, addr = 2, type = "f32", dir = "r" } } },   -- 反向有功电能 kWh

        { id = "p_forward",
          from = "p", strategy = "signed_ptct",
          args = { mode = "pos", max = 32767, pt = "pt_ratio", ct = "ct_ratio", k = 0.001 },
          views = { { reg_type = 3, addr = 4, type = "f32", dir = "r" } } },   -- 正向有功功率 kW

        { id = "p_reverse",
          from = "p", strategy = "signed_ptct",
          args = { mode = "neg", max = 32767, pt = "pt_ratio", ct = "ct_ratio", k = 0.001 },
          views = { { reg_type = 3, addr = 6, type = "f32", dir = "r" } } },   -- 反向有功功率 kW
        -- 以下仅供 MQTT 诊断，不占用 U2 地址。

        { id = "voltage_a", label = "A 相电压 (0x00)", mqtt_unit = "V", mqtt_conv = { k = 0.1, ratio = "pt_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x00, type = "u16", rw = "r" } },
        { id = "voltage_b", label = "B 相电压 (0x01)", mqtt_unit = "V", mqtt_conv = { k = 0.1, ratio = "pt_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x01, type = "u16", rw = "r" } },
        { id = "voltage_c", label = "C 相电压 (0x02)", mqtt_unit = "V", mqtt_conv = { k = 0.1, ratio = "pt_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x02, type = "u16", rw = "r" } },

        { id = "current_a", label = "A 相电流 (0x03)", mqtt_unit = "A", mqtt_conv = { k = 0.001, ratio = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x03, type = "u16", rw = "r" } },
        { id = "current_b", label = "B 相电流 (0x04)", mqtt_unit = "A", mqtt_conv = { k = 0.001, ratio = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x04, type = "u16", rw = "r" } },
        { id = "current_c", label = "C 相电流 (0x05)", mqtt_unit = "A", mqtt_conv = { k = 0.001, ratio = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x05, type = "u16", rw = "r" } },
        { id = "current_n", label = "零线电流 (0x06)", mqtt_unit = "A", mqtt_conv = { k = 0.001, ratio = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x06, type = "u16", rw = "r" } },

        { id = "power_active_a", label = "A 相有功功率 (0x08)", mqtt_unit = "kW", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x08, type = "i16", rw = "r" } },
        { id = "power_active_b", label = "B 相有功功率 (0x09)", mqtt_unit = "kW", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x09, type = "i16", rw = "r" } },
        { id = "power_active_c", label = "C 相有功功率 (0x0A)", mqtt_unit = "kW", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x0A, type = "i16", rw = "r" } },

        { id = "power_reactive_total", label = "合相无功功率 (0x0B)", mqtt_unit = "kvar", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x0B, type = "i16", rw = "r" } },
        { id = "power_reactive_a", label = "A 相无功功率 (0x0C)", mqtt_unit = "kvar", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x0C, type = "i16", rw = "r" } },
        { id = "power_reactive_b", label = "B 相无功功率 (0x0D)", mqtt_unit = "kvar", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x0D, type = "i16", rw = "r" } },
        { id = "power_reactive_c", label = "C 相无功功率 (0x0E)", mqtt_unit = "kvar", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x0E, type = "i16", rw = "r" } },

        { id = "power_apparent_total", label = "合相视在功率 (0x0F)", mqtt_unit = "kVA", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x0F, type = "u16", rw = "r" } },
        { id = "power_apparent_a", label = "A 相视在功率 (0x10)", mqtt_unit = "kVA", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x10, type = "u16", rw = "r" } },
        { id = "power_apparent_b", label = "B 相视在功率 (0x11)", mqtt_unit = "kVA", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x11, type = "u16", rw = "r" } },
        { id = "power_apparent_c", label = "C 相视在功率 (0x12)", mqtt_unit = "kVA", mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" },
          downlink = { dev = 1, fc = 3, addr = 0x12, type = "u16", rw = "r" } },

        { id = "pf_total", label = "合相功率因数 (0x13)", mqtt_conv = { k = 0.001 },
          downlink = { dev = 1, fc = 3, addr = 0x13, type = "i16", rw = "r" } },
        { id = "pf_a", label = "A 相功率因数 (0x14)", mqtt_conv = { k = 0.001 },
          downlink = { dev = 1, fc = 3, addr = 0x14, type = "i16", rw = "r" } },
        { id = "pf_b", label = "B 相功率因数 (0x15)", mqtt_conv = { k = 0.001 },
          downlink = { dev = 1, fc = 3, addr = 0x15, type = "i16", rw = "r" } },
        { id = "pf_c", label = "C 相功率因数 (0x16)", mqtt_conv = { k = 0.001 },
          downlink = { dev = 1, fc = 3, addr = 0x16, type = "i16", rw = "r" } },

        { id = "frequency_a", label = "A 相频率 (0x1A)", mqtt_unit = "Hz", mqtt_conv = { k = 0.01 },
          downlink = { dev = 1, fc = 3, addr = 0x1A, type = "u16", rw = "r" } },
        { id = "frequency_b", label = "B 相频率 (0x1B)", mqtt_unit = "Hz", mqtt_conv = { k = 0.01 },
          downlink = { dev = 1, fc = 3, addr = 0x1B, type = "u16", rw = "r" } },
        { id = "frequency_c", label = "C 相频率 (0x1C)", mqtt_unit = "Hz", mqtt_conv = { k = 0.01 },
          downlink = { dev = 1, fc = 3, addr = 0x1C, type = "u16", rw = "r" } },

        -- 两表实测线电压为 0.1 V/计数（PT=1 时 3886 → 388.6 V），保留原始值。
        { id = "voltage_ab_raw", label = "AB 线电压原值 (0x17)",
          downlink = { dev = 1, fc = 3, addr = 0x17, type = "u16", rw = "r" } },
        { id = "voltage_ab", label = "AB 线电压推算 (0x17)", mqtt_unit = "V", mqtt_conv = { k = 0.1, ratio = "pt_ratio" },
          from = "voltage_ab_raw", views = {} },
        { id = "voltage_bc_raw", label = "BC 线电压原值 (0x18)",
          downlink = { dev = 1, fc = 3, addr = 0x18, type = "u16", rw = "r" } },
        { id = "voltage_bc", label = "BC 线电压推算 (0x18)", mqtt_unit = "V", mqtt_conv = { k = 0.1, ratio = "pt_ratio" },
          from = "voltage_bc_raw", views = {} },
        { id = "voltage_ca_raw", label = "CA 线电压原值 (0x19)",
          downlink = { dev = 1, fc = 3, addr = 0x19, type = "u16", rw = "r" } },
        { id = "voltage_ca", label = "CA 线电压推算 (0x19)", mqtt_unit = "V", mqtt_conv = { k = 0.1, ratio = "pt_ratio" },
          from = "voltage_ca_raw", views = {} },

        -- 无功电能倍率未单列，暂按 0.01 推算，同时保留原始计数。
        { id = "reactive_total_raw", label = "总无功电能原值 (0x23)",
          downlink = { dev = 1, fc = 3, addr = 0x23, type = "u32", order = "ABCD", rw = "r" } },
        { id = "reactive_total", label = "总无功电能推算 (0x23)", mqtt_unit = "kvarh", mqtt_conv = { k = 0.01 },
          from = "reactive_total_raw", views = {} },
        { id = "reactive_forward_raw", label = "正向无功电能原值 (0x25)",
          downlink = { dev = 1, fc = 3, addr = 0x25, type = "u32", order = "ABCD", rw = "r" } },
        { id = "reactive_forward", label = "正向无功电能推算 (0x25)", mqtt_unit = "kvarh", mqtt_conv = { k = 0.01 },
          from = "reactive_forward_raw", views = {} },
        { id = "reactive_reverse_raw", label = "反向无功电能原值 (0x27)",
          downlink = { dev = 1, fc = 3, addr = 0x27, type = "u32", order = "ABCD", rw = "r" } },
        { id = "reactive_reverse", label = "反向无功电能推算 (0x27)", mqtt_unit = "kvarh", mqtt_conv = { k = 0.01 },
          from = "reactive_reverse_raw", views = {} },
    },
}
