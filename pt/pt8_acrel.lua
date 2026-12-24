--[[
@module  pt8_acrel
@summary 8 号点表（新格式）：安科瑞三相多功能电能表，只暴露上位机需要的 1 个电量
@version 1.0
@date    2026.12.21

接口来源：
  * 下行寄存器表：厂家说明书表 7 通讯地址表（03H 读多寄存器 / 10H 写多寄存器）
  * 上行映射：_extra/20261123 设备点位表「12-电能表」第 1 点
    电表正向有功电能_KT_1 → 新 Modbus 地址 46401（= 保持寄存器 PDU 6400）

下行（u1，对电表，9600 8N1，从站地址 59）：
  0x0000~0x0001 当前组合有功总电能  u32 0.01kWh  FC03 只读
                ↑ 手册原名「组合有功总电能」。已与厂家确认：本工程按
                  「正向有功电能」使用，切勿照手册改成 0x000A。
  0x008D        电压变比 PT          u16          FC03 只读（内部点，不对外开放）
  0x008E        电流变比 CT          u16          FC03 只读（内部点，不对外开放）

上行（u2，对上位机）：
  保持寄存器 6400（规约 46401）f32 kWh 只读
    值 = 原始值 × 0.01 × PT × CT
    手册算例：E = 1234 × 0.01 × 10 × 20 = 2468.00 kWh

换算分工（策略只做变比，视图只做单位）：
  strategies/scale_ptct.lua  → × PT × CT（运行期读 0x008D / 0x008E）
  视图 conv.k = 0.01          → 0.01kWh/LSB → kWh

异常语义（宁可报错不给错数）：
  * PT/CT 未采集完（上电首轮未完成）→ 0x06 从站忙
  * PT/CT 采集失败（超时/CRC/从机异常）→ 0x0B 目标无响应
  * PT/CT 读到 0（现场未设置变比）→ 0x0B，绝不按 1 静默兜底
  * 上位机写 46401 → 0x02（只读视图）

注意事项：
  * PT/CT 两个寄存器地址连续，collector 会合并成 1 块读，
    因此每轮共 3 次问答（0x0000、0x008D、0x016A）。
  * pt_ratio / ct_ratio / energy_forward_raw 是内部采集点，没有上行视图；
    但 MQTT 上报按「全部点位」遍历（与 3 号表的 p 一致），
    MQTT 原始电量按 kWh 返回，另报总有功功率（kW）。
  * 一台网关只加载一张点表，本表与 3/5 号表的 up_base 同为 6400 不冲突；
    同一总线上多台同型号电表靠 site_cfg.meter_index 错开上行地址
    （电表2 → 46501，电表3 → 46601，电表4 → 46701），下行从站地址仍固定 59，
    由现场在表上改通讯地址，网关不改。
  * 串口 9600/8/N/1 与 pt3、pt5 一致；换表时 port_override 整组覆盖现场手改值。
]]
return {
    meta = {
        protocol_version = "EPM_acrel_1.1.0",
        slave_dev        = { 59 },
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
        -- ===== 内部采集：组合有功总电能 0x0000（u32，高字在前，0.01kWh）=====
        { id = "energy_forward_raw", mqtt_conv = { k = 0.01 },
          downlink = { dev = 59, fc = 3, addr = 0x0000, type = "u32", order = "ABCD", rw = "r" } },

        -- ===== 内部采集：变比 0x008D / 0x008E（u16，地址连续会自动合并成一块）=====
        { id = "pt_ratio",
          downlink = { dev = 59, fc = 3, addr = 0x008D, type = "u16", rw = "r" } },
        { id = "ct_ratio",
          downlink = { dev = 59, fc = 3, addr = 0x008E, type = "u16", rw = "r" } },

        -- ===== 唯一上行点：正向有功电能 → 保持寄存器 6400（规约 46401）=====
        { id = "energy_forward_active",
          from = "energy_forward_raw", strategy = "scale_ptct",
          args = { pt = "pt_ratio", ct = "ct_ratio" },
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "r", conv = { k = 0.01 } } } },

        -- 手册表 7：二次侧有符号功率，MQTT 以一次侧 kW 上报，不设 U2 视图。
        { id = "power_active_total", label = "总有功功率",
          downlink = { dev = 59, fc = 3, addr = 0x016A, type = "i32", order = "ABCD", rw = "r" },
          mqtt_conv = { k = 0.001, pt = "pt_ratio", ct = "ct_ratio" } },
    },
}

--[[
========================= 点位对照表 =========================
点位                    下行（设备）                                上行（上位机）              方向
energy_forward_raw      FC03 0x0000~0x0001 组合有功总电能 u32 ——      无（内部点）               只读
pt_ratio                FC03 0x008D 电压变比 PT u16        ——          无（内部点）               只读
ct_ratio                FC03 0x008E 电流变比 CT u16        ——          无（内部点）               只读
energy_forward_active   ——（由 energy_forward_raw 派生）               保持寄存器 6400，f32        只读
                        × PT × CT，再 ×0.01 → kWh                    （规约 46401）

power_active_total      FC03 0x016A~0x016B 总有功功率 i32  ——          无（仅 MQTT）             只读

========================= 现场核对清单 =========================
1. 表上通讯地址设 59、波特率 9600、校验 None、停止位 1（8N1）。
2. 若该表带 PT/CT 互感器，必须在表内正确设置 008DH/008EH 的变比；
   变比寄存器读到 0 时网关会让 46401 返回 0x0B（不做按 1 兜底）。
3. 多台同型号电表挂同一总线：现场改每台表的通讯地址（不能都用 59），
   网关侧只改 meter_index 让上行地址错开到 46501/46601/46701。
4. 46401 为只读，上位机写该地址返回 0x02。
]]
