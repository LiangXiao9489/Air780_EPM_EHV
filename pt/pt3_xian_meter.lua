--[[
@file    pt/pt3_xian_meter.lua
@summary 3 号点表（西安电表）—— 仅保留上位机需要的 4 个上行参数
@version 4.0
@date    2026.12.15

上位机只读以下 4 个参数（up_base=6400，f32）：
  +0 正向有功电能  ← 0x1D (u32, 2 寄存器) ×0.8
  +2 反向有功电能  ← 0x1F (u32, 2 寄存器) ×0.8
  +4 正向有功功率  ← 由 p 派生 pos_neg，×0.08
  +6 反向有功功率  ← 由 p 派生 pos_neg，×0.08

下行仅 3 个地址（共 5 个寄存器）：
  0x07      总有功功率 p（i16，派生源，正=用电 / 负=倒送）
  0x1D~0x1E 正向有功电能
  0x1F~0x20 反向有功电能

已删除全部无上行视图的仅采集点（相电压/电流、分相功率、无功、视在、功率因数、
线电压、频率、正反向无功电能、PT/CT 倍率），大幅减少每轮轮询寄存器数。

其余：
  * 端口覆盖 u1 = 9600/8/N/1 保留在 meta.port_override
  * 上行 4 个视图地址/类型/倍率与旧表逐项一致（6400 起，f32，电能 ×0.8 / 功率 ×0.08）
  * 字段说明：
      downlink = { dev, fc, addr, type, order, rw }        —— 下行采集/写入
      views    = { { reg_type, addr, type, dir, conv } }  —— 上位机看到的寄存器
        addr 为「台内偏移」，实际地址 = meta.up_base + (meter_index-1)*stride + addr
        reg_type: 3=保持寄存器 4=输入寄存器 1=线圈 2=离散输入
      from/strategy/args —— 派生点（无下行地址，按来源点计算）
]]
return {
    meta = {
        protocol_version = "EPM_meter_3.0.0",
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
        -- ===== 总有功功率（派生源，i16，正=用电 / 负=倒送）=====
        { id = "p", downlink = { dev = 1, fc = 3, addr = 0x07, type = "i16", rw = "r" } },

        -- ===== 电能（u32，2 寄存器，高字在前，映射到上位机 f32 kWh）=====
        { id = "energy_forward_active",
          downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", order = "ABCD", rw = "r" },
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "r", conv = { k = 0.8 } } } },
        { id = "energy_reverse_active",
          downlink = { dev = 1, fc = 3, addr = 0x1F, type = "u32", order = "ABCD", rw = "r" },
          views = { { reg_type = 3, addr = 2, type = "f32", dir = "r", conv = { k = 0.8 } } } },

        -- ===== 上位机映射：派生功率（f32 kW）=====
        { id = "p_forward", from = "p", strategy = "pos_neg", args = { mode = "pos", max = 32767 },
          views = { { reg_type = 3, addr = 4, type = "f32", dir = "r", conv = { k = 0.08 } } } },
        { id = "p_reverse", from = "p", strategy = "pos_neg", args = { mode = "neg", max = 32767 },
          views = { { reg_type = 3, addr = 6, type = "f32", dir = "r", conv = { k = 0.08 } } } },
    },
}
