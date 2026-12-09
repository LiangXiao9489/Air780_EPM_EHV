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
                  EHV：仅 store 内部缓存键（本机 GPIO 由 sampler 按 ch 采样）
  n_addr        上行侧地址（"台内偏移"），实际上行地址 =
                  区基址 + (site_cfg.meter_index - 1) * 100 + n_addr
                  区基址：meta.up_base 为数字时直接使用；
                  meta.up_base 为表时按 tpl.zone（"do"/"di"/"ai"/"ao"）取对应基址
                  省略（nil）= 仅采集、不对上行暴露（地址读该处返回 02）
  zone          可选，up_base 为按区表时必填："do"/"di"/"ai"/"ao"
  reg_type      1=线圈 2=离散输入 3=保持寄存器 4=输入寄存器
  reg_count     占用寄存器个数，默认 1；线圈/离散只允许 1
  rw            "r" 只读 / "rw" 读写 / "w" 只写（不参与主站轮询；reg_type=2/4 强制只读）
  data_type     下行解析用（u16/i16/u32/i32/f32/string/bool）
  up_type       可选，上行编码类型（缺省 = data_type，即原值透传）
                  写 up_type="f32" 可把 u32 等整型点位按 REAL 输出给上位机
  up_scale      可选，上行倍率（仅在写了 up_type 时生效）
  calc          可选，派生点：不对应下行寄存器，按来源 tag 计算后上行
                  { from = "源tag", mode = "pos"|"neg"|"raw", max = 32767 }
                  mode=pos 取正值（≤0 输出 0）；mode=neg 取 |负值|（≥0 输出 0）
                  max 为幅值上限（默认 32767，超出饱和）
  scale_factor  原始值 × scale_factor = 实际值
  bits          可选，16 位寄存器内的位定义，仅本地参照
  ch            可选，本机 GPIO 通道号（仅 EHV 的 DI/DO 使用）

硬编码约定：
  EHV 的 Modbus 从站地址 / MQTT 设备 id 固定为 240
  （现场最多 20 多台从机，不会与 1~30 的从机号冲突；
    240 在 Modbus 合法地址 1~247 范围内）

EPM 上行站点身份（/site_cfg.json，恢复出厂保留）：
  point_table_id   选哪套点表（1/2/3/4/5，默认 2），修改后重启生效
  up_slave_addr    上位机对本网关的 Modbus 从站地址（默认 1）
  meter_index      第几台表（1~32，默认 1），用于计算上行寄存器基址
  meta.uplink_dev  兜底映射（{ [下行设备号] = 上行从站地址 }），
                   仅在 up_slave_addr 未配置时使用

