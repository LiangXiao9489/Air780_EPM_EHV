--[[
@module  pt9_huanyu
@summary 9 号点表（新格式）：环宇电气数显表（三相多功能电表），FC03 只读，PT/CT 动态变比
@version 1.0
@date    2026.12.22

接口来源：
  * 下行寄存器表：厂家《环宇电气数显表通讯规约 V1.2》附录一「表4.2 功能码 03H 所映射的数据区」
  * 上行映射：_extra/20261123 设备点位表「12-电能表」每台 4 点
    46401 正向有功电能 / 46403 反向有功电能 / 46405 正向有功功率 / 46407 反向有功功率

下行（u1，对电表，9600 8N1，从站地址 1，每轮 3 块共 7 个寄存器）：
  0x07        合相有功功率 P     i16   W       P=Pa+Pb+Pc、Px=RX*PT*CT（派生源，正=用电 / 负=倒送）
  0x1F~0x20   正有功电能 +kwh    u32   0.01kWh 地址与反向电能连续，会合并成一块 4 字
  0x21~0x22   反有功电能 -kwh    u32   0.01kWh
  0x29        电压变比 PT        u16           （内部点，不对外开放）
  0x2A        电流变比 CT        u16           （内部点，不对外开放）

上行（u2，对上位机）：up_base=6400（+ (meter_index-1)*100），4 个视图，均 f32 只读
  +0 正向有功电能 energy_forward_active   kWh
  +2 反向有功电能 energy_reverse_active   kWh
  +4 正向有功功率 p_forward               kW（由 p 的正值派生）
  +6 反向有功功率 p_reverse               kW（由 p 的负值取绝对值派生）

换算分工（与 3/5/8 号表的差别，务必注意）：
  * 3/5/8 号表把单位换算放在视图 conv.k 上，MQTT 报的是原始单位；
    本表按现场要求「MQTT 与上位机同单位」，把单位换算放进策略 signed_ptct：
      策略 = 符号拆分（原始单位饱和）→ × PT × CT → × k
      电能 k=0.01（0.01kWh→kWh）    功率 k=0.001（W→kW）
    因此视图 conv 留空（schema 补 k=1），MQTT 与上位机拿到的都是 kW / kWh。
  * 变比运行期读 0x29/0x2A，现场换互感器只需在表内设置，不必重烧固件。

异常语义（宁可报错不给错数）：
  * 变比未采集（上电首轮未完成）      → 0x06 从站忙
  * 变比采集失败（超时/CRC/从机异常）  → 0x0B 目标无响应
  * 变比读到 0（现场未设置）          → 0x0B，绝不按 1 静默兜底
  * 上位机写 46401/46403/46405/46407  → 0x02（只读视图）

现场注意：
  * 表上通讯地址设 1、9600、8N1；多台同型号表挂同一总线时现场改表内地址，
    网关侧只改 meter_index 让上行地址错开到 46501/46601/46701…
  * pt_ratio / ct_ratio / energy_forward_raw / energy_reverse_raw / p 是内部采集点，
    无上行视图，但 MQTT 按「全部点位」上报，上位机多收到的 tag 按协议总表忽略即可。
]]
return {
    meta = {
        protocol_version = "EPM_huanyu_1.0.0",
        slave_dev        = { 1 },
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
        -- ===== 派生源：合相有功功率 0x07（i16，单位 W，正=用电 / 负=倒送）=====
        { id = "p",
          downlink = { dev = 1, fc = 3, addr = 0x07, type = "i16", rw = "r" } },

        -- ===== 电能原值（u32，2 寄存器，高字在前，0.01kWh）=====
        { id = "energy_forward_raw",
          downlink = { dev = 1, fc = 3, addr = 0x1F, type = "u32", order = "ABCD", rw = "r" } },
        { id = "energy_reverse_raw",
          downlink = { dev = 1, fc = 3, addr = 0x21, type = "u32", order = "ABCD", rw = "r" } },

        -- ===== 变比 0x29 / 0x2A（u16，地址连续会自动合并成一块）=====
        { id = "pt_ratio",
          downlink = { dev = 1, fc = 3, addr = 0x29, type = "u16", rw = "r" } },
        { id = "ct_ratio",
          downlink = { dev = 1, fc = 3, addr = 0x2A, type = "u16", rw = "r" } },

        -- ===== 上位机映射 4 点（单位换算已在策略内完成，视图只做透传）=====
        { id = "energy_forward_active",
          from = "energy_forward_raw", strategy = "signed_ptct",
          args = { pt = "pt_ratio", ct = "ct_ratio", k = 0.01 },
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "r" } } },   -- 正向有功电能 kWh

        { id = "energy_reverse_active",
          from = "energy_reverse_raw", strategy = "signed_ptct",
          args = { pt = "pt_ratio", ct = "ct_ratio", k = 0.01 },
          views = { { reg_type = 3, addr = 2, type = "f32", dir = "r" } } },   -- 反向有功电能 kWh

        { id = "p_forward",
          from = "p", strategy = "signed_ptct",
          args = { mode = "pos", max = 32767, pt = "pt_ratio", ct = "ct_ratio", k = 0.001 },
          views = { { reg_type = 3, addr = 4, type = "f32", dir = "r" } } },   -- 正向有功功率 kW

        { id = "p_reverse",
          from = "p", strategy = "signed_ptct",
          args = { mode = "neg", max = 32767, pt = "pt_ratio", ct = "ct_ratio", k = 0.001 },
          views = { { reg_type = 3, addr = 6, type = "f32", dir = "r" } } },   -- 反向有功功率 kW
    },
}

--[[
========================= 点位对照表 =========================
点位                    下行（设备）                        上行（上位机）            方向
p                       FC03 0x07 合相有功功率 i16 W        ——（派生源）              只读
energy_forward_raw      FC03 0x1F~0x20 正有功电能 u32       ——（内部点）              只读
energy_reverse_raw      FC03 0x21~0x22 反有功电能 u32       ——（内部点）              只读
pt_ratio                FC03 0x29 电压变比 PT u16           ——（内部点）              只读
ct_ratio                FC03 0x2A 电流变比 CT u16           ——（内部点）              只读
energy_forward_active   ——（raw × PT × CT × 0.01）          保持寄存器 6400 f32 kWh   只读
energy_reverse_active   ——（raw × PT × CT × 0.01）          保持寄存器 6402 f32 kWh   只读
p_forward               ——（p>0 取幅值 × PT × CT ×0.001）   保持寄存器 6404 f32 kW    只读
p_reverse               ——（p<0 取幅值 × PT × CT ×0.001）   保持寄存器 6406 f32 kW    只读

轮询开销：每轮 3 块 —— 0x07(1字) + 0x1F~0x22(4字，正/反电能合并) + 0x29~0x2A(2字，PT/CT 合并)。
]]
