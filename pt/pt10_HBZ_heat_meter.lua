--[[
@module  pt10_HBZ_heat_meter
@summary 10 号点表：湖北庄新款热表，Modbus RTU FC03 只读

现场 U1 无应答时先查仪表菜单（《新款热表通讯协议》第 1~3 页）：
  M63  选择 MODBUS-RTU ONLY。手册说明默认支持 ASCII，未切换可能不响应 RTU 请求。
  M46  从站地址 1。
  M62  9600 波特，8 数据位，无校验，1 停止位（8N1）。
可用 MQTT 上位机抓 U1 原始帧，核对请求和应答。

第 3~5 页：REG 编号减 1 得到 PDU 地址，REAL4 低字在前，每字高字节在前。
REG119、113 直接读取净累计热量（GJ）、净累计流量（m³），无需再乘倍率。
REG3、1 为 GJ/h、m³/h，REG35、33 为回水、供水温度（℃）。
U2 沿用 4 号热表的 ABCD 字序与地址，每台偏移 100 个寄存器。
]]
return {
    meta = {
        protocol_name = "湖北庄新款热表",
        protocol_version = "EPM_hubeizhuang_heat_meter_1.0.0",
        slave_dev = { 1 },
        up_dev_id = 1,
        up_base = 4800,
        port_override = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" },
        },
    },
    points = {
        { id = "heat_net", label = "累计热量",
          downlink = { dev = 1, fc = 3, addr = 0x76, type = "f32", order = "CDAB", rw = "r" },
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "r" } } },
        { id = "heat_flow", label = "瞬时热量",
          downlink = { dev = 1, fc = 3, addr = 0x02, type = "f32", order = "CDAB", rw = "r" },
          views = { { reg_type = 3, addr = 2, type = "f32", dir = "r" } } },
        { id = "flow_net", label = "累计流量",
          downlink = { dev = 1, fc = 3, addr = 0x70, type = "f32", order = "CDAB", rw = "r" },
          views = { { reg_type = 3, addr = 4, type = "f32", dir = "r" } } },
        { id = "flow", label = "瞬时流量",
          downlink = { dev = 1, fc = 3, addr = 0x00, type = "f32", order = "CDAB", rw = "r" },
          views = { { reg_type = 3, addr = 6, type = "f32", dir = "r" } } },
        { id = "temp_return", label = "回水温度",
          downlink = { dev = 1, fc = 3, addr = 0x22, type = "f32", order = "CDAB", rw = "r" },
          views = { { reg_type = 3, addr = 8, type = "f32", dir = "r" } } },
        { id = "temp_supply", label = "供水温度",
          downlink = { dev = 1, fc = 3, addr = 0x20, type = "f32", order = "CDAB", rw = "r" },
          views = { { reg_type = 3, addr = 10, type = "f32", dir = "r" } } },
    },
}
