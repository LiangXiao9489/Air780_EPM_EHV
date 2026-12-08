--[[
@module  point_table
@summary 统一点表（EPM / EHV 共用同一套 schema，按板型选择数据）
@version 2.1
@date    2026.11.19
@usage
一张表驱动三端：
  1. MQTT 上行/下行 → tag
  2. Modbus 从站     → n_addr（PDU 地址）+ reg_type
  3. 下行数据源      → EPM 用 s_addr 轮询从机；EHV 用 ch 操作本机 GPIO

字段说明：
  num           序号（仅可读性用）
  tag           MQTT JSON key，两板唯一
  s_addr        下行侧地址（点表 A）
                  EPM：从机寄存器地址，主站轮询用
                  EHV：与 n_addr 相同（100 转 100）
  n_addr        上行侧地址（"台内偏移"），实际上行地址 =
                  meta.up_base + (site_cfg.meter_index - 1) * 100 + n_addr
                  省略（nil）= 仅采集、不对上行暴露（地址读该处返回 02）
  reg_type      1=线圈 2=离散输入 3=保持寄存器 4=输入寄存器
  reg_count     占用寄存器个数，默认 1；线圈/离散只允许 1
  rw            "r" 只读 / "rw" 读写（reg_type=2/4 强制只读）
  data_type     下行解析用（u16/i16/u32/i32/f32/string/bool）
  up_type       可选，上行编码类型（缺省 = data_type，即原值透传）
                  写 up_type="f32" 可把 u32 等整型点位按 REAL 输出给上位机
  scale_factor  原始值 × scale_factor = 实际值
  bits          可选，16 位寄存器内的位定义，仅本地参照
  ch            可选，本机 GPIO 通道号（仅 EHV 的 DI/DO 使用）

硬编码约定：
  EHV 的 Modbus 从站地址 / MQTT 设备 id 固定为 240
  （现场最多 20 多台从机，不会与 1~30 的从机号冲突；
    240 在 Modbus 合法地址 1~247 范围内）

EPM 上行站点身份（/site_cfg.json，恢复出厂保留）：
  point_table_id   选哪套点表（1/2/3/4/5，默认 1），修改后重启生效
  up_slave_addr    上位机对本网关的 Modbus 从站地址（默认 1）
  meter_index      第几台表（1~32，默认 1），用于计算上行寄存器基址
  meta.uplink_dev  兜底映射（{ [下行设备号] = 上行从站地址 }），
                   仅在 up_slave_addr 未配置时使用

EPM 多套点表：
  一个 EPM 可能接不同型号的从机，点表按设备型号分多份，硬编码在本文件内；
  启动时按参数 point_table_id 选择，修改后重启生效。
    point_table_id = 1  测试用点表（something1 / coilDemo …）
    point_table_id = 2  机组点表（机组状态 / 制冷控制温度 …）
    point_table_id = 3  电表点表（西安智能电表，FC03，原值透传）
    point_table_id = 4  热表点表（超声波热表，FC03，REAL4/LONG，上行映射 6 点）
    point_table_id = 5  德力西 DTSU6606csp 导轨电表（FC03，全只读，原值透传）
  meta.protocol_version 只作说明符号，代码不读取、也不上报。
  meta.up_base     该设备类型在上位机侧的区域起始（PDU 地址），如热表 4800。
]]

local board = require "board"

local TABLES = {}

-- ============================================================
-- EPM 点表库：多台从机共用同一份 regs 模板，按 point_table_id 选择
-- ============================================================
local EPM_TABLES = {}

