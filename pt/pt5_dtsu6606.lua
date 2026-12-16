--[[
@module  pt5_dtsu6606
@summary 5 号点表（新格式）：德力西 DTSU6606csp 三相四线导轨电表，FC03 全只读
@version 2.0
@date    2026.12.15

下行：从站 1，FC03，仅 3 个地址（共 5 个寄存器）
  0x000A~0x000B 正向有功电能（u32）
  0x0014~0x0015 反向有功电能（u32）
  0x0309        总有功功率（i16，派生源，正=用电 / 负=倒送）
上行：up_base=6400（+ (meter_index-1)*100），4 个视图
  +0 正向有功电能 energy_forward_active  u32（×0.01 kWh，原值透传）
  +2 反向有功电能 energy_reverse_active  u32
  +4 正向有功功率 p_forward              u32（由 p 派生，[0x0000, 幅值]）
  +6 反向有功功率 p_reverse              u32

已删除全部无上行视图的仅采集点（组合有功电能、无功电能、分相电压/电流、分相功率、
无功/视在功率、功率因数、频率、参数区 0x0404~0x0408、最大需量），
轮询寄存器从 37 个降到 5 个。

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
        -- ===== 上位机映射 4 个点（含派生源 1 个）=====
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
    },
}
