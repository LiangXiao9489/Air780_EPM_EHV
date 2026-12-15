--[[
@file    data/pt3_xian_meter.lua
@summary 3 号点表（西安电表）—— 新模型格式（point/downlink/views）
@version 3.0
@date    2026.12.11

迁移自旧 data/point_table.lua 的 EPM_TABLES[3]，行为必须与旧表逐项等价：
  * 点位顺序、tag、下行地址、功能码、类型、寄存器数完全一致
  * 上行 4 个视图地址/类型/倍率一致（6400 起，f32，电能 ×0.8 / 功率 ×0.08）
  * 仅采集点保持"只采集、不上行"（无 views）
  * 端口覆盖 u1 = 9600/8/N/1 保留在 meta.port_override

字段说明：
  downlink = { dev, fc, addr, type, order, rw }   —— 下行采集/写入
  views    = { { reg_type, addr, type, dir, conv={k,b} } }  —— 上位机看到的寄存器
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
        -- ===== 相电压 / 相电流（u16，仅采集）=====
        { id = "ua", downlink = { dev = 1, fc = 3, addr = 0x00, type = "u16", rw = "r" } },  -- A 相电压
        { id = "ub", downlink = { dev = 1, fc = 3, addr = 0x01, type = "u16", rw = "r" } },  -- B 相电压
        { id = "uc", downlink = { dev = 1, fc = 3, addr = 0x02, type = "u16", rw = "r" } },  -- C 相电压
        { id = "ia", downlink = { dev = 1, fc = 3, addr = 0x03, type = "u16", rw = "r" } },  -- A 相电流
        { id = "ib", downlink = { dev = 1, fc = 3, addr = 0x04, type = "u16", rw = "r" } },  -- B 相电流
        { id = "ic", downlink = { dev = 1, fc = 3, addr = 0x05, type = "u16", rw = "r" } },  -- C 相电流
        { id = "in", downlink = { dev = 1, fc = 3, addr = 0x06, type = "u16", rw = "r" } },  -- 中性线电流

        -- ===== 功率（i16，有符号，仅采集）=====
        { id = "p",  downlink = { dev = 1, fc = 3, addr = 0x07, type = "i16", rw = "r" } },  -- 总有功功率（正=用电，负=倒送）
        { id = "pa", downlink = { dev = 1, fc = 3, addr = 0x08, type = "i16", rw = "r" } },  -- A 相有功功率
        { id = "pb", downlink = { dev = 1, fc = 3, addr = 0x09, type = "i16", rw = "r" } },  -- B 相有功功率
        { id = "pc", downlink = { dev = 1, fc = 3, addr = 0x0A, type = "i16", rw = "r" } },  -- C 相有功功率
        { id = "q",  downlink = { dev = 1, fc = 3, addr = 0x0B, type = "i16", rw = "r" } },  -- 总无功功率
        { id = "qa", downlink = { dev = 1, fc = 3, addr = 0x0C, type = "i16", rw = "r" } },  -- A 相无功功率
        { id = "qb", downlink = { dev = 1, fc = 3, addr = 0x0D, type = "i16", rw = "r" } },  -- B 相无功功率
        { id = "qc", downlink = { dev = 1, fc = 3, addr = 0x0E, type = "i16", rw = "r" } },  -- C 相无功功率
        { id = "s",  downlink = { dev = 1, fc = 3, addr = 0x0F, type = "i16", rw = "r" } },  -- 总视在功率
        { id = "sa", downlink = { dev = 1, fc = 3, addr = 0x10, type = "i16", rw = "r" } },  -- A 相视在功率
        { id = "sb", downlink = { dev = 1, fc = 3, addr = 0x11, type = "i16", rw = "r" } },  -- B 相视在功率
        { id = "sc", downlink = { dev = 1, fc = 3, addr = 0x12, type = "i16", rw = "r" } },  -- C 相视在功率

        -- ===== 功率因数（i16，仅采集）=====
        { id = "pf",  downlink = { dev = 1, fc = 3, addr = 0x13, type = "i16", rw = "r" } }, -- 总功率因数
        { id = "pfa", downlink = { dev = 1, fc = 3, addr = 0x14, type = "i16", rw = "r" } }, -- A 相功率因数
        { id = "pfb", downlink = { dev = 1, fc = 3, addr = 0x15, type = "i16", rw = "r" } }, -- B 相功率因数
        { id = "pfc", downlink = { dev = 1, fc = 3, addr = 0x16, type = "i16", rw = "r" } }, -- C 相功率因数

        -- ===== 线电压（u16，仅采集）=====
        { id = "uab", downlink = { dev = 1, fc = 3, addr = 0x17, type = "u16", rw = "r" } }, -- AB 线电压
        { id = "ubc", downlink = { dev = 1, fc = 3, addr = 0x18, type = "u16", rw = "r" } }, -- BC 线电压
        { id = "uca", downlink = { dev = 1, fc = 3, addr = 0x19, type = "u16", rw = "r" } }, -- CA 线电压

        -- ===== 频率（u16，仅采集）=====
        { id = "fa", downlink = { dev = 1, fc = 3, addr = 0x1A, type = "u16", rw = "r" } },  -- A 相频率
        { id = "fb", downlink = { dev = 1, fc = 3, addr = 0x1B, type = "u16", rw = "r" } },  -- B 相频率
        { id = "fc", downlink = { dev = 1, fc = 3, addr = 0x1C, type = "u16", rw = "r" } },  -- C 相频率
        -- 注：id="fc" 与功能码变量名无关，仅作 tag 使用

        -- ===== 电能（u32，2 寄存器，高字在前）=====
        -- 前两个映射到上位机（f32 kWh）；无功电能仅采集
        { id = "energy_forward_active",
          downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", order = "ABCD", rw = "r" },
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "r", conv = { k = 0.8 } } } },
        { id = "energy_reverse_active",
          downlink = { dev = 1, fc = 3, addr = 0x1F, type = "u32", order = "ABCD", rw = "r" },
          views = { { reg_type = 3, addr = 2, type = "f32", dir = "r", conv = { k = 0.8 } } } },
        { id = "energy_forward_reactive",
          downlink = { dev = 1, fc = 3, addr = 0x21, type = "u32", order = "ABCD", rw = "r" } },  -- 仅采集
        { id = "energy_reverse_reactive",
          downlink = { dev = 1, fc = 3, addr = 0x23, type = "u32", order = "ABCD", rw = "r" } },  -- 仅采集

        -- ===== 倍率（u16，仅采集，供 MQTT / 调试核对）=====
        { id = "pt", downlink = { dev = 1, fc = 3, addr = 0x27, type = "u16", rw = "r" } },  -- 电压倍率 PT
        { id = "ct", downlink = { dev = 1, fc = 3, addr = 0x28, type = "u16", rw = "r" } },  -- 电流倍率 CT

        -- ===== 上位机映射：派生功率（f32 kW）=====
        { id = "p_forward", from = "p", strategy = "pos_neg", args = { mode = "pos", max = 32767 },
          views = { { reg_type = 3, addr = 4, type = "f32", dir = "r", conv = { k = 0.08 } } } },
        { id = "p_reverse", from = "p", strategy = "pos_neg", args = { mode = "neg", max = 32767 },
          views = { { reg_type = 3, addr = 6, type = "f32", dir = "r", conv = { k = 0.08 } } } },
    },
}
