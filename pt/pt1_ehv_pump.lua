--[[
@module  pt1_ehv_pump
@summary 1 号点表（新格式）：EHV 本机 4DI/4DO，模拟一台"循环泵"
@version 1.0
@date    2026.12.12
@usage
编号约定（全局唯一，与板型绑定）：
  1 号 = EHV 专用（本机 local_gpio，只能在 EHV 上加载）
  2~99 = EPM 专用（modbus_rtu 转 modbus_rtu，按现场从机型号各占一号）
  号段可以不连续（例如以后直接加 99 号），main.lua 里加一个 elseif 分支即可，
  未识别的编号一律进入保活模式（业务不启动，网络/MQTT/OTA 保持在线）。

协议依据：_extra/20261123能量环-...点表.xlsx
  「01-循环泵 (修改)」+「99-地址规划」
  DI 区起址 10001（PDU 0）、DO 区起址 00001（PDU 0）；
  同类设备每台步进 100（meter_index，站点身份 /site_cfg.json，改后重启生效）。
  实际上行地址 = 区基址 + (meter_index-1)*stride + 台内偏移

与 EPM 的 2~99 号表（modbus_rtu）的唯一差别：
  下行不走 485 轮询，而是本机 GPIO —— downlink.kind = "local_gpio"
    ch      ：通道号（DI 取 di.get(ch)，DO 取 do.get/set(ch)，均为 1 基）
    dev     ：本机 IO 的内部设备标签，固定 240（不参与 MQTT，见下面 up_dev_id）
    type    ：bool（一个 GPIO 通道 = 1 位）
  采集由 sampler 读本机 GPIO 后调用 collector 写入缓存，写入由 main 注册的
  local_gpio writer 落到 do.set，其余管线（上行视图 / MQTT / 上报）与 EPM 完全相同。

上行视图：
  DI 3 点：reg_type=2（离散输入），PDU 0/1/2
  DO 1 点：reg_type=1（线圈），PDU 0，可读写（上位机 FC05/FC0F、MQTT 均可写）
]]
return {
    meta = {
        protocol_version = "EHV_circulating_pump_1.0.0", -- 仅说明
        slave_dev        = { 240 },                     -- 本机 IO 设备标签（不参与 MQTT）
        up_dev_id        = 1,                           -- MQTT 报文 d 的 key（一网关一设备，恒为 1）
        up_slave_addr    = 240,                         -- 上位机访问网关的从站地址默认值（站点配置可覆盖）
        up_base          = { ["di"] = 0, ["do"] = 0 },  -- 按区上行基址（PDU）
    },

    points = {
        -- ===== DI：离散输入（只读） =====
        { id = "run_state_fb",     -- 运行反馈 | 10001+(N-1)*100
          downlink = { kind = "local_gpio", dev = 240, ch = 1, type = "bool", rw = "r" },
          views    = { { reg_type = 2, addr = 0, type = "bool", dir = "r" } } },

        { id = "fault_alarm",      -- 故障反馈 | 10002+(N-1)*100
          downlink = { kind = "local_gpio", dev = 240, ch = 2, type = "bool", rw = "r" },
          views    = { { reg_type = 2, addr = 1, type = "bool", dir = "r" } } },

        { id = "onoff_src_stat",   -- 就地/远控状态 | 10003+(N-1)*100
          downlink = { kind = "local_gpio", dev = 240, ch = 3, type = "bool", rw = "r" },
          views    = { { reg_type = 2, addr = 2, type = "bool", dir = "r" } } },

        -- ===== DO：线圈（可读写） =====
        { id = "onoff_cmd",        -- 启停长指令（1=启动/0=停止）| 00001+(N-1)*100
          downlink = { kind = "local_gpio", dev = 240, ch = 1, type = "bool", rw = "rw" },
          views    = { { reg_type = 1, addr = 0, type = "bool", dir = "rw" } } },
    },
}