EPM 多套点表：
  一个 EPM 可能接不同型号的从机，点表按设备型号分多份，硬编码在本文件内；
  启动时按参数 point_table_id 选择，修改后重启生效。
    point_table_id = 1  测试用点表（something1 / coilDemo …）
    point_table_id = 2  热泵点表（邦普热泵 15 点，含 5 个上行 Real 派生点）
    point_table_id = 3  电表点表（西安智能电表，FC03，上行 4 点 REAL kW/kWh）
    point_table_id = 4  热表点表（超声波热表，FC03，REAL4/LONG，上行映射 6 点）
    point_table_id = 5  德力西 DTSU6606csp 导轨电表（FC03，全只读，原值透传）
  meta.protocol_version 只作说明符号，代码不读取、也不上报。
  meta.up_base     该设备类型在上位机侧的区域起始（PDU 地址）：
                   数字（如热表 4800）或按区表（热泵 { do/di/ai/ao }）。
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
-- 2 号点表：邦普热泵定频机（15 点）
-- ------------------------------------------------------------
-- 下行（u1，对邦普控制器）：
--   768/6195/1203/6197/782/6178  FC04 输入寄存器
--   6400/6401/6402/6433          FC03 保持寄存器（可读写）
--   81/1168                      FC02 离散输入
--   0/1/8                        FC05 线圈（只写命令）
-- 上行（u2，对上位机）：四段区，每台 +100（meter_index）
--   标准 Modbus PDU = 5 位地址 - 区基址（线圈 1 / 离散 10001 / 输入 30001 / 保持 40001）
--   DO 5 位 03201 → PDU 3200、DI 5 位 13201 → PDU 3200（靠功能码区分）
--   AI 5 位 30001 → PDU 0、AO 5 位 41601 → PDU 1600
-- 5 个点“下行 1 个 int16 寄存器 → 上行 2 个 Real 寄存器”：
--   6195/1203/6197（0.1℃）、6401/6402（整数℃）
--   邦普侧是 int16，不是 Real，上行前需做 int16 → Real 转换。
--   下行原值不做倍率换算，上行 Real 直接写原始值（如 235 → 235.0），
--   倍率由上位机解析（温度 ×0.1，设定 ×1）。
--   实现方式与 3/4/5 表的 p → p_forward 一致：源点只采集，派生点 _up 占 2 个上行寄存器。
-- 只写命令（0/1/8）rw="w"：不参与主站轮询，只接受上位机写入。
-- 模块设置只映射 00#（6433）；每台热泵仍是自己的 00#，u2 地址靠 meter_index 偏移。
-- 热泵 9600/8N1，meta.port_override 绑定 u1 完整串口参数。
-- ------------------------------------------------------------
EPM_TABLES[2] = {
    meta = {
        protocol_version = "EPM_heat_pump_2.0.0", -- 仅说明：热泵点表
        slave_dev        = {1},                   -- 邦普控制器从站地址 1
        uplink_dev       = {[1] = 1},             -- 兜底：site_cfg.up_slave_addr 未配置时使用
        -- 四段上行区基址（PDU）：实际地址 = 区基址 + (meter_index-1)*100 + n_addr
        up_base = { ["do"] = 3200, ["di"] = 3200, ["ai"] = 0, ["ao"] = 1600 },
        -- 热泵 9600/8N1：选本点表时绑定 u1 串口参数（用户显式改过则以用户为准）
        port_override = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
        },
    },

    regs = {
        -- 以下注释按 meter_index=1 计算：PDU = up_base[zone] + n_addr；
        -- 5 位地址 = PDU + 区基址；meter_index=N 时 PDU 再整体 + (N-1)*100。
        -- ===== 机组状态（16 位状态字，按位解析交给上位机）=====
        { num = 1, tag = "unit_state", s_addr = 768, zone = "ai", n_addr = 0,
          reg_type = 4, reg_count = 1, data_type = "u16", scale_factor = 1, rw = "r" }, -- 机组状态 | 上行 PDU 0（5 位 30001）

        -- ===== 温度设定（下行 int16 整数℃；上行 Real，原值透传）=====
        { num = 2, tag = "cool_set_temp", s_addr = 6401,
          reg_type = 3, reg_count = 1, data_type = "i16", scale_factor = 1, rw = "rw" }, -- 制冷控制温度 | 仅采集，上行 PDU 1600（5 位 41601-41602）见 cool_set_temp_up
        { num = 3, tag = "heat_set_temp", s_addr = 6402,
          reg_type = 3, reg_count = 1, data_type = "i16", scale_factor = 1, rw = "rw" }, -- 制热控制温度 | 仅采集，上行 PDU 1602（5 位 41603-41604）见 heat_set_temp_up

        -- ===== 温度反馈（下行 int16，0.1℃；上行 Real，原值透传）=====
        { num = 4, tag = "ambient_temp", s_addr = 6195,
          reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 0.1, rw = "r" }, -- 环境温度 | 仅采集，上行 PDU 1（5 位 30002-30003）见 ambient_temp_up
        { num = 5, tag = "outlet_temp", s_addr = 1203,
          reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 0.1, rw = "r" }, -- 出水温度 | 仅采集，上行 PDU 3（5 位 30004-30005）见 outlet_temp_up
        { num = 6, tag = "return_temp", s_addr = 6197,
          reg_type = 4, reg_count = 1, data_type = "i16", scale_factor = 0.1, rw = "r" }, -- 回水温度 | 仅采集，上行 PDU 5（5 位 30006-30007）见 return_temp_up

        -- ===== 其它单寄存器点 =====
        { num = 7, tag = "run_mode", s_addr = 6400, zone = "ao", n_addr = 4,
          reg_type = 3, reg_count = 1, data_type = "u16", scale_factor = 1, rw = "rw" }, -- 设定模式 | 上行 PDU 1604（5 位 41605）
        { num = 8, tag = "defrost_comp_count", s_addr = 782, zone = "ai", n_addr = 7,
          reg_type = 4, reg_count = 1, data_type = "u16", scale_factor = 1, rw = "r" }, -- 正在除霜压机数 | 上行 PDU 7（5 位 30008）
        { num = 9, tag = "water_flow_switch", s_addr = 81, zone = "di", n_addr = 0,
          reg_type = 2, reg_count = 1, data_type = "bool", scale_factor = 1, rw = "r" }, -- 水流开关 | 上行 PDU 3200（5 位 13201）
        { num = 10, tag = "total_run_time", s_addr = 6178, zone = "ai", n_addr = 8,
          reg_type = 4, reg_count = 1, data_type = "u16", scale_factor = 1, rw = "r" }, -- 机组累计运行时间(h) | 上行 PDU 8（5 位 30009）
        { num = 11, tag = "comm_fault", s_addr = 1168, zone = "di", n_addr = 1,
          reg_type = 2, reg_count = 1, data_type = "bool", scale_factor = 1, rw = "r" }, -- 通讯故障 | 上行 PDU 3201（5 位 13202）

        -- ===== 只写命令（rw="w"，不参与主站轮询）=====
        { num = 12, tag = "power_on_cmd", s_addr = 0, zone = "do", n_addr = 0,
          reg_type = 1, reg_count = 1, data_type = "bool", scale_factor = 1, rw = "w" }, -- 启动命令 | 上行 PDU 3200（5 位 03201）
        { num = 13, tag = "power_off_cmd", s_addr = 1, zone = "do", n_addr = 1,
          reg_type = 1, reg_count = 1, data_type = "bool", scale_factor = 1, rw = "w" }, -- 停机命令 | 上行 PDU 3201（5 位 03202）
        { num = 14, tag = "reset_cmd", s_addr = 8, zone = "do", n_addr = 2,
          reg_type = 1, reg_count = 1, data_type = "bool", scale_factor = 1, rw = "w" }, -- 复位命令 | 上行 PDU 3202（5 位 03203）

        -- ===== 模块设置（00#，6433）=====
        { num = 15, tag = "module_setting", s_addr = 6433, zone = "ao", n_addr = 5,
          reg_type = 3, reg_count = 1, data_type = "u16", scale_factor = 1, rw = "rw" }, -- 00# 模块设置 | 上行 PDU 1605（5 位 41606）

        -- ===== 上行 Real 视图（下行 1 个 int16 → 上行 2 个 Real）=====
        -- 与 3/4/5 表的 p → p_forward 写法一致：源点只采集，派生点 _up 占 2 个上行寄存器。
        -- up_scale=1：网关不做倍率换算，上位机按 0.1（温度）/ 1（设定）解析。
        { num = 16, tag = "cool_set_temp_up", zone = "ao", n_addr = 0,
          reg_type = 3, reg_count = 2, data_type = "i16", up_type = "f32", up_scale = 1,
          scale_factor = 1, rw = "rw",
          calc = { from = "cool_set_temp", mode = "raw", max = 32767 } }, -- 制冷设定 → Real | 上行 PDU 1600（5 位 41601-41602，2 寄存器，可写）
        { num = 17, tag = "heat_set_temp_up", zone = "ao", n_addr = 2,
          reg_type = 3, reg_count = 2, data_type = "i16", up_type = "f32", up_scale = 1,
          scale_factor = 1, rw = "rw",
          calc = { from = "heat_set_temp", mode = "raw", max = 32767 } }, -- 制热设定 → Real | 上行 PDU 1602（5 位 41603-41604，2 寄存器，可写）
        { num = 18, tag = "ambient_temp_up", zone = "ai", n_addr = 1,
          reg_type = 4, reg_count = 2, data_type = "i16", up_type = "f32", up_scale = 1,
          scale_factor = 1, rw = "r",
          calc = { from = "ambient_temp", mode = "raw", max = 32767 } }, -- 环境温度 → Real | 上行 PDU 1（5 位 30002-30003，2 寄存器，只读）
        { num = 19, tag = "outlet_temp_up", zone = "ai", n_addr = 3,
          reg_type = 4, reg_count = 2, data_type = "i16", up_type = "f32", up_scale = 1,
          scale_factor = 1, rw = "r",
          calc = { from = "outlet_temp", mode = "raw", max = 32767 } }, -- 出水温度 → Real | 上行 PDU 3（5 位 30004-30005，2 寄存器，只读）
        { num = 20, tag = "return_temp_up", zone = "ai", n_addr = 5,
          reg_type = 4, reg_count = 2, data_type = "i16", up_type = "f32", up_scale = 1,
          scale_factor = 1, rw = "r",
          calc = { from = "return_temp", mode = "raw", max = 32767 } }, -- 回水温度 → Real | 上行 PDU 5（5 位 30006-30007，2 寄存器，只读）
    },
}