-- ------------------------------------------------------------
-- 1 号点表：测试用（配合从机模拟器）
-- ------------------------------------------------------------
EPM_TABLES[1] = {
    meta = {
        protocol_version = "EPM_test_1.0.0",   -- 仅说明：测试用点表
        slave_dev = {1},
        uplink_dev = {[1] = 1},   -- 下行设备 1 → 上位机从站地址 X；缺省=不变
    },

    regs = {
        { num=1, tag="something1", s_addr=5000, n_addr=6400,
          reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="rw"},

        { num=2, tag="coilDemo", s_addr=5100, n_addr=6500,
          reg_type=1, reg_count=1, data_type="bool", scale_factor=1, rw="rw"},

        { num=3, tag="multiInputReg", s_addr=5800, n_addr=7200,
          reg_type=4, reg_count=2, data_type="u32", scale_factor=1, rw="r"},

        { num=4, tag="multiHoldingReg", s_addr=756, n_addr=252,
          reg_type=3, reg_count=4, data_type="u64", scale_factor=1, rw="rw"},

        { num=5, tag="deviceSn", s_addr=123, n_addr=456,
          reg_type=4, reg_count=8, data_type="string", scale_factor=1, rw="r"},

        { num=6, tag="something2", s_addr=5001, n_addr=6401,
          reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="rw"},

        { num=7, tag="something3", s_addr=5003, n_addr=6403,
          reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="rw"},

        { num=8, tag="coilDemo2", s_addr=5101, n_addr=6501,
          reg_type=1, reg_count=1, data_type="bool", scale_factor=1, rw="rw"},

        { num=9, tag="coilDemo3", s_addr=5102, n_addr=6502,
          reg_type=1, reg_count=1, data_type="bool", scale_factor=1, rw="rw"},

        { num=10, tag="discreteInputA", s_addr=6000, n_addr=7000,
          reg_type=2, reg_count=1, data_type="bool", scale_factor=1, rw="r"},

        { num=11, tag="discreteInputB", s_addr=6001, n_addr=7001,
          reg_type=2, reg_count=1, data_type="bool", scale_factor=1, rw="r"},

        { num=12, tag="discreteInputC", s_addr=6002, n_addr=7002,
          reg_type=2, reg_count=1, data_type="bool", scale_factor=1, rw="r"},

        { num=13, tag="discreteInputD", s_addr=6010, n_addr=7010,
          reg_type=2, reg_count=1, data_type="bool", scale_factor=1, rw="r"},

        { num=14, tag="测试机组状态", s_addr=768, n_addr=1000, reg_type=4,
          reg_count=1, data_type="u16", scale_factor=1, rw="r",
          bits = {
              { bit = 0, tag = "机组待机态" },
              { bit = 1, tag = "机组正在启动中" },
              { bit = 2, tag = "机组运行态" },
              { bit = 3, tag = "机组正在停机中" },
              { bit = 4, tag = "机组严重报警态" },
              { bit = 8, tag = "机组预热" },
              { bit = 9, tag = "机组有故障" },
              { bit = 10, tag = "机组防冻" },
          } },
    },
}

