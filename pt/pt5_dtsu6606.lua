--[[
@module  pt5_dtsu6606
@summary 5 号点表（新格式）：德力西 DTSU6606csp 三相四线导轨电表，FC03 全只读
@version 1.0
@date    2026.12.11

下行：从站 1，FC03，35 个点位（0x0000/0x000A/0x0014/0x0186/0x0300~0x0316/0x0404~0x0408/0x0600）
上行：up_base=6400（+ (meter_index-1)*100），4 个视图
  +0 正向有功电能 energy_forward_active  u32（×0.01 kWh，原值透传）
  +2 反向有功电能 energy_reverse_active  u32
  +4 正向有功功率 p_forward              u32（由 p 派生，[0x0000, 幅值]）
  +6 反向有功功率 p_reverse              u32

与表 3 的差异（同策略、不同视图类型）：
  表 3：pos_neg → f32，×0.08
  表 5：pos_neg → u32，无倍率
即"策略只做语义拆分，编码由视图决定"。
]]
return {
    meta = {
        protocol_version = "EPM_dtsu6606csp_2.0.0",
        slave_dev        = { 1 },
        up_dev_id        = 1,                 -- MQTT 报文 d 的 key（与下行从机地址解耦）
        up_base          = 6400,
        port_override    = {
            u1 = { baudrate = 2400, databits = 8, stopbits = 1, parity = "N" },
        },
    },

    points = {
        -- ===== 上行映射 4 个点 =====
        { id = "energy_forward_active",
          downlink = { dev = 1, fc = 3, addr = 0x000A, type = "u32", rw = "r" },
          views = { { reg_type = 3, addr = 0, type = "u32", dir = "r" } } },   -- 正向有功电能

        { id = "energy_reverse_active",
          downlink = { dev = 1, fc = 3, addr = 0x0014, type = "u32", rw = "r" },
          views = { { reg_type = 3, addr = 2, type = "u32", dir = "r" } } },   -- 反向有功电能

        { id = "p",
          downlink = { dev = 1, fc = 3, addr = 0x0309, type = "i16", rw = "r" } }, -- 总有功功率（派生源）

        { id = "p_forward", from = "p", strategy = "pos_neg", args = { mode = "pos", max = 32767 },
          views = { { reg_type = 3, addr = 4, type = "u32", dir = "r" } } },   -- 正向有功功率

        { id = "p_reverse", from = "p", strategy = "pos_neg", args = { mode = "neg", max = 32767 },
          views = { { reg_type = 3, addr = 6, type = "u32", dir = "r" } } },   -- 反向有功功率

        -- ===== 以下仅采集、不上行 =====
        -- 电能类
        { id = "energy_combine_active",
          downlink = { dev = 1, fc = 3, addr = 0x0000, type = "u32", rw = "r" } },
        { id = "energy_reactive",
          downlink = { dev = 1, fc = 3, addr = 0x0186, type = "u32", rw = "r" } },

        -- 电参数类：0x0300~0x0316
        { id = "ua", downlink = { dev = 1, fc = 3, addr = 0x0300, type = "u16", rw = "r" } },
        { id = "ub", downlink = { dev = 1, fc = 3, addr = 0x0301, type = "u16", rw = "r" } },
        { id = "uc", downlink = { dev = 1, fc = 3, addr = 0x0302, type = "u16", rw = "r" } },

        { id = "ia", downlink = { dev = 1, fc = 3, addr = 0x0303, type = "u16", rw = "r" } },
        { id = "ib", downlink = { dev = 1, fc = 3, addr = 0x0304, type = "u16", rw = "r" } },
        { id = "ic", downlink = { dev = 1, fc = 3, addr = 0x0305, type = "u16", rw = "r" } },

        { id = "pa", downlink = { dev = 1, fc = 3, addr = 0x0306, type = "i16", rw = "r" } },
        { id = "pb", downlink = { dev = 1, fc = 3, addr = 0x0307, type = "i16", rw = "r" } },
        { id = "pc", downlink = { dev = 1, fc = 3, addr = 0x0308, type = "i16", rw = "r" } },

        { id = "qa", downlink = { dev = 1, fc = 3, addr = 0x030A, type = "i16", rw = "r" } },
        { id = "qb", downlink = { dev = 1, fc = 3, addr = 0x030B, type = "i16", rw = "r" } },
        { id = "qc", downlink = { dev = 1, fc = 3, addr = 0x030C, type = "i16", rw = "r" } },
        { id = "q",  downlink = { dev = 1, fc = 3, addr = 0x030D, type = "i16", rw = "r" } },

        { id = "sa", downlink = { dev = 1, fc = 3, addr = 0x030E, type = "u16", rw = "r" } },
        { id = "sb", downlink = { dev = 1, fc = 3, addr = 0x030F, type = "u16", rw = "r" } },
        { id = "sc", downlink = { dev = 1, fc = 3, addr = 0x0310, type = "u16", rw = "r" } },
        { id = "s",  downlink = { dev = 1, fc = 3, addr = 0x0311, type = "u16", rw = "r" } },

        { id = "pfa", downlink = { dev = 1, fc = 3, addr = 0x0312, type = "i16", rw = "r" } },
        { id = "pfb", downlink = { dev = 1, fc = 3, addr = 0x0313, type = "i16", rw = "r" } },
        { id = "pfc", downlink = { dev = 1, fc = 3, addr = 0x0314, type = "i16", rw = "r" } },
        { id = "pf",  downlink = { dev = 1, fc = 3, addr = 0x0315, type = "i16", rw = "r" } },

        { id = "freq", downlink = { dev = 1, fc = 3, addr = 0x0316, type = "u16", rw = "r" } },

        -- 参变量类（只读）
        { id = "comm_baudrate", downlink = { dev = 1, fc = 3, addr = 0x0404, type = "u16", rw = "r" } },
        { id = "screen_time",   downlink = { dev = 1, fc = 3, addr = 0x0405, type = "u16", rw = "r" } },
        { id = "comm_addr",     downlink = { dev = 1, fc = 3, addr = 0x0406, type = "u16", rw = "r" } },
        { id = "meter_const",   downlink = { dev = 1, fc = 3, addr = 0x0407, type = "u16", rw = "r" } },
        { id = "meter_status",  downlink = { dev = 1, fc = 3, addr = 0x0408, type = "u16", rw = "r" } },

        -- 事件记录类
        { id = "max_demand", downlink = { dev = 1, fc = 3, addr = 0x0600, type = "u16", rw = "r" } },
    },
}
