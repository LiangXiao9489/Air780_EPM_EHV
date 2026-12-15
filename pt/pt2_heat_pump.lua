--[[
@module  pt2_heat_pump
@summary 2 号点表（新格式）：邦普热泵定频机，20 个点位
@version 1.0
@date    2026.12.11

下行（u1，对邦普控制器，9600 8N1）：
  FC04 输入寄存器：768(状态) 1203(出水温) 6195(环境温) 6197(回水温) 782(除霜压机数) 6178(运行时间)
  FC03 保持寄存器：6400(模式) 6401(制冷设定) 6402(制热设定) 6433(模块设置)
  FC02 离散输入：  81(水流开关) 1168(通讯故障)
  FC05 线圈（只写命令）：0(启动) 1(停机) 8(复位)

上行（u2，对上位机）四段区，PDU = 区基址 + (meter_index-1)*100 + 视图中 addr：
  do(FC01) 基址 3200：0 启动 / 1 停机 / 2 复位（只写）
  di(FC02) 基址 3200：0 水流开关 / 1 通讯故障
  ai(FC04) 基址 0   ：0 状态字 / 1 环境温 f32 / 3 出水温 f32 / 5 回水温 f32 / 7 除霜压机数 / 8 运行时间
  ao(FC03) 基址 1600：0 制冷设定 f32(可写) / 2 制热设定 f32(可写) / 4 模式 / 5 模块设置

5 个"下行 1 个 i16 → 上行 2 个 Real"点位（temperature 系列）：
  from = 源点，identity（可逆），视图 type=f32，网关不做倍率换算，
  上行写回时四舍五入成 int16 写下行（越界回 0x03），与旧表行为一致。
]]
return {
    meta = {
        protocol_version = "EPM_heat_pump_2.0.0",
        slave_dev        = { 1 },
        up_dev_id        = 1,                 -- MQTT 报文 d 的 key（与下行从机地址解耦）
        up_base          = { ["do"] = 3200, ["di"] = 3200, ["ai"] = 0, ["ao"] = 1600 },
        port_override    = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
        },
    },

    points = {
        -- ===== 机组状态（状态字按位解析交给上位机）=====
        { id = "unit_state",
          downlink = { dev = 1, fc = 4, addr = 768, type = "u16", rw = "r" },
          views = { { reg_type = 4, addr = 0, type = "u16", dir = "r" } } },   -- 上行 PDU 0

        -- ===== 温度设定（下行 i16 整数℃，上行 Real 原值透传）=====
        { id = "cool_set_temp",
          downlink = { dev = 1, fc = 3, addr = 6401, type = "i16", rw = "rw" } }, -- 制冷控制温度（仅采集）
        { id = "heat_set_temp",
          downlink = { dev = 1, fc = 3, addr = 6402, type = "i16", rw = "rw" } }, -- 制热控制温度（仅采集）

        -- ===== 温度反馈（下行 i16，0.1℃；上行 Real 原值透传）=====
        { id = "ambient_temp",
          downlink = { dev = 1, fc = 4, addr = 6195, type = "i16", rw = "r" } }, -- 环境温度（仅采集）
        { id = "outlet_temp",
          downlink = { dev = 1, fc = 4, addr = 1203, type = "i16", rw = "r" } }, -- 出水温度（仅采集）
        { id = "return_temp",
          downlink = { dev = 1, fc = 4, addr = 6197, type = "i16", rw = "r" } }, -- 回水温度（仅采集）

        -- ===== 其它单寄存器点 =====
        { id = "run_mode",
          downlink = { dev = 1, fc = 3, addr = 6400, type = "u16", rw = "rw" },
          views = { { reg_type = 3, addr = 4, type = "u16", dir = "rw" } } },   -- 设定模式，上行 PDU 1604

        { id = "defrost_comp_count",
          downlink = { dev = 1, fc = 4, addr = 782, type = "u16", rw = "r" },
          views = { { reg_type = 4, addr = 7, type = "u16", dir = "r" } } },    -- 正在除霜压机数，上行 PDU 7

        { id = "water_flow_switch",
          downlink = { dev = 1, fc = 2, addr = 81, type = "bool", rw = "r" },
          views = { { reg_type = 2, addr = 0, type = "bool", dir = "r" } } },   -- 水流开关，上行 PDU 3200

        { id = "total_run_time",
          downlink = { dev = 1, fc = 4, addr = 6178, type = "u16", rw = "r" },
          views = { { reg_type = 4, addr = 8, type = "u16", dir = "r" } } },    -- 累计运行时间(h)，上行 PDU 8

        { id = "comm_fault",
          downlink = { dev = 1, fc = 2, addr = 1168, type = "bool", rw = "r" },
          views = { { reg_type = 2, addr = 1, type = "bool", dir = "r" } } },   -- 通讯故障，上行 PDU 3201

        -- ===== 只写命令（不参与轮询，读回 0x02）=====
        { id = "power_on_cmd",
          downlink = { dev = 1, fc = 5, addr = 0, type = "bool", rw = "w" },
          views = { { reg_type = 1, addr = 0, type = "bool", dir = "w" } } },   -- 启动，上行 PDU 3200
        { id = "power_off_cmd",
          downlink = { dev = 1, fc = 5, addr = 1, type = "bool", rw = "w" },
          views = { { reg_type = 1, addr = 1, type = "bool", dir = "w" } } },   -- 停机，上行 PDU 3201
        { id = "reset_cmd",
          downlink = { dev = 1, fc = 5, addr = 8, type = "bool", rw = "w" },
          views = { { reg_type = 1, addr = 2, type = "bool", dir = "w" } } },   -- 复位，上行 PDU 3202

        -- ===== 模块设置（00#，6433）=====
        { id = "module_setting",
          downlink = { dev = 1, fc = 3, addr = 6433, type = "u16", rw = "rw" },
          views = { { reg_type = 3, addr = 5, type = "u16", dir = "rw" } } },   -- 上行 PDU 1605

        -- ===== 上行 Real 视图（下行 i16 → 上行 f32，可逆）=====
        { id = "cool_set_temp_up", from = "cool_set_temp",
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "rw" } } },   -- 制冷设定，上行 PDU 1600（2 寄存器）
        { id = "heat_set_temp_up", from = "heat_set_temp",
          views = { { reg_type = 3, addr = 2, type = "f32", dir = "rw" } } },   -- 制热设定，上行 PDU 1602（2 寄存器）
        { id = "ambient_temp_up", from = "ambient_temp",
          views = { { reg_type = 4, addr = 1, type = "f32", dir = "r" } } },    -- 环境温度，上行 PDU 1（2 寄存器）
        { id = "outlet_temp_up", from = "outlet_temp",
          views = { { reg_type = 4, addr = 3, type = "f32", dir = "r" } } },    -- 出水温度，上行 PDU 3（2 寄存器）
        { id = "return_temp_up", from = "return_temp",
          views = { { reg_type = 4, addr = 5, type = "f32", dir = "r" } } },    -- 回水温度，上行 PDU 5（2 寄存器）
    },
}