-- ------------------------------------------------------------
-- 2 号点表：邦普热泵定频机
-- ------------------------------------------------------------
EPM_TABLES[2] = {
    meta = {
        protocol_version = "EPM_chiller_1.0.0",   -- 仅说明：机组点表
        slave_dev = {1},
        uplink_dev = {[1] = 1},   -- 下行设备 1 → 上位机从站地址 100；缺省=不变
    },
    regs = {
        --机组状态，长度为 [1] 输入寄存器
        { num = 1, tag = "机组状态", s_addr = 768, n_addr = 1000, reg_type = 4, reg_count = 1, data_type = "u16", scale_factor = 1, rw = "r",
          bits = {
              { bit = 0, tag = "机组待机态" }, { bit = 1, tag = "机组正在启动中" }, { bit = 2, tag = "机组运行态" }, { bit = 3, tag = "机组正在停机中" },
              { bit = 4, tag = "机组严重报警态" }, { bit = 8, tag = "机组预热" }, { bit = 9, tag = "机组有故障" }, { bit = 10, tag = "机组防冻" },
          } },
        --制冷控制温度,数据单位：℃，长度为 [1] 输入寄存器
        { num = 2, tag = "制冷控制温度", s_addr = 6401, n_addr = 1001, reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 0.1, rw = "r"},
        --制热控制温度, 数据单位：℃，长度为 [21] 输入寄存器
        { num = 3, tag = "制热控制温度", s_addr = 6402, n_addr = 1003, reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 0.1, rw = "r"},
        --环境温度, 数据单位：℃，长度为 [1] 输入寄存器
        { num = 4, tag = "环境温度", s_addr = 6195, n_addr = 1005, reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 0.1, rw = "r"},
        --出水温度, 数据单位：℃，长度为 [1] 输入寄存器
        { num = 5, tag = "出水温度", s_addr = 1203, n_addr = 1007, reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 0.1, rw = "r"},
        --回水温度, 数据单位：℃，长度为 [1] 输入寄存器
        { num = 6, tag = "回水温度", s_addr = 6197, n_addr = 1009, reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 0.1, rw = "r"},
        --设定模式, 16位无符号整型只读，长度为 [1] 输入寄存器
        { num = 7, tag = "设定模式", s_addr = 6400, n_addr = 1011, reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 1, rw = "r"},
        --正在除霜压机数量, 16位无符号整型只读，长度为 [1] 输入寄存器
        { num = 8, tag = "正在除霜压机数量", s_addr = 782, n_addr = 1012, reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 1, rw = "r"},
        --水流开关运行状态, 1位bool只读，长度为 [1] 离散输入
        { num = 9, tag = "水流开关运行状态", s_addr = 81, n_addr = 1013, reg_type = 2, reg_count = 1, data_type = "bool", scale_factor = 1, rw = "r"},
       --机组累计运行时间, 16位无符号整型只读，长度为 [1] 输入寄存器
        { num = 10, tag = "机组累计运行时间", s_addr = 6178, n_addr = 1014, reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 1, rw = "r"},
       --通讯故障报警, 1位bool只读，长度为 [1] 离散输入
        { num = 11, tag = "通讯故障报警", s_addr = 1168, n_addr = 1015, reg_type = 2, reg_count = 1, data_type = "bool", scale_factor = 1, rw = "r"},
       --开机命令, 1位bool可读可写，长度为 [1] 线圈
        { num = 12, tag = "开机命令", s_addr = 0, n_addr = 1016, reg_type = 1, reg_count = 1, data_type = "bool", scale_factor = 1, rw = "rw"},
        --停机命令, 1位bool可读可写，长度为 [1] 线圈
        { num = 13, tag = "停机命令", s_addr = 1, n_addr = 1017, reg_type = 1, reg_count = 1, data_type = "bool", scale_factor = 1, rw = "rw"},
        --复位命令, 1位bool可读可写，长度为 [1] 线圈
        { num = 14, tag = "复位命令", s_addr = 8, n_addr = 1018, reg_type = 1, reg_count = 1, data_type = "bool", scale_factor = 1, rw = "rw"},
        --模块设置, 16位整型可读写，长度为 [1] 保持寄存器
        { num = 15, tag = "模块设置", s_addr = 6433, n_addr = 1019, reg_type = 3, reg_count = 1, data_type = "i16", scale_factor = 1, rw = "rw"},
    },
}

