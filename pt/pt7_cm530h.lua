--[[
@module  pt7_cm530h
@summary 7 号点表（新格式）：日业 CM530H 变频器，只暴露上位机需要的 2 个参数
@version 1.0
@date    2026.12.15

下行（u1，对变频器，9600 8N2，从站地址 1）：
  0x1002 运行频率        u16 0.01Hz  FC03 只读 —— 唯一参与轮询的点
  0x9000 通讯设定频率    u16 0.01Hz  FC06 只写 —— 只写点，不轮询

上行（u2，对上位机），取上位机「新Modbus地址（规约）」列：
  33201 → 输入寄存器区（up_base.ai = 3200 + offset 0）频率反馈 f32，只读
  40001 → 保持寄存器区（up_base.ao =    0 + offset 0）频率给定 f32，只写

读写方向（与上位机协议总表一致）：
  频率反馈 = AI / 读；频率给定 = AO / 写。
  因为给定是只写点，上行视图 dir="w"、下行 rw="w"，
  既不参与轮询、也不占采集寄存器，每轮只读 0x1002 一个寄存器（1 个地址块）。

注意事项：
  * 上位机写频率给定必须用 FC10 一次写 2 个寄存器（f32 长度）；
    用 FC06 只写 1 个寄存器会因视图未整段覆盖而返回 0x02。
  * 上位机读频率给定地址（保持寄存器 0）属只写视图，返回 0x02；
    若以后需要回读给定值，把该点 views.dir 与 downlink.rw 一并改成 "rw"，
    届时会新增一个 0x9000 的轮询块。
  * 远程调频需现场把 F0-06（主频率源）设为 7（通信给定）；
    只做监测则无需改动。
  * 串口 8N2 是 CM530H 手册 F8-01 出厂值（0），与 pt2~pt6 的 8N1 不同；
    若现场已改为 8N1，需把 port_override 的 stopbits 改回 1。
  * 建议现场 F8-04（通讯超时）保持 0（无效）：非 0 时通讯超时会报 Err27 停机。
]]
return {
    meta = {
        protocol_version = "EPM_cm530h_1.0.0",
        slave_dev        = { 1 },
        up_dev_id        = 1,                 -- MQTT 报文 d 的 key（与下行从机地址解耦）
        up_base          = { ["ai"] = 3200, ["ao"] = 0 },
        stride           = 100,
        port_override    = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 2, parity = "N" },
        },
    },

    points = {
        -- ===== 频率反馈：运行频率 0x1002 → 上行 33201（输入寄存器 3200）=====
        { id = "freq_fb",
          downlink = { dev = 1, fc = 3, addr = 0x1002, type = "u16", rw = "r" },
          views = { { reg_type = 4, addr = 0, type = "f32", dir = "r",
                      conv = { k = 0.01 } } } },

        -- ===== 频率给定：通讯设定 0x9000 → 上行 40001（保持寄存器 0，只写）=====
        { id = "freq_sp",
          downlink = { dev = 1, fc = 3, addr = 0x9000, type = "u16", rw = "w" },
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "w",
                      conv = { k = 0.01 } } } },
    },
}
