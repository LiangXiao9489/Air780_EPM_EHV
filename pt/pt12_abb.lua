-- ABB（具体型号待确认）。9600 8N1 为占位值，现场可用 /s2 修改。
-- 现场 FC03 逻辑 400106 → PDU 0x0069，0x4E20 / 400 = 50 Hz。
-- 暂按正向 u16 解释。未取得给定协议，不注册 freq_sp。
return {
    meta = {
        kind = "vfd",
        protocol_name = "ABB（仅反馈）",
        protocol_version = "ABB_1.0.0",
        port_override = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
        },
    },
    points = {
        { id = "freq_fb", label = "运行频率 0.01Hz", hz_per_count = 0.0025,
          downlink = { dev = 1, fc = 3, addr = 0x0069, type = "u16", rw = "r" } },
    },
}
