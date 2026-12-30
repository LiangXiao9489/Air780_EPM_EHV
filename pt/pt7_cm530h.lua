-- 日业 CM530H。保留原 EHV 的给定回读，通信给定需 F0-06=7。
-- hz_per_count 为 U1 每个原始计数代表的 Hz，MQTT 统一为 0.01 Hz。
return {
    meta = {
        kind = "vfd",
        protocol_name = "日业 CM530H",
        protocol_version = "CM530H_2.0.0",
        port_override = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 2, parity = "N" },
        },
    },
    points = {
        { id = "freq_fb", label = "运行频率 0.01Hz", hz_per_count = 0.01,
          downlink = { dev = 1, fc = 3, addr = 0x1002, type = "u16", rw = "r" } },
        { id = "freq_sp", label = "给定频率 0.01Hz", hz_per_count = 0.01,
          downlink = { dev = 1, fc = 3, addr = 0x9000, type = "u16", rw = "rw" } },
    },
}
