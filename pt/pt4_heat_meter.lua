--[[
@module  pt4_heat_meter
@summary 4 号点表（新格式）：超声波热表，FC03，只采集上位机需要的 6 个参数
@version 2.1
@date    2026.12.23

上位机只读以下 6 个参数（新规约地址 44801~44811，Real/f32，每点 2 寄存器）：
  +0  累计热量  heat_net    0x1D (u32)
  +2  瞬时热量  heat_flow   0x03 (f32)
  +4  累计流量  flow_net    0x19 (u32)
  +6  瞬时流量  flow        0x01 (f32)
  +8  回水温度  temp_return 0x23 (f32)
  +10 供水温度  temp_supply 0x21 (f32)

下行：从站 1，FC03 只读，仅轮询上述 6 个点位（共 12 个寄存器、4 个地址块）
上行：up_base=4800（+ (meter_index-1)*100），6 个视图

说明：
  * 原表中流速 / 声速 / 正反向累积量整数与小数分量 / 瞬时量小数分量等
    10 余个"仅采集、无上行视图"的点已删除，减少每轮轮询寄存器开销；
  * 4 个瞬时量/温度点：视图 type 与下行 type 同为 f32、无 conv，
    读路径走 raw 原值透传，保证 f32 低字逐字节与旧固件一致（不做浮点往返）；
  * 累计热量 / 累计流量：热表里是 LONG(u32)，但上位机协议要求 Real(f32)，
    故视图 type 声明为 f32 —— 网关把 u32 语义值重新编码成 IEEE754 输出，
    上位机按浮点解析即可（MQTT 仍上报 u32 原始整数，不受影响）。
    这两点因此不再走透传，精度受 f32 24 位有效数字限制。
]]
return {
    meta = {
        protocol_version = "EPM_heat_meter_2.1.0",
        slave_dev        = { 1 },
        up_dev_id        = 1,                 -- MQTT 报文 d 的 key（与下行从机地址解耦）
        up_base          = 4800,
        port_override    = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
        },
    },

    points = {
        -- ===== 瞬时流量（REAL4，2 寄存器）=====
        { id = "flow",
          downlink = { dev = 1, fc = 3, addr = 0x01, type = "f32", rw = "r" },
          views = { { reg_type = 3, addr = 6, type = "f32", dir = "r" } } },   -- 瞬时流量

        -- ===== 瞬时热量（REAL4，2 寄存器）=====
        { id = "heat_flow",
          downlink = { dev = 1, fc = 3, addr = 0x03, type = "f32", rw = "r" },
          views = { { reg_type = 3, addr = 2, type = "f32", dir = "r" } } },   -- 瞬时热量

        -- ===== 累计流量（下行 LONG，上行按协议要求转 Real）=====
        { id = "flow_net",
          downlink = { dev = 1, fc = 3, addr = 0x19, type = "u32", rw = "r" },
          views = { { reg_type = 3, addr = 4, type = "f32", dir = "r" } } },   -- 累计流量

        -- ===== 累计热量（下行 LONG，上行按协议要求转 Real）=====
        { id = "heat_net",
          downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", rw = "r" },
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "r" } } },   -- 累计热量

        -- ===== 温度（REAL4，2 寄存器）=====
        { id = "temp_supply",
          downlink = { dev = 1, fc = 3, addr = 0x21, type = "f32", rw = "r" },
          views = { { reg_type = 3, addr = 10, type = "f32", dir = "r" } } },  -- 供水温度

        { id = "temp_return",
          downlink = { dev = 1, fc = 3, addr = 0x23, type = "f32", rw = "r" },
          views = { { reg_type = 3, addr = 8, type = "f32", dir = "r" } } },   -- 回水温度
    },
}