-- ------------------------------------------------------------
-- 3 号点表：西安智能电表（标准 Modbus RTU，只读 FC03，原值透传）
-- ------------------------------------------------------------
-- 独立设备：dev_id / 上位机从站地址 = 1（电表出厂默认地址）
-- 电表只支持 FC03 读保持寄存器，所以所有点位 reg_type=3、rw="r"。
--
-- 原值透传：网关不做 PT/CT 换算，上位机按下面系数自行换算：
--   电压  U = RX * PT * 0.1                 (V)
--   电流  I = RX * CT * 0.001               (A)
--   功率  P/Q/S = RX * PT * CT              (W / var / VA)
--   功率因数 PF = RX * 0.001
--   频率  F = RX * 0.01                     (Hz)
--   电能  = (高位 * 65536 + 低位) * 0.01 * PT * CT   (kWh / kvarh)
-- 因此 PT(0x27) / CT(0x28) 也作为点位读出来，供上位机换算。
--
-- n_addr = 3000 + 寄存器地址；电能占 2 个连续寄存器（高位在前）。
-- 不映射 0x25 密码、0x26 通信地址、0x29 波特率等参数区，避免误读误写。
-- 电表只支持 8N1，meta.port_override 会在选本点表时把 u1 停止位覆盖为 1。
-- ------------------------------------------------------------
EPM_TABLES[3] = {
    meta = {
        protocol_version = "EPM_meter_1.0.0",   -- 仅说明：电表点表
        slave_dev        = {1},                 -- 电表从站地址 1
        uplink_dev       = {[1] = 1},           -- 上位机从站地址 = 1
        -- 电表只支持 8N1：选本点表时把 u1 停止位覆盖为 1（不落盘）
        port_override    = {
            u1 = { stopbits = 1 },
        },
    },

    regs = {
        -- ===== 电压 / 电流（int，1 寄存器）=====
        { num=1,  tag="ua",  s_addr=0x00, n_addr=3000, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相电压，×PT×0.1 V
        { num=2,  tag="ub",  s_addr=0x01, n_addr=3001, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相电压，×PT×0.1 V
        { num=3,  tag="uc",  s_addr=0x02, n_addr=3002, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相电压，×PT×0.1 V
        { num=4,  tag="ia",  s_addr=0x03, n_addr=3003, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相电流，×CT×0.001 A
        { num=5,  tag="ib",  s_addr=0x04, n_addr=3004, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相电流，×CT×0.001 A
        { num=6,  tag="ic",  s_addr=0x05, n_addr=3005, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相电流，×CT×0.001 A
        { num=7,  tag="in",  s_addr=0x06, n_addr=3006, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 中性线电流，×CT×0.001 A

        -- ===== 功率（int，可能为负，1 寄存器）=====
        { num=8,  tag="p",   s_addr=0x07, n_addr=3007, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总有功功率，×PT×CT W
        { num=9,  tag="pa",  s_addr=0x08, n_addr=3008, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相有功功率，×PT×CT W
        { num=10, tag="pb",  s_addr=0x09, n_addr=3009, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相有功功率，×PT×CT W
        { num=11, tag="pc",  s_addr=0x0A, n_addr=3010, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相有功功率，×PT×CT W
        { num=12, tag="q",   s_addr=0x0B, n_addr=3011, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总无功功率，×PT×CT var
        { num=13, tag="qa",  s_addr=0x0C, n_addr=3012, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相无功功率，×PT×CT var
        { num=14, tag="qb",  s_addr=0x0D, n_addr=3013, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相无功功率，×PT×CT var
        { num=15, tag="qc",  s_addr=0x0E, n_addr=3014, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相无功功率，×PT×CT var
        { num=16, tag="s",   s_addr=0x0F, n_addr=3015, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总视在功率，×PT×CT VA
        { num=17, tag="sa",  s_addr=0x10, n_addr=3016, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相视在功率，×PT×CT VA
        { num=18, tag="sb",  s_addr=0x11, n_addr=3017, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相视在功率，×PT×CT VA
        { num=19, tag="sc",  s_addr=0x12, n_addr=3018, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相视在功率，×PT×CT VA

        -- ===== 功率因数（int，1 寄存器）=====
        { num=20, tag="pf",  s_addr=0x13, n_addr=3019, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总功率因数，×0.001
        { num=21, tag="pfa", s_addr=0x14, n_addr=3020, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相功率因数，×0.001
        { num=22, tag="pfb", s_addr=0x15, n_addr=3021, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相功率因数，×0.001
        { num=23, tag="pfc", s_addr=0x16, n_addr=3022, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相功率因数，×0.001

        -- ===== 线电压（int，1 寄存器）=====
        { num=24, tag="uab", s_addr=0x17, n_addr=3023, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- AB 线电压，×PT×0.1 V
        { num=25, tag="ubc", s_addr=0x18, n_addr=3024, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- BC 线电压，×PT×0.1 V
        { num=26, tag="uca", s_addr=0x19, n_addr=3025, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- CA 线电压，×PT×0.1 V

        -- ===== 频率（int，1 寄存器）=====
        { num=27, tag="fa",  s_addr=0x1A, n_addr=3026, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相频率，×0.01 Hz
        { num=28, tag="fb",  s_addr=0x1B, n_addr=3027, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相频率，×0.01 Hz
        { num=29, tag="fc",  s_addr=0x1C, n_addr=3028, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相频率，×0.01 Hz

        -- ===== 电能（long，2 寄存器，高位在前）=====
        { num=30, tag="energy_forward_active",   s_addr=0x1D, n_addr=3029, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 正向有功总电能，×0.01×PT×CT kWh
        { num=31, tag="energy_reverse_active",   s_addr=0x1F, n_addr=3031, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 反向有功总电能，×0.01×PT×CT kWh
        { num=32, tag="energy_forward_reactive", s_addr=0x21, n_addr=3033, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 正向无功总电能，×0.01×PT×CT kvarh
        { num=33, tag="energy_reverse_reactive", s_addr=0x23, n_addr=3035, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 反向无功总电能，×0.01×PT×CT kvarh

        -- ===== 倍率（int，1 寄存器，供上位机换算）=====
        { num=34, tag="pt",  s_addr=0x27, n_addr=3039, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 电压倍率 PT
        { num=35, tag="ct",  s_addr=0x28, n_addr=3040, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 电流倍率 CT
    },
}

-- ------------------------------------------------------------
-- 4 号点表：超声波热表（标准 Modbus RTU，只读 FC03）
-- ------------------------------------------------------------
-- 现场确认用 03（保持寄存器）可读，故全部点位 reg_type=3、rw="r"。
-- 下行从站地址固定 1；上行从站地址/寄存器基址由 /site_cfg.json 的
--   up_slave_addr / meter_index 决定（见 config.lua）。
--
-- 下行数据类型两种（原值透传，不做协议转换）：
--   REAL4 = IEEE 754 单精度浮点（2 寄存器，高位在前）
--   LONG  = 32 位无符号整数（2 寄存器，高位在前），累积量整数部分
--
-- 上行映射：上位机只要 6 个点，其余点位 n_addr 省略（仅采集，不上行）。
--   meta.up_base = 4800（对应规划 44801）
--   实际基址 = up_base + (meter_index - 1) * 100
--   上位机地址(PDU)  点位
--     基址+0         累计热量  ← heat_net  (LONG)
--     基址+2         瞬时热量  ← heat_flow(REAL4)
--     基址+4         累计流量  ← flow_net  (LONG)
--     基址+6         瞬时流量  ← flow      (REAL4)
--     基址+8         回水温度  ← temp_return(REAL4)
--     基址+10        供水温度  ← temp_supply(REAL4)
--
-- 字节序：REAL4 默认按 Modbus 大端（高寄存器在前）解码。
--
-- 热表串口 9600/8N1，meta.port_override 绑定 u1 的完整串口参数。
-- ------------------------------------------------------------
EPM_TABLES[4] = {
    meta = {
        protocol_version = "EPM_heat_meter_2.0.0", -- 仅说明：热表点表
        slave_dev        = {1},                   -- 下行热表从站地址 1
        uplink_dev       = {[1] = 1},             -- 兜底：site_cfg.up_slave_addr 未配置时使用
        up_base          = 4800,                  -- 上行寄存器区起始（PDU）
        -- 热表 9600/8N1：选本点表时绑定 u1 串口参数（用户显式改过则以用户为准）
        port_override    = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
        },
    },

    regs = {
        -- ===== 瞬时量（REAL4，2 寄存器）=====
        { num=1,  tag="flow",          s_addr=0x01, n_addr=6,  reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 瞬时流量 → 上位机"瞬时流量"
        { num=2,  tag="heat_flow",     s_addr=0x03, n_addr=2,  reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 瞬时热流量 → 上位机"瞬时热量"
        { num=3,  tag="velocity",      s_addr=0x05,             reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 流体速度（仅采集，不上行）
        { num=4,  tag="sound_speed",   s_addr=0x07,             reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 测量流体声速（仅采集，不上行）

        -- ===== 累积量：整数（LONG）+ 小数（REAL4）分开采集 =====
        { num=5,  tag="flow_pos",          s_addr=0x09,             reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 正累积流量（整数，仅采集）
        { num=6,  tag="flow_pos_frac",     s_addr=0x0B,             reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 正累积流量（小数，仅采集）
        { num=7,  tag="flow_neg",          s_addr=0x0D,             reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 负累积流量（整数，仅采集）
        { num=8,  tag="flow_neg_frac",     s_addr=0x0F,             reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 负累积流量（小数，仅采集）

        { num=9,  tag="heat_pos",          s_addr=0x11,             reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 正累积热量（整数，仅采集）
        { num=10, tag="heat_pos_frac",     s_addr=0x13,             reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 正累积热量（小数，仅采集）
        { num=11, tag="heat_neg",          s_addr=0x15,             reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 负累积热量（整数，仅采集）
        { num=12, tag="heat_neg_frac",     s_addr=0x17,             reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 负累积热量（小数，仅采集）

        { num=13, tag="flow_net",          s_addr=0x19, n_addr=4,  reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 净累积流量（整数）→ 上位机"累计流量"
        { num=14, tag="flow_net_frac",     s_addr=0x1B,             reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 净累积流量（小数，仅采集）
        { num=15, tag="heat_net",          s_addr=0x1D, n_addr=0,  reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 净累积热量（整数）→ 上位机"累计热量"
        { num=16, tag="heat_net_frac",     s_addr=0x1F,             reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 净累积热量（小数，仅采集）

        -- ===== 温度（REAL4，2 寄存器）=====
        { num=17, tag="temp_supply",       s_addr=0x21, n_addr=10, reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 温度1/供水温度 → 上位机"供水温度"
        { num=18, tag="temp_return",       s_addr=0x23, n_addr=8,  reg_type=3, reg_count=2, data_type="f32", scale_factor=1, rw="r" }, -- 温度2/回水温度 → 上位机"回水温度"
    },
}

-- ------------------------------------------------------------
-- 5 号点表：德力西 DTSU6606csp 三相四线导轨式电能表（标准 Modbus RTU，FC03 只读）
-- ------------------------------------------------------------
-- 依据：DTSU6606csp 使用说明书 附录1 MODBUS-RTU 通讯地址信息表（0 基地址）。
--
-- 设计原则：
--   1. 全表只读（rw="r"）：波特率/通讯地址等可写参量暂不开放，避免误写导致设备失联；
--      以后要做写时，只需把对应点的 rw 翻成 "rw"，结构无需变动。
--   2. 原值透传：scale_factor=1，网关不解算，上位机按下列系数自行换算：
--        电压 U = RX * 0.1        V
--        电流 I = RX * 0.01       A
--        功率 P/Q/S = RX * 0.01   kW / kvar / kVA
--        功率因数 PF = RX * 0.001
--        频率 F = RX * 0.01       Hz
--        电能 = RX * 0.01         kWh / kvarh（RX 为 32 位，高位在前）
--   3. U2 上行地址平移：n_addr = 6000 + s_addr(十进制)，整表落在 6000~7536 段，
--      与 3 号电表（3000 段）、4 号热表（4000 段）在地址空间上一眼可区分，
--      避免多设备接入时上位机地址混淆。运行时同一时刻只加载一张表，不会真冲突。
--   4. 电能为 u32 高位在前（手册约定），与 master.lua / slave.lua 的 u32 处理一致。
--   5. 特殊命令 FE00H（编程状态）/ FE01H（屏显切换）是只写命令，与"先查点表再应答"
--      的 store/slave 模型不匹配，暂不入点表；以后做写功能时单独走命令直通分支。
--
-- 串口：电表 485 默认 2400bps，meta.port_override 把 u1 波特率覆盖为 2400（不落盘）。
--       帧格式按 8N1 配置（手册"10 位字格式"描述有歧义，现场不对再改 config 落盘）。
-- ------------------------------------------------------------
EPM_TABLES[5] = {
    meta = {
        protocol_version = "EPM_dtsu6606csp_1.0.0", -- 仅说明：德力西 DTSU6606csp 导轨电表
        slave_dev        = {1},                     -- 电表从站地址 1（出厂默认）
        uplink_dev       = {[1] = 1},               -- 上位机从站地址 = 1
        -- 电表默认 2400bps：选本点表时把 u1 波特率覆盖为 2400（不落盘）
        port_override    = {
            u1 = { baudrate = 2400, stopbits = 1 },
        },
    },

    regs = {
        -- ===== 电能类（u32，2 寄存器，高位在前，×0.01）=====
        { num=1,  tag="energy_combine_active",  s_addr=0x0000, n_addr=6000, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 当前组合有功总电能，×0.01 kWh
        { num=2,  tag="energy_forward_active",  s_addr=0x000A, n_addr=6010, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 当前正向有功总电能，×0.01 kWh
        { num=3,  tag="energy_reverse_active",  s_addr=0x0014, n_addr=6020, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 当前反向有功总电能，×0.01 kWh
        { num=4,  tag="energy_reactive",        s_addr=0x0186, n_addr=6390, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 当前无功总电能，×0.01 kvarh

        -- ===== 电参数类：0300H~0316H 连续 23 个寄存器，主站会合并成一次 03 读 =====
        -- 电压（u16，×0.1 V）
        { num=5,  tag="ua",  s_addr=0x0300, n_addr=6768, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相电压
        { num=6,  tag="ub",  s_addr=0x0301, n_addr=6769, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相电压
        { num=7,  tag="uc",  s_addr=0x0302, n_addr=6770, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相电压
        -- 电流（u16，×0.01 A）
        { num=8,  tag="ia",  s_addr=0x0303, n_addr=6771, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相电流
        { num=9,  tag="ib",  s_addr=0x0304, n_addr=6772, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相电流
        { num=10, tag="ic",  s_addr=0x0305, n_addr=6773, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相电流
        -- 瞬时有功功率（i16，×0.01 kW，反向为负）
        { num=11, tag="pa",  s_addr=0x0306, n_addr=6774, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相瞬时有功功率
        { num=12, tag="pb",  s_addr=0x0307, n_addr=6775, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相瞬时有功功率
        { num=13, tag="pc",  s_addr=0x0308, n_addr=6776, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相瞬时有功功率
        { num=14, tag="p",   s_addr=0x0309, n_addr=6777, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总瞬时有功功率
        -- 瞬时无功功率（i16，×0.01 kvar，反向为负）
        { num=15, tag="qa",  s_addr=0x030A, n_addr=6778, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相瞬时无功功率
        { num=16, tag="qb",  s_addr=0x030B, n_addr=6779, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相瞬时无功功率
        { num=17, tag="qc",  s_addr=0x030C, n_addr=6780, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相瞬时无功功率
        { num=18, tag="q",   s_addr=0x030D, n_addr=6781, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总瞬时无功功率
        -- 瞬时视在功率（u16，×0.01 kVA）
        { num=19, tag="sa",  s_addr=0x030E, n_addr=6782, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相瞬时视在功率
        { num=20, tag="sb",  s_addr=0x030F, n_addr=6783, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相瞬时视在功率
        { num=21, tag="sc",  s_addr=0x0310, n_addr=6784, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相瞬时视在功率
        { num=22, tag="s",   s_addr=0x0311, n_addr=6785, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 总瞬时视在功率
        -- 功率因数（i16，×0.001）
        { num=23, tag="pfa", s_addr=0x0312, n_addr=6786, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相功率因数
        { num=24, tag="pfb", s_addr=0x0313, n_addr=6787, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相功率因数
        { num=25, tag="pfc", s_addr=0x0314, n_addr=6788, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相功率因数
        { num=26, tag="pf",  s_addr=0x0315, n_addr=6789, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总功率因数
        -- 频率（u16，×0.01 Hz）
        { num=27, tag="freq",s_addr=0x0316, n_addr=6790, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 频率

        -- ===== 参变量类（0404H~0408H）：波特率/屏显/地址等，现只读 =====
        { num=28, tag="comm_baudrate", s_addr=0x0404, n_addr=7028, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 通信波特率(0=1200/1=2400/2=4800/3=9600)
        { num=29, tag="screen_time",   s_addr=0x0405, n_addr=7029, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 屏显时间(2~29s)
        { num=30, tag="comm_addr",     s_addr=0x0406, n_addr=7030, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 通讯地址(1~247)
        { num=31, tag="meter_const",   s_addr=0x0407, n_addr=7031, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 电表常数
        { num=32, tag="meter_status",  s_addr=0x0408, n_addr=7032, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 电表状态字(附表3，暂不拆 bit)

        -- ===== 事件记录类 =====
        { num=33, tag="max_demand",    s_addr=0x0600, n_addr=7536, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 有功功率最大需量，×0.01 kW
    },
}

-- ============================================================
-- EHV：本机 4DI + 4DO，单设备，s_addr = n_addr（100 转 100）
-- ============================================================
TABLES.EHV = {
    meta = {
        protocol_version = "EHV_4DI4DO_1.0.0",   -- 仅说明：EHV 本机 IO 点表
        slave_dev = {240},   -- Modbus 从站地址 / MQTT 设备 id，硬编码 240
    },

    regs = {
        -- ===== DI：离散输入（reg_type=2，只读） =====
        { num=1, tag="di_a", s_addr=600, n_addr=600, reg_type=2, reg_count=1,
          data_type="bool", scale_factor=1, rw="r", ch=1 },
        { num=2, tag="di_b", s_addr=601, n_addr=601, reg_type=2, reg_count=1,
          data_type="bool", scale_factor=1, rw="r", ch=2 },
        { num=3, tag="di_c", s_addr=602, n_addr=602, reg_type=2, reg_count=1,
          data_type="bool", scale_factor=1, rw="r", ch=3 },
        { num=4, tag="di_d", s_addr=603, n_addr=603, reg_type=2, reg_count=1,
          data_type="bool", scale_factor=1, rw="r", ch=4 },

        -- ===== DO：线圈（reg_type=1，可读写） =====
        { num=5, tag="do_a", s_addr=800, n_addr=800, reg_type=1, reg_count=1,
          data_type="bool", scale_factor=1, rw="rw", ch=1 },
        { num=6, tag="do_b", s_addr=801, n_addr=801, reg_type=1, reg_count=1,
          data_type="bool", scale_factor=1, rw="rw", ch=2 },
        { num=7, tag="do_c", s_addr=802, n_addr=802, reg_type=1, reg_count=1,
          data_type="bool", scale_factor=1, rw="rw", ch=3 },
        { num=8, tag="do_d", s_addr=803, n_addr=803, reg_type=1, reg_count=1,
          data_type="bool", scale_factor=1, rw="rw", ch=4 },
    },
}

-- ============================================================
-- 按板型返回（EPM 再按 point_table_id 选择 1/2/3/4/5）
-- ============================================================
local pt

if board.is_epm then
    local config = require "config"
    local id = tonumber(config.get("point_table_id")) or 1

    pt = EPM_TABLES[id]
    if not pt then
        log.error("point_table", "点表编号非法，回退 1 号", "point_table_id=" .. tostring(id))
        id = 1
        pt = EPM_TABLES[1]
    end

    log.info("point_table", "点表已选择", "板型=EPM", "编号=" .. id,
             "说明=" .. pt.meta.protocol_version,
             "设备数=" .. #pt.meta.slave_dev, "寄存器模板数=" .. #pt.regs)
else
    pt = TABLES[board.name]
    if not pt then
        log.error("point_table", "未知板型，无点表可用", "board=" .. tostring(board.name))
        return nil
    end

    log.info("point_table", "点表已选择", "板型=" .. board.name,
             "说明=" .. pt.meta.protocol_version,
             "设备数=" .. #pt.meta.slave_dev, "寄存器模板数=" .. #pt.regs)
end

return pt
