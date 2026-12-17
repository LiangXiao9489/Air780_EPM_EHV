--[[
@module  pt1_ehv_pump
@summary 1 号点表（新格式）：EHV 一台"循环泵" = 本机 3DI/1DO + 1 台 CM530H 变频器
@version 2.0
@date    2026.12.17
@usage
编号约定（全局唯一，与板型绑定）：
  1 号 = EHV 专用（本机 local_gpio + u1 轮询 modbus_rtu，只能在 EHV 上加载）
  2~99 = EPM 专用（modbus_rtu 转 modbus_rtu，按现场从机型号各占一号）
  号段可以不连续（例如以后直接加 99 号），main.lua 里加一个 elseif 分支即可，
  未识别的编号一律进入保活模式（业务不启动，网络/MQTT/OTA 保持在线）。

协议依据：_extra/20261123能量环-...点表.xlsx
  「01-循环泵 (修改)」+「99-地址规划」
  上位机看到的是**一台设备**（唯一从站地址 240），内部由两个值源拼成：
    * 本机 GPIO（local_gpio）：3 路 DI + 1 路 DO，由 sampler 读、local_gpio writer 写
    * 变频器（modbus_rtu）：u1 轮询 0x1002、写 0x9000，与 EPM 的 pt7 完全同源

上行视图（四区互不冲突：reg_type 不同，地址可复用）：
  DI 3 点：reg_type=2（离散输入），PDU 0/1/2   → 10001/10002/10003
  DO 1 点：reg_type=1（线圈），    PDU 0       → 00001
  AI 1 点：reg_type=4（输入寄存器），PDU 3200 → 33201
  AO 1 点：reg_type=3（保持寄存器），PDU 0     → 40001
  同类设备每台步进 100（meter_index，站点配置，改后重启生效）：
  实际上行地址 = 区基址 + (meter_index-1)*stride + 台内偏移

下行设备号：
  local_gpio 的 dev = 240 仅为本机 IO 的内部标签（不参与 MQTT、不参与 485）
  modbus_rtu 的 dev = 1   是 CM530H 的真实从站地址，与 240 完全独立
  MQTT 报文 d 的 key 恒为 up_dev_id = 1（一网关一设备）

注意事项：
  * u1 串口由 meta.port_override 绑成 9600 8N2（CM530H F8-01 出厂值）。
    换表时整组参数落盘；之后现场手动改 u1_* 会保留，下次换表才被再次覆盖。
  * 上位机写频率给定必须 FC10 一次写 2 个寄存器（f32 长度）；
    用 FC06 只写 1 个寄存器会因视图未整段覆盖而返回 0x02。
  * 频率给定已开放回读（dir=rw），会新增一个 0x9000 的轮询块；
    若现场变频器实测 0x9000 不可读，该点每轮报 0x0B，不影响 0x1002 频率反馈。
  * 远程调频需现场把 F0-06（主频率源）设为 7（通信给定）。
  * 建议现场 F8-04（通讯超时）保持 0（无效）：非 0 时通讯超时会报 Err27 停机。
  * MQTT 侧的点值一律是变频器原始单位（0.01Hz），不经过上行视图 conv：
      freq_fb 上报 5000 表示 50.00Hz；MQTT 下发 freq_sp 也要填 0.01Hz（4500 = 45.00Hz）。
    只有 Modbus 上行视图（33201 / 40001）做了 ×0.01 换算，两套单位不要混用。
]]
return {
    meta = {
        protocol_version = "EHV_circulating_pump_2.0.0", -- 仅说明
        slave_dev        = { 1, 240 },                  -- 1=变频器地址，240=本机 IO 标签（仅文档）
        up_dev_id        = 1,                           -- MQTT 报文 d 的 key（一网关一设备，恒为 1）
        up_slave_addr    = 240,                         -- 上位机访问网关的从站地址默认值（站点配置可覆盖）
        up_base          = { ["di"] = 0, ["do"] = 0,
                             ["ai"] = 3200, ["ao"] = 0 },
        stride           = 100,
        port_override    = {
            u1 = { baudrate = 9600, databits = 8, stopbits = 2, parity = "N" },
        },
    },

    points = {
        -- ===== DI：离散输入（本机 GPIO，只读） =====
        -- 本表有 2 个不同下行 dev（240 本机 / 1 变频器），按 rule16 逐点声明
        -- up_dev_id = 1：两种值源在 MQTT 上仍是同一台设备
        { id = "run_state_fb",     -- 运行反馈 | 10001+(N-1)*100
          up_dev_id = 1,
          downlink = { kind = "local_gpio", dev = 240, ch = 1, type = "bool", rw = "r" },
          views    = { { reg_type = 2, addr = 0, type = "bool", dir = "r" } } },

        { id = "fault_alarm",      -- 故障反馈 | 10002+(N-1)*100
          up_dev_id = 1,
          downlink = { kind = "local_gpio", dev = 240, ch = 2, type = "bool", rw = "r" },
          views    = { { reg_type = 2, addr = 1, type = "bool", dir = "r" } } },

        { id = "onoff_src_stat",   -- 就地/远控状态 | 10003+(N-1)*100
          up_dev_id = 1,
          downlink = { kind = "local_gpio", dev = 240, ch = 3, type = "bool", rw = "r" },
          views    = { { reg_type = 2, addr = 2, type = "bool", dir = "r" } } },

        -- ===== DO：线圈（本机 GPIO，可读写） =====
        { id = "onoff_cmd",        -- 启停长指令（1=启动/0=停止）| 00001+(N-1)*100
          up_dev_id = 1,
          downlink = { kind = "local_gpio", dev = 240, ch = 1, type = "bool", rw = "rw" },
          views    = { { reg_type = 1, addr = 0, type = "bool", dir = "rw" } } },

        -- ===== 频率反馈：CM530H 0x1002 → 上行 33201（输入寄存器 3200）=====
        { id = "freq_fb",          -- 运行频率 0.01Hz，f32 上行
          up_dev_id = 1,
          downlink = { dev = 1, fc = 3, addr = 0x1002, type = "u16", rw = "r" },
          views    = { { reg_type = 4, addr = 0, type = "f32", dir = "r",
                         conv = { k = 0.01 } } } },

        -- ===== 频率给定：CM530H 0x9000 → 上行 40001（保持寄存器 0）=====
        { id = "freq_sp",          -- 通讯设定频率 0.01Hz，可写可回读
          up_dev_id = 1,
          downlink = { dev = 1, fc = 3, addr = 0x9000, type = "u16", rw = "rw" },
          views    = { { reg_type = 3, addr = 0, type = "f32", dir = "rw",
                         conv = { k = 0.01 } } } },
    },
}

--[[
========================= 点位对照表 =========================
点位              位源            下行                              上行（规约）                     方向
run_state_fb      DI1 (GPIO36)    local_gpio ch=1                  离散输入 0（10001），bool         只读
fault_alarm       DI2 (GPIO37)    local_gpio ch=2                  离散输入 1（10002），bool         只读
onoff_src_stat    DI3 (GPIO38)    local_gpio ch=3                  离散输入 2（10003），bool         只读
onoff_cmd         DO1 (GPIO21)    local_gpio ch=1                  线圈 0（00001），bool             读写
freq_fb           CM530H          FC03 0x1002 运行频率 u16 0.01Hz  输入寄存器 3200（33201），f32    只读
freq_sp           CM530H          FC06 0x9000 设定频率 u16 0.01Hz  保持寄存器 0（40001），f32       读写

轮询开销：每轮 2 个地址块（0x1002 与 0x9000 各 1 个寄存器，不相邻不合并）。
]]