-- ------------------------------------------------------------
-- 3 号点表：西安智能电表（标准 Modbus RTU，只读 FC03）
-- ------------------------------------------------------------
-- 独立设备：dev_id / 上位机从站地址 = 1（电表出厂默认地址）
-- 电表只支持 FC03 读保持寄存器，所以所有点位 reg_type=3、rw="r"。
--
-- 采集范围：0x00~0x24 连续一次读（37 个寄存器）；PT/CT 单独读 0x27~0x28。
-- 下行原始值换算关系（现场抓包推定 PT=1、CT=80）：
--   电压  U = RX * PT * 0.1                 (V)
--   电流  I = RX * CT * 0.001               (A)
--   功率  P/Q/S = RX * PT * CT              (W / var / VA)
--   功率因数 PF = RX * 0.001
--   频率  F = RX * 0.01                     (Hz)
--   电能  = (高位 * 65536 + 低位) * 0.01 * PT * CT   (kWh / kvarh)
--
-- 上位机只要 4 个点，且要求 REAL(32 位浮点)、工程单位 kW / kWh：
--   规划地址 46401（PDU 6400）  正向有功电能 ← 0x1D~0x1E，×0.8   → f32 kWh
--   规划地址 46403（PDU 6402）  反向有功电能 ← 0x1F~0x20，×0.8   → f32 kWh
--   规划地址 46405（PDU 6404）  正向有功功率 ← P(0x07)>0，×0.08   → f32 kW
--   规划地址 46407（PDU 6406）  反向有功功率 ← P(0x07)<0 取绝对值，×0.08 → f32 kW
--   up_base = 6400，实际基址 = up_base + (meter_index - 1) * 100
--   电能上行倍率 = 0.01 × PT × CT = 0.8
--   功率上行倍率 = PT × CT / 1000 = 0.08（原始 W 转 kW）
-- 其余点位 n_addr 省略（只采集、不上行，MQTT 可见）。
-- 不映射 0x25 密码、0x26 通信地址、0x29 波特率等参数区，避免误读误写。
-- 电表只支持 9600/8N1，meta.port_override 绑定 u1 完整串口参数。
-- ------------------------------------------------------------
EPM_TABLES[3] = {
    meta = {
        protocol_version = "EPM_meter_2.0.0",   -- 仅说明：电表点表
        slave_dev        = {1},                 -- 电表从站地址 1
        uplink_dev       = {[1] = 1},           -- 上位机从站地址 = 1
        up_base          = 6400,                -- 上位机规划区起始（PDU 地址，对应 46401）
        -- 电表只支持 9600/8N1：选本点表时覆盖 u1 串口参数（不落盘）
        port_override    = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
        },
    },

    regs = {
        -- ===== 电压 / 电流（int，1 寄存器，仅采集）=====
        { num=1,  tag="ua",  s_addr=0x00, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相电压，×PT×0.1 V
        { num=2,  tag="ub",  s_addr=0x01, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相电压，×PT×0.1 V
        { num=3,  tag="uc",  s_addr=0x02, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相电压，×PT×0.1 V
        { num=4,  tag="ia",  s_addr=0x03, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相电流，×CT×0.001 A
        { num=5,  tag="ib",  s_addr=0x04, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相电流，×CT×0.001 A
        { num=6,  tag="ic",  s_addr=0x05, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相电流，×CT×0.001 A
        { num=7,  tag="in",  s_addr=0x06, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 中性线电流，×CT×0.001 A

        -- ===== 功率（int，可能为负，1 寄存器，仅采集）=====
        { num=8,  tag="p",   s_addr=0x07, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总有功功率，×PT×CT W（正=用电，负=倒送）
        { num=9,  tag="pa",  s_addr=0x08, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相有功功率，×PT×CT W
        { num=10, tag="pb",  s_addr=0x09, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相有功功率，×PT×CT W
        { num=11, tag="pc",  s_addr=0x0A, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相有功功率，×PT×CT W
        { num=12, tag="q",   s_addr=0x0B, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总无功功率，×PT×CT var
        { num=13, tag="qa",  s_addr=0x0C, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相无功功率，×PT×CT var
        { num=14, tag="qb",  s_addr=0x0D, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相无功功率，×PT×CT var
        { num=15, tag="qc",  s_addr=0x0E, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相无功功率，×PT×CT var
        { num=16, tag="s",   s_addr=0x0F, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总视在功率，×PT×CT VA
        { num=17, tag="sa",  s_addr=0x10, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相视在功率，×PT×CT VA
        { num=18, tag="sb",  s_addr=0x11, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相视在功率，×PT×CT VA
        { num=19, tag="sc",  s_addr=0x12, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相视在功率，×PT×CT VA

        -- ===== 功率因数（int，1 寄存器，仅采集）=====
        { num=20, tag="pf",  s_addr=0x13, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总功率因数，×0.001
        { num=21, tag="pfa", s_addr=0x14, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相功率因数，×0.001
        { num=22, tag="pfb", s_addr=0x15, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相功率因数，×0.001
        { num=23, tag="pfc", s_addr=0x16, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相功率因数，×0.001

        -- ===== 线电压（int，1 寄存器，仅采集）=====
        { num=24, tag="uab", s_addr=0x17, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- AB 线电压，×PT×0.1 V
        { num=25, tag="ubc", s_addr=0x18, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- BC 线电压，×PT×0.1 V
        { num=26, tag="uca", s_addr=0x19, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- CA 线电压，×PT×0.1 V

        -- ===== 频率（int，1 寄存器，仅采集）=====
        { num=27, tag="fa",  s_addr=0x1A, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相频率，×0.01 Hz
        { num=28, tag="fb",  s_addr=0x1B, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相频率，×0.01 Hz
        { num=29, tag="fc",  s_addr=0x1C, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相频率，×0.01 Hz

        -- ===== 电能（long，2 寄存器，高位在前）=====
        -- 前两个映射到上位机（REAL kWh）；无功电能仅采集
        { num=30, tag="energy_forward_active", s_addr=0x1D, n_addr=0, reg_type=3, reg_count=2,
          data_type="u32", up_type="f32", up_scale=0.8, scale_factor=1, rw="r" }, -- 正向有功总电能 → f32 kWh
        { num=31, tag="energy_reverse_active", s_addr=0x1F, n_addr=2, reg_type=3, reg_count=2,
          data_type="u32", up_type="f32", up_scale=0.8, scale_factor=1, rw="r" }, -- 反向有功总电能 → f32 kWh
        { num=32, tag="energy_forward_reactive", s_addr=0x21, reg_type=3, reg_count=2,
          data_type="u32", scale_factor=1, rw="r" }, -- 正向无功总电能，×0.01×PT×CT kvarh（仅采集）
        { num=33, tag="energy_reverse_reactive", s_addr=0x23, reg_type=3, reg_count=2,
          data_type="u32", scale_factor=1, rw="r" }, -- 反向无功总电能，×0.01×PT×CT kvarh（仅采集）

        -- ===== 倍率（int，1 寄存器，仅采集，供 MQTT / 调试核对）=====
        { num=34, tag="pt",  s_addr=0x27, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 电压倍率 PT
        { num=35, tag="ct",  s_addr=0x28, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 电流倍率 CT

        -- ===== 上位机映射（派生功率，REAL kW）=====
        { num=36, tag="p_forward", n_addr=4, reg_type=3, reg_count=2,
          data_type="u32", up_type="f32", up_scale=0.08, scale_factor=1, rw="r",
          calc = { from="p", mode="pos", max=32767 } }, -- 正向有功功率：P>0 取正 → f32 kW
        { num=37, tag="p_reverse", n_addr=6, reg_type=3, reg_count=2,
          data_type="u32", up_type="f32", up_scale=0.08, scale_factor=1, rw="r",
          calc = { from="p", mode="neg", max=32767 } }, -- 反向有功功率：P<0 取绝对值 → f32 kW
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
--   1. 全表只读（rw="r"）：波特率/通讯地址等可写参量均不开放，避免误写导致设备失联；
--      特殊命令 FE00H/FE01H（只写）不入点表。
--   2. 原值透传（调试阶段）：上行类型缺省 = data_type，倍率暂不启用。
--      上位机若按 Real 解析，调试期会看到原始字；以后要转换只需给对应点补
--      `up_type="f32"`（可选 `up_scale=0.01`），无需改动其它代码。
--   3. 上行映射（99 规划）：电表区基址 up_base = 6400，每台 +100（meter_index）。
--        偏移 0 → 正向有功电能   (0x000A，u32，×0.01 kWh)
--        偏移 2 → 反向有功电能   (0x0014，u32，×0.01 kWh)
--        偏移 4 → 正向有功功率   (由 0x0309 派生：正值部分)
--        偏移 6 → 反向有功功率   (由 0x0309 派生：负值取绝对值)
--      其余点位 n_addr 留空：只采集、不上行（MQTT 仍可见）。
--   4. 功率派生编码：每个功率点占 2 个寄存器，高字 0x0000，低字 bit15=0、低 15 位为幅值
--      （>32767 饱和）。正向/反向互斥，另一路输出 32 个 0。
--   5. 电能为 u32 高位在前（手册约定），与 master.lua / slave.lua 的 u32 处理一致。
--
-- 串口：电表 485 默认 2400bps。meta.port_override 绑定 u1 = 2400/8/N/1（不落盘）；
--       若该网关曾用 /s2 显式改过 u1 参数，则以用户值为准，需先恢复出厂或改回 2400。
-- ------------------------------------------------------------
EPM_TABLES[5] = {
    meta = {
        protocol_version = "EPM_dtsu6606csp_2.0.0", -- 仅说明：德力西 DTSU6606csp 导轨电表
        slave_dev        = {1},                     -- 电表从站地址 1（出厂默认）
        up_base          = 6400,                    -- 上行基址（4xxxx 46401 → PDU 6400）
        -- 电表 485 默认 2400bps：选本点表时绑定 u1 完整参数（不落盘）
        port_override    = {
            u1 = { baudrate = 2400, databits = 8, stopbits = 1, parity = "N" },
        },
    },

    regs = {
        -- ===== 上行映射 4 个点（99 规划：46401/46403/46405/46407 → PDU 6400~6407）=====
        { num=1, tag="energy_forward_active", s_addr=0x000A, n_addr=0, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 正向有功电能 → 偏移0
        { num=2, tag="energy_reverse_active", s_addr=0x0014, n_addr=2, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 反向有功电能 → 偏移2
        { num=3, tag="p",                     s_addr=0x0309, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总有功功率(有符号)，采集源点
        { num=4, tag="p_forward", n_addr=4, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r", -- 正向有功功率 → 偏移4
          calc = { from = "p", mode = "pos", max = 32767 } },
        { num=5, tag="p_reverse", n_addr=6, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r", -- 反向有功功率 → 偏移6
          calc = { from = "p", mode = "neg", max = 32767 } },

        -- ===== 以下 28 个点位仅采集、不上行（n_addr 留空）=====
        -- 电能类（u32，2 寄存器，高位在前，×0.01）
        { num=6,  tag="energy_combine_active",  s_addr=0x0000, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 当前组合有功总电能
        { num=7,  tag="energy_reactive",        s_addr=0x0186, reg_type=3, reg_count=2, data_type="u32", scale_factor=1, rw="r" }, -- 当前无功总电能

        -- 电参数类：0300H~0316H 连续 23 个寄存器，主站会合并成一次 03 读
        -- 电压（u16，×0.1 V）
        { num=8,  tag="ua",  s_addr=0x0300, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相电压
        { num=9,  tag="ub",  s_addr=0x0301, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相电压
        { num=10, tag="uc",  s_addr=0x0302, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相电压
        -- 电流（u16，×0.01 A）
        { num=11, tag="ia",  s_addr=0x0303, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相电流
        { num=12, tag="ib",  s_addr=0x0304, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相电流
        { num=13, tag="ic",  s_addr=0x0305, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相电流
        -- 瞬时有功功率（i16，×0.01 kW，反向为负）
        { num=14, tag="pa",  s_addr=0x0306, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相瞬时有功功率
        { num=15, tag="pb",  s_addr=0x0307, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相瞬时有功功率
        { num=16, tag="pc",  s_addr=0x0308, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相瞬时有功功率
        -- 瞬时无功功率（i16，×0.01 kvar，反向为负）
        { num=17, tag="qa",  s_addr=0x030A, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相瞬时无功功率
        { num=18, tag="qb",  s_addr=0x030B, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相瞬时无功功率
        { num=19, tag="qc",  s_addr=0x030C, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相瞬时无功功率
        { num=20, tag="q",   s_addr=0x030D, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总瞬时无功功率
        -- 瞬时视在功率（u16，×0.01 kVA）
        { num=21, tag="sa",  s_addr=0x030E, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- A 相瞬时视在功率
        { num=22, tag="sb",  s_addr=0x030F, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- B 相瞬时视在功率
        { num=23, tag="sc",  s_addr=0x0310, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- C 相瞬时视在功率
        { num=24, tag="s",   s_addr=0x0311, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 总瞬时视在功率
        -- 功率因数（i16，×0.001）
        { num=25, tag="pfa", s_addr=0x0312, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- A 相功率因数
        { num=26, tag="pfb", s_addr=0x0313, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- B 相功率因数
        { num=27, tag="pfc", s_addr=0x0314, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- C 相功率因数
        { num=28, tag="pf",  s_addr=0x0315, reg_type=3, reg_count=1, data_type="i16", scale_factor=1, rw="r" }, -- 总功率因数
        -- 频率（u16，×0.01 Hz）
        { num=29, tag="freq", s_addr=0x0316, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 频率

        -- 参变量类（0404H~0408H）：只读
        { num=30, tag="comm_baudrate", s_addr=0x0404, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 通信波特率(0=1200/1=2400/2=4800/3=9600)
        { num=31, tag="screen_time",   s_addr=0x0405, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 屏显时间(2~29s)
        { num=32, tag="comm_addr",     s_addr=0x0406, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 通讯地址(1~247)
        { num=33, tag="meter_const",   s_addr=0x0407, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 电表常数
        { num=34, tag="meter_status",  s_addr=0x0408, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 电表状态字

        -- 事件记录类
        { num=35, tag="max_demand",    s_addr=0x0600, reg_type=3, reg_count=1, data_type="u16", scale_factor=1, rw="r" }, -- 有功功率最大需量
    },
}

-- ============================================================
-- EHV：本机 4DI + 4DO，模拟一台"循环泵"（Modbus 从站 / MQTT 设备 id 固定 240）
-- ============================================================
-- 协议依据：_extra/20261123能量环-...点表.xlsx
--   「01-循环泵 (修改)」+「99-地址规划」
--   循环泵 DI 区起址 10001（PDU 0）、DO 区起址 00001（PDU 0）；
--   同类设备每台步进 100（meter_index，站点身份 /site_cfg.json，改后重启生效）。
--   实际上行地址 = 区基址 + (meter_index-1)*100 + n_addr（与表 2/3/4/5 同一套逻辑）。
--   每台只保留 3 个 DI + 1 个 DO；AI（频率反馈）/ AO（频率给定）暂不实现。
-- 下行：s_addr 仅作 store 内部缓存键，由 sampler 按 ch 读本机 GPIO 填充，与上行地址解耦。
-- ------------------------------------------------------------
TABLES.EHV = {
    meta = {
        protocol_version = "EHV_circulating_pump_1.0.0", -- 仅说明：EHV 模拟一台循环泵
        slave_dev = {240},   -- Modbus 从站地址 / MQTT 设备 id，硬编码 240
        -- 按区上行基址（PDU）：DI 区 10001 -> PDU 0，DO 区 00001 -> PDU 0
        up_base = { ["di"] = 0, ["do"] = 0 },
    },

    regs = {
        -- ===== DI：离散输入（reg_type=2，只读） =====
        { num=1, tag="run_state_fb", zone="di", n_addr=0, s_addr=600, reg_type=2, reg_count=1,
          data_type="bool", scale_factor=1, rw="r", ch=1 },   -- 运行反馈 | 10001+(N-1)*100
        { num=2, tag="fault_alarm", zone="di", n_addr=1, s_addr=601, reg_type=2, reg_count=1,
          data_type="bool", scale_factor=1, rw="r", ch=2 },   -- 故障反馈 | 10002+(N-1)*100
        { num=3, tag="onoff_src_stat", zone="di", n_addr=2, s_addr=602, reg_type=2, reg_count=1,
          data_type="bool", scale_factor=1, rw="r", ch=3 },   -- 就地/远控状态 | 10003+(N-1)*100

        -- ===== DO：线圈（reg_type=1，可读写） =====
        { num=4, tag="onoff_cmd", zone="do", n_addr=0, s_addr=800, reg_type=1, reg_count=1,
          data_type="bool", scale_factor=1, rw="rw", ch=1 },  -- 启停长指令（1=启动/0=停止）| 00001+(N-1)*100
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
