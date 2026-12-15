--[[
@module  pt4_heat_meter
@summary 4 号点表（新格式）：超声波热表，FC03，REAL4/LONG 原值透传
@version 1.0
@date    2026.12.11

下行：从站 1，FC03 只读，寄存器 0x01~0x24（36 个），单块轮询
上行：up_base=4800（+ (meter_index-1)*100），6 个视图，全部原值透传
  +0  累计热量  heat_net   (u32)
  +2  瞬时热量  heat_flow  (f32)
  +4  累计流量  flow_net   (u32)
  +6  瞬时流量  flow       (f32)
  +8  回水温度  temp_return(f32)
  +10 供水温度  temp_supply(f32)

说明：视图 type 与下行 type 相同、无 conv，读路径走 raw 原值透传，
      保证 f32 低字逐字节与旧固件一致（不做浮点往返）。
]]
return {
    meta = {
        protocol_version = "EPM_heat_meter_2.0.0",
        slave_dev        = { 1 },
        up_dev_id        = 1,                 -- MQTT 报文 d 的 key（与下行从机地址解耦）
        up_base          = 4800,
        port_override    = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
        },
    },

    points = {
        -- ===== 瞬时量（REAL4，2 寄存器）=====
        { id = "flow",
          downlink = { dev = 1, fc = 3, addr = 0x01, type = "f32", rw = "r" },
          views = { { reg_type = 3, addr = 6, type = "f32", dir = "r" } } },   -- 瞬时流量

        { id = "heat_flow",
          downlink = { dev = 1, fc = 3, addr = 0x03, type = "f32", rw = "r" },
          views = { { reg_type = 3, addr = 2, type = "f32", dir = "r" } } },   -- 瞬时热量

        { id = "velocity",
          downlink = { dev = 1, fc = 3, addr = 0x05, type = "f32", rw = "r" } }, -- 流速（仅采集）

        { id = "sound_speed",
          downlink = { dev = 1, fc = 3, addr = 0x07, type = "f32", rw = "r" } }, -- 声速（仅采集）

        -- ===== 累积量：整数 + 小数分开采集 =====
        { id = "flow_pos",
          downlink = { dev = 1, fc = 3, addr = 0x09, type = "u32", rw = "r" } },
        { id = "flow_pos_frac",
          downlink = { dev = 1, fc = 3, addr = 0x0B, type = "f32", rw = "r" } },
        { id = "flow_neg",
          downlink = { dev = 1, fc = 3, addr = 0x0D, type = "u32", rw = "r" } },
        { id = "flow_neg_frac",
          downlink = { dev = 1, fc = 3, addr = 0x0F, type = "f32", rw = "r" } },

        { id = "heat_pos",
          downlink = { dev = 1, fc = 3, addr = 0x11, type = "u32", rw = "r" } },
        { id = "heat_pos_frac",
          downlink = { dev = 1, fc = 3, addr = 0x13, type = "f32", rw = "r" } },
        { id = "heat_neg",
          downlink = { dev = 1, fc = 3, addr = 0x15, type = "u32", rw = "r" } },
        { id = "heat_neg_frac",
          downlink = { dev = 1, fc = 3, addr = 0x17, type = "f32", rw = "r" } },

        { id = "flow_net",
          downlink = { dev = 1, fc = 3, addr = 0x19, type = "u32", rw = "r" },
          views = { { reg_type = 3, addr = 4, type = "u32", dir = "r" } } },   -- 累计流量

        { id = "flow_net_frac",
          downlink = { dev = 1, fc = 3, addr = 0x1B, type = "f32", rw = "r" } },

        { id = "heat_net",
          downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", rw = "r" },
          views = { { reg_type = 3, addr = 0, type = "u32", dir = "r" } } },   -- 累计热量

        { id = "heat_net_frac",
          downlink = { dev = 1, fc = 3, addr = 0x1F, type = "f32", rw = "r" } },

        -- ===== 温度（REAL4，2 寄存器）=====
        { id = "temp_supply",
          downlink = { dev = 1, fc = 3, addr = 0x21, type = "f32", rw = "r" },
          views = { { reg_type = 3, addr = 10, type = "f32", dir = "r" } } },  -- 供水温度

        { id = "temp_return",
          downlink = { dev = 1, fc = 3, addr = 0x23, type = "f32", rw = "r" },
          views = { { reg_type = 3, addr = 8, type = "f32", dir = "r" } } },   -- 回水温度
    },
}
