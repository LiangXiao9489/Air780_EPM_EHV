# Air780_EPM_EHV

LuatOS 工程：EPM（D700Tm / Air780EPM）与 EHV（SW1004V-10 / Air780EHV）**二合一固件**。
上电时用 `rtos.bsp()` 自动识别板型，两块板共用一套代码。

---

## 1. 工程概览

| 项目 | EPM | EHV |
| --- | --- | --- |
| 模组 | Air780EPM | Air780EHV |
| 底板 | D700Tm 系列（3 路 RS485） | SW1004V-10 系列（2 路 RS485 + 4DI + 4DO） |
| 角色 | **协议转换网关** — 主站轮询 485 从机 + 从站应答上位机 | **本地 IO + 协议转换网关** — 3DI/1DO 本机采集 + 按需轮询 U1 变频器，u2 应答上位机 |
| 工程 / 版本 | `PROJECT = "Project"`、`VERSION = "1.261230.1"`（main.lua） | 同左（共用一套固件） |
| 构建 | LuatIDE 下载 EPM 固件到 EPM 板、下载 EHV 固件到 EHV 板；**打包脚本相同**，靠 `rtos.bsp()` 在运行时识别 |

### 为什么二合一

两套代码原本独立维护，板型差异点梳理后发现：
- 数据层（store / 点表 / 配置）完全共用；
- MQTT 链路与上行协议（up / ack / report）完全共用，**数据源不同但接口统一**（`store.get_point_values()`）；
- MQTT 下行协议（down / cfg / OTA）也能共用，靠 `board.profile` 把板型差异收敛到一处。

合二为一后避免了协议升级时两边不同步。

---

## 2. 目录结构与文件职责

```
Air780_EPM_EHV/
├── main.lua                       工程入口；按块注释了 1~9 移植进度，按板型装配采集链路
├── MODBUS_TRACE.md                Modbus 远程抓包协议说明（/d4 主题，仅 RAM 限时诊断）
│
├── board/
│   ├── board.lua                  板型识别（rtos.bsp() 子串匹配）→ 导出 name/is_epm/is_ehv/is_known/profile
│   ├── profile_epm.lua            EPM 硬件资源表（u1 下行 / u2 从站 / 写使能 key）
│   └── profile_ehv.lua            EHV 硬件资源表（u1 变频器 / u2 从站 / DI-DO / 本地采样周期）
│
├── codec/
│   └── mb_codec.lua               数据类型编解码：bool / u16 / i16 / u32 / i32 / f32 / string + 字节序 ABCD/CDAB/BADC/DCBA
│
├── data/                          统一数据层（新模型：点表 → 模型 → 缓存 → 上行视图）
│   ├── point_schema.lua           点表结构校验（rule1~16）+ 归一化，输出 model
│   ├── runtime_v2.lua             模型装配总装：schema → store → addr_index → collector，对外提供 read/write/get/on_poll/mqtt_set
│   ├── point_store.lua            点位缓存（raw + value 双存）；派生点求值（from 链 + 策略正向）
│   ├── addr_index.lua             上行地址索引（up_dev + reg_type + addr → 点位视图）；meter_index 百位偏移
│   ├── collector.lua              下行采集调度：按 dev+fc 分块合并、应答拆字解码、失败填 0xFFFF 并记错误码
│   ├── uplink_read.lua            上行读管线：透传/重编码双路径 + 视图 conv(k/b) 换算
│   ├── uplink_write.lua           上行写管线：按视图切段 → 全量预校验 → 逆换算 → 写穿透 → 回填缓存
│   ├── data_src.lua               MQTT 数据源适配：dev/tag 视图、点值集合、设备号解析
│   ├── mqtt_write.lua             MQTT 写入适配：dev+tag → point_id → uplink_write（值按原始单位）
│   └── config.lua                 参数读写与落盘（/gateway_cfg.json 业务 + /site_cfg.json 站点身份）；bind_port_params 换表覆盖
│
├── modbus/
│   ├── core.lua                   Modbus RTU 编解码（FC 01/02/03/04/05/06/0F/10 + 异常码）
│   ├── hardware.lua               只初始化 enabled 的端口；DIR 脚翻转与 rs485_delay；set_port_override() 运行期端口覆盖
│   ├── uart_lock.lua              u1 问答口互斥锁（两板共用：主站轮询 vs 上行写穿透）
│   ├── master.lua                 主站轮询 task（两板共用，走 u1）：按块轮询、失败回填错误码、每轮打印点表快照
│   └── slave.lua                  从站应答 task（两板共用，走 u2）：按 reg_type 分区应答，FC10 写前预校验
│
├── local_io/                      ← 仅 EHV 加载
│   ├── di.lua                     4 路 DI 采集（GPIO36/37/38/16），显式返回 0/1 避免 Lua 陷阱
│   ├── do.lua                     4 路 DO 输出（GPIO21/3/35/34），GPIO22 EN 常高
│   └── sampler.lua                本地采样 task，周期 local_sample_ms（默认 500ms）
│
├── pt/                            点表（每张表一个文件，文件名全局唯一）
│   ├── pt_index.lua               EPM / EHV 独立注册（必须字面量 require，保证打包工具能静态分析）
│   ├── pt1_ehv_pump.lua           1 号 EHV 循环泵的 3DI、1DO 和频率视图模板
│   ├── pt2_heat_pump.lua          2 号 EPM：邦普热泵（17 源点 + 5 派生点）
│   ├── pt3_xian_meter.lua         3 号 EPM：西安电表（3 地址 / 5 寄存器，4 个上行 f32）
│   ├── pt4_heat_meter.lua         4 号 EPM：热表（6 点 / 12 寄存器 / 4 地址块）
│   ├── pt5_dtsu6606.lua           5 号 EPM：德力西电表（3 地址 / 5 寄存器，2400/8N1）
│   ├── pt6_temp_sensor.lua        6 号 EPM：温度传感器（从站 0x11）
│   ├── pt7_cm530h.lua             7 号 EHV 子表，日业 CM530H 频率反馈和给定
│   ├── pt8_acrel.lua              8 号 EPM：安科瑞电表（电能 × PT × CT 动态变比换算）
│   ├── pt9_huanyu.lua             9 号 EPM：环宇电气数显表（电能 × 0.01，功率按 PT × CT 动态换算，MQTT 与上位机同单位）
│   ├── pt10_HBZ_heat_meter.lua    10 号 EPM：湖北庄新款热表
│   ├── pt11_180gmc.lua            11 号 EPM：大连 180GMC 热泵
│   ├── pt12_abb.lua               12 号 EHV 子表，ABB 只读频率反馈
│   └── pt_compose.lua             EHV 启动时组合点表
│
├── strategies/
│   ├── gmc.lua                    180GMC 热泵策略：状态字合成、模式映射、设定值 ×10/÷10、水流位提取
│   ├── pos_neg.lua                正负幅值拆分策略（forward/backward，可逆）
│   ├── scale.lua                  线性工程单位换算策略（v×k+b，可逆；3/9 号表）
│   ├── scale_ptct.lua             按 PT/CT 变比放大策略（运行期读变比寄存器，不可逆）
│   ├── signed_ptct.lua            符号拆分 + PT/CT 变比 + 单位换算策略（9 号表，不可逆）
│   └── strategy_registry.lua      策略注册表（点表按名字引用，未引用不加载）
│
├── device/
│   ├── ext_wdt.lua                外部看门狗 Air153C（GPIO28，本地 GPIO 喂狗）
│   ├── net_led.lua                NET LED（GPIO27），未配置项目慢闪，双在线常亮，其他快闪
│   └── reset_btn.lua              Reload 按键（EPM GPIO30 / EHV GPIO26），长按 7 秒恢复出厂
│
├── wireless/
│   ├── ota.lua                    HTTP 下载 → CRC32 校验 → fota 写入；两段 ack + busy 拦截
│   ├── 4g/
│   │   ├── net_4g.lua             SIM 卡检测、设 DNS、IP_READY 发布
│   │   ├── sntp.lua               NTP 对时；TIME_VALID_MIN=1600000000 时间门限
│   │   └── net_watchdog.lua       5 分钟无网络喂狗重启（main.lua 默认注释掉，需要时放开）
│   └── mqtt/
│       ├── basic.lua              MQTT 连接调度；CLIENT_ID="YEDtest_<板型>_mqtt_<UID>"，CONNACK 独立超时
│       ├── sender.lua             独立上行队列（A 64 条、B 16 条 / MAX_RETRY=3 / 1s 重试 / 10s ACK 超时）
│       ├── receiver.lua           下行入队（MAX_QUEUE=32）；失败只 warn 不丢弃
│       └── protocol/
│           ├── topics.lua         唯一的 topic 字符串来源（SN=mcu.unique_id():toHex()）
│           ├── up.lua             顶层 JSON 拼装（t / ti / d）
│           ├── ack.lua            setack / callack / indexRealAck / otaAck 统一结构
│           ├── report.lua         real 整点全量 / change 变化 / realIndex 服务器触发
│           ├── down.lua           下行分发：/s call+set、/scr indexReal、/s2 call+set+ota
│           ├── company.lua        B 公司项目链路：/s/<project_id> 只处理本机 SN，/d/<project_id> 上行
│           ├── modbus_trace.lua   U1/U2 远程抓包（/d4 主题，仅 RAM、限时自动关闭）
│           ├── cfg.lua            网关参数模型：白名单 / 校验 / 落盘 / change 回显（按 profile 裁剪）
│           └── alive.lua          在线心跳：/d3 每 60s 发 retained ts；恢复出厂时清空保留消息
│
└── tests/                         PC 端 Lua 回归测试（28 个，不参与打包）
```

> `_extra/`（现场资料）、`_fw_epm/`、`_fw_ehv/`（SOC 与升级包）为本地资料目录，不参与 Lua 打包。

---

## 3. 板型差异一览

### 3.1 硬件资源

| 资源 | EPM (D700Tm) | EHV (SW1004V-10) |
| --- | --- | --- |
| 板型识别 | `rtos.bsp()` 含 `EPM` | `rtos.bsp()` 含 `EHV` |
| LED | GPIO27 | GPIO27 |
| 外部 WDT | GPIO28 | GPIO28 |
| AD 参考 | ADC0（0~90V，scale=273300/3300） | ADC2（0~36V，scale=103300/3300） |
| **485 u1** | **启用**（从机问答口）：EN=GPIO25，9600/8N1，clear_rx_on_send=true，有 uart_lock | **启用**（下行问答口）：EN=GPIO23，由 按变频器子表绑定，0 禁用 U1，clear_rx_on_send=true，有 uart_lock |
| **485 u2** | **启用**（从站口）：无 EN（硬件自动翻转），8N1，silent_timeout=true | **启用**（从站口）：EN=GPIO25，8N1，silent_timeout=true |
| 485 u3 | 禁用（硬件有但不用） | 无 |
| DI | 无 | GPIO36 / 37 / 38 / 16（DI1~DI4） |
| DO | 无 | GPIO21 / 3 / 35 / 34（DO1~DO4），EN=GPIO22 **常高**（非脉冲锁存） |

### 3.2 运行时差异（由 profile 自动决定，EPM 再按 point_table_id 细分）

| 项目 | EPM（2～6、8～11、9999） | EHV（固定 1 号） |
| --- | --- | --- |
| 下行设备 | 按点表 `downlink.dev`（多数为 1；8 号表现场为 59；6 号表固定 17） | 可选日业或 ABB，U1 站号 1，与台号无关 |
| Modbus 从站地址 | 由 `/site_cfg.json` 的 `up_slave_addr` 决定（默认 1） | 由 `up_slave_addr` 决定（默认 240） |
| 采数据源 | master.lua 轮询 u1 | sampler.lua 本机 GPIO，按需启动 master.lua |
| store writer | write_through | 双路：`local_gpio` → do.set；`modbus_rtu` → u1 写穿透 |
| u1 串口 | profile 默认 9600/8N1；点表覆盖：2/3/4/6/8/9/10 号 9600/8N1，5 号 2400/8N1，11 号 **19200**/8N1 | 按变频器子表绑定，0 禁用 U1 |
| report 数据源 | master 轮询填充 | sampler + master 共同填充（同一片点位模型） |
| MQTT 设备 id | `up_dev_id`（缺省 1）→ key="1" | `up_dev_id = 1` → key="1"（与从站地址 240 解耦） |
| 本地 IO | 无 | 4DI + 4DO（实际用 3DI + 1DO，模拟 1 台循环泵） |

> `port_override` 是点表 meta 的可选字段，声明该型号从机的串口参数（如 `{ u1 = { baudrate = 2400, databits = 8, stopbits = 1, parity = "N" } }`），四个字段可以只写其中几个。

### 3.2.1 换表即覆写（EPM，现行规则）

**行为**

- `/s2/${SN}` 下发 `point_table_id` 且**值真的发生变化**时，网关立刻按新点表把串口参数整组写进 `/gateway_cfg.json` 并落盘。
- 目标值 = `port_override` 里声明的值，未声明的字段补 profile 默认值（**四字段全量**）。因此从 pt5(2400/8N1) 换到没有 `port_override` 的 pt6，u1 会回到 9600/8N1，不会残留上一张表的参数。
- 覆写范围**只有 u1**（下行设备口）；某张点表若在 `port_override` 里显式声明了 u2，才会把 u2 一并覆写。u2 是上位机从站口，其波特率由现场决定，**绝不跟随点表**。
- 覆写后平台读回的 `uX_*` 就是硬件实际运行值，变化项会随 `setack` 之后的 `change` 报文上报。
- **同一编号重复下发不触发覆写**（值未变化）；9999（出厂未配置）与未注册编号也不触发。

**运维规则**

1. 手改的 `uX_*` 只在「点表编号不变」期间有效。一旦换表（编号真的变了），u1 四个参数会被新表整组覆盖，手改值不保留——这是设计预期。
2. 同一编号重复下发是安全的，不会冲掉手改值。若想把某台设备的串口参数**强制恢复成点表预设值**，把它先改成别的有效编号、再改回目标编号，最后重启一次即可（两次下发 + 一次重启，不必恢复出厂）。
3. 换表后必须再下发 `sys_action=reboot` 才生效（`point_table_id` 是重启生效参数）。
4. 从老固件 OTA 升级上来的设备：若 `/gateway_cfg.json` 里残留了与当前 profile 默认不同的串口键（典型是旧版 `u1_stopbits=2`），该键会压制点表值，表现为"换表后串口没变"。执行一次规则 2 的「改成别的再改回」即可清掉，不必恢复出厂。

### 3.2.2 EHV 循环泵的变频器选择和远程升级

EHV 的 `point_table_id=1` 始终只读。使用服务器 A 的 `/s2/${SN}` 读写 `vfd_table_id`。启动时只组装一张表，3DI 和 1DO 保留在同一 MQTT 设备和 U2 从站下。

| vfd_table_id | U1 | 第一台泵的 U2 频率点 | MQTT 频率点（单位 0.01 Hz） |
| --- | --- | --- | --- |
| 0 | 不初始化、不轮询 | 无 | 无 |
| 7（旧设备及出厂默认） | 日业 CM530H，9600 8N2 | 33201 反馈，40001 给定可回读 | `freq_fb`、`freq_sp` |
| 12 | ABB，暂定 9600 8N1 | 仅 33201 反馈 | 仅 `freq_fb` |

- ABB 型号待确认。现场请求 `01 03 00 69 00 01 54 16`，响应 `01 03 02 4E 20 8C 3C`。按无符号 16 位读取，20000 ÷ 400 = 50.00 Hz，MQTT 上报 5000。比例仅有这一组现场记录，建议再用另一频率比对。0 和 12 均未注册给定，访问 40001 返回 0x02，MQTT 写入找不到该点。
- 原站点文件没有变频器编号时沿用日业并保留现场串口。切换到 7 或 12 时，型号和整组 U1 参数一起保存到带备份的 `/site_cfg.json`。换表后可手改 U1，同包显式 U1 参数优先。重复选择同一型号不重绑。切换至 0 时保留串口记录。换表不改 U2。恢复出厂重置至 7，保留从站地址和台号。
- 写入只保存，需另行重启。读回 `active_vfd_table_id` 查看正在运行的型号。-1 表示数据业务未启动。无效子表、组合或硬件初始化异常时，记录错误并继续启动运维链路。OTA 忙时拒绝换表及重启，等待升级完成后重新读取配置。
- 新增型号时按 PT12 定义静态子表，在 `pt_index.lua` 的 vfd 白名单加入字面量 require，并在 specialMQTTX 执行 `python sync_points.py --only 编号 --apply`。只读反馈通过 `hz_per_count` 定义每计数的 Hz。给定可选，当前写入仅支持 0.01 Hz 单位，其他比例需补充反向换算及测试。

**现场首台验证**

1. 记录原版本、站号、台号及 U1/U2 设置，保留对应板型的已验证升级包。先确认没有在用 PT7 的 EPM，此类设备升级后仅保活。打包时核对 EHV 目标及 `pt_index`、`pt_compose`、`pt1_ehv_pump`、`pt7_cm530h`、`pt12_abb` 均已包含。
2. 选一台允许停机的设备。重启会重新初始化 DO，旧 EHV 首次升级默认运行日业。待心跳及网关全量参数返回，核对固件版本、运行型号和串口。先不要下发控制命令。
3. ABB 现场选择 12，确认实际串口后保存，核对待重启标志。重启后确认 `active_vfd_table_id=12`、上行站号和台号不变。通过 U1 抓包、U2 和 MQTT 三处比对频率。确认 A 通道还能读回参数后再安排后续设备。旧固件固定使用日业，回退前须考虑现场型号。
4. 离线回归用 `lua tests/test_ehv_boot.lua`。该测试用模拟外设和文件系统执行启动、换表、报文回放、故障及 OTA 分发，不验证实际网络、供电、Flash 或打包产物。

---

## 4. Modbus 约定

### 4.1 两板共用的 Modbus RTU 参数

- 从站应答 **统一走 u2**（EPM 从站口 / EHV 从站口）；
- 主站轮询 **两板都走 u1**：EPM 接仪表/电表/热表，EHV 可选变频器；
- EPM u1 / u2 默认均为 9600/8/N/1；2/3/4/6/8/9/10 号点表绑定 9600/8/N/1，5 号德力西绑定 2400/8/N/1，11 号 180GMC 绑定 **19200**/8/N/1；
- EHV u2 默认 9600/8/N/1；U1 由 vfd_table_id 选择，详见 3.2.2；
- 串口参数可通过 `/s2/${SN}` 修改（`uX_*`），落盘、重启生效；**换点表编号时 u1 会被新点表整组覆写**（见 3.2.1），手改值不跨表保留。

### 4.2 点表 schema（新模型）

```lua
return {
    meta = {
        protocol_version = "...",        -- 仅说明，代码不读取
        protocol_name    = "...",        -- 可选，仅说明
        slave_dev        = {1},          -- 仅文档：真正生效的是每个点的 downlink.dev
        up_dev_id        = 1,            -- MQTT 报文 d 的 key（缺省 1，绝不回退到 downlink.dev）
        up_slave_addr    = 1,            -- 兜底上行从站地址（site_cfg.up_slave_addr 优先）
        up_base          = 4800,         -- 上行寄存器区起始（PDU）
                                         -- 也可按区：{ do=3200, di=3200, ai=0, ao=1600 }
        stride           = 100,          -- 同类设备每台步进（缺省 100）
        port_override    = { u1 = { baudrate = 9600, databits = 8, stopbits = 1, parity = "N" } },
        separate_reads   = true,         -- 可选：按点位逐条读、不合并连续地址（8 号表）
        poll_ranges      = { { dev = 1, fc = 3, start = 5002, qty = 13 } }, -- 可选：显式轮询块（11 号表）
    },
    points = {
        -- 采集点：下行地址 + 0~N 个上行视图
        { id = "energy_forward_active", label = "正向有功电能",
          mqtt_unit = "kWh", mqtt_conv = { k = 0.01 },      -- 可选：MQTT 侧换算
          downlink = { dev = 1, fc = 3, addr = 0x1D, type = "u32", order = "ABCD", rw = "r" },
          views = { { reg_type = 3, addr = 0, type = "f32", dir = "r", conv = { k = 0.01 } } } },

        -- 派生点：from + 策略；dir 含 w 时策略必须可逆
        { id = "p_forward", from = "p", strategy = "pos_neg",
          args = { mode = "pos", max = 32767 },
          views = { { reg_type = 3, addr = 4, type = "f32", dir = "r" } } },
    },
}
```

EPM 可能接不同型号的从机，点表按型号硬编码多份，由参数 `point_table_id` 选择：

| point_table_id | 点表 | meta.protocol_version | 说明 |
| --- | --- | --- | --- |
| 1 | 循环泵点表（EHV 专用） | `EHV_circulating_pump_3.0.0` | 3DI + 1DO，可选变频器子表，上位机视为一台设备 |
| 2 | 热泵点表 | `EPM_heat_pump_3.1.0` | 邦普热泵 17 源点 + 5 个上行 Int16 派生点，四段分区 |
| 3 | 西安电表点表 | `EPM_meter_3.2.0` | FC03 只读，仅 3 个下行地址（0x07/0x1D/0x1F），上行 4 点 f32；电能原值透传，功率按策略 ×0.1 |
| 4 | 热表点表 | `EPM_heat_meter_2.1.0` | FC03 只读，6 点 / 12 寄存器 / 4 个地址块；上行 6 点中 4 点原值透传，累计热量/累计流量按协议 u32 → f32 输出 |
| 5 | 德力西电表点表 | `EPM_dtsu6606csp_2.0.0` | DTSU6606csp 导轨电表（FC03 只读，2400/8N1，3 个下行地址，上行 4 点含 2 个派生点） |
| 6 | 温度传感器点表 | `EPM_temp_sensor_1.0.0` | FC03 读 0x04D9，从站地址固定 0x11，`(raw-400)/10` |
| 7 | EHV 日业子表 | `CM530H_2.0.0` | 0x1002 反馈，0x9000 给定可读写 |
| 8 | 安科瑞 DTSD1352/KC | `EPM_acrel_2.1.0` | FC03 读 0x0000 电能、0x0037/0x0038 变比及功率等，上行 46401 按 `×0.01×PT×CT` 动态换算 |
| 9 | 环宇电气电表点表 | `EPM_huanyu_1.2.0` | FC03 从 0 开始读 43 字，MQTT 48 点，U2 保留 4 点 |
| 10 | 湖北庄新款热表 | `EPM_hubeizhuang_heat_meter_1.0.0` | M63 选 MODBUS-RTU ONLY，M46 地址 1，M62 9600 8N1。FC03 读 CDAB 浮点数，净累计热量 REG119、净累计流量 REG113，北向同 4 号表 |
| 11 | 大连 FS-L-R-180GMC 热泵 | `EPM_180gmc_heat_pump_1.0.0` | 19200 8N1，站号 1，三组 FC03 轮询，上行沿用 2 号布局 |
| 12 | EHV ABB 子表 | `ABB_1.0.0` | 0x0069 只读反馈 |
| 9999 | 未配置 | — | 出厂哨兵值：不加载任何点表，只跑网络/MQTT/OTA，等待远程下发编号 |

EPM 出厂 `point_table_id=9999`，仅接受已注册的 2～6、8～11 和 9999。EHV 固定为 1，子表见 3.2.2。非法写入拒绝保存。

### 4.2.1 点位字段与地址计算

点位字段：

| 字段 | 作用 |
| --- | --- |
| `id` | 全局唯一点位 ID，同时是 MQTT tag 与缓存查询键 |
| `label` | 可选，日志/文档说明 |
| `mqtt_unit` / `mqtt_conv` | 可选，MQTT 侧单位与换算（`v×k`，可带 `ratio`/`pt`/`ct`）；**不影响上行视图** |
| `downlink` | 下行采集/写入：缺省 `kind="modbus_rtu"`，需 `dev/fc/addr/type/rw`，可选 `order`、`read_conv`；`kind="local_gpio"` 需 `ch` |
| `views` | 上行视图数组：`reg_type`（1 线圈 / 2 离散输入 / 3 保持寄存器 / 4 输入寄存器）、`addr` 台内偏移、`type`、`dir`（r/rw/w）、`conv={k,b}` |
| `from` | 派生点来源 ID；沿链逆推，可写视图要求策略可逆 |
| `strategy` / `args` | 派生计算策略名与参数（见 `strategy_registry`） |
| `constant` | 常量点（如 11 号表补齐布局的固定 0） |
| `trigger_value` | 置位触发写：写入值等于该值才下发，清零无动作（11 号表启停） |
| `internal` | 内部点标记：只参与采集/派生，**不作为 MQTT tag 发布**（`point_store` 初始化时跳过） |

`rw` 与 `dir`：`r` 只读；`rw` 可读写；`w` 只写（不参与轮询，只接受上位机写入）。下行只读点不允许出现在 `dir` 含 `w` 的视图中。

上行地址计算：

```
实际上行地址 = 区基址（meta.up_base 数字，或按 zone 取 meta.up_base[zone]）
             + (site_cfg.meter_index - 1) * meta.stride（缺省 100）
             + view.addr
上行从站地址 = site_cfg.up_slave_addr（缺省回落 meta.up_slave_addr / up_dev_id）
```

启动期校验（`point_schema` rule1~16）：`id` 全局唯一、每个点有且仅有一个值源、类型被 codec 支持、同一上行/下行地址区间不重叠、`from` 无循环引用、策略已注册且 `dir` 含 `w` 时必须可逆、`up_dev_id` 为 1~247 整数、一张表含 2 个及以上不同下行 dev 时必须逐点声明 `up_dev_id`。任一规则不过，启动期直接拒绝加载该点表（业务跳过，网络/MQTT/OTA 仍运行）。

站点身份参数（`/site_cfg.json`，均重启生效）：

| 参数 | 范围 | 默认 | 说明 |
| --- | --- | --- | --- |
| `point_table_id` | 2～6、8～11、9999 | 9999（EPM） | EHV 固定 1，只读 |
| `vfd_table_id` | 0、7、12 | 7（EHV） | 换表重启后生效 |
| `up_slave_addr` | 1~247 | EPM 1 / EHV 240 | 上位机对本网关的从站地址 |
| `project_id` | 1~64 位英文字母、数字、短横线或下划线 | `needSetProjectId` | B 公司项目，重启生效 |
| `meter_index` | 1~32 | 1 | 第几台表，每台 +100 寄存器 |

### 4.2.2 热泵点表（point_table_id=2）

邦普热泵定频机，依据《20261123能量环-热泵供热系统设备点位表-LWJ_按设备分类点表_含压机电流》的 `05-热泵主机 (修改)` 页实现。机组状态字由上位机按位解析。

- 下行：从机地址 1，9600/8N1（`port_override` 绑定 u1）
- 17 个源点 + 5 个上行 Int16 派生点，共 22 个 MQTT tag
- 上行四段分区：`meta.up_base = { do=3200, di=3200, ai=0, ao=1600 }`
- 实际上行地址 = `区基址 + (meter_index-1)*100 + view.addr`

| 序号 | tag | 下行地址 | 功能码 | 上行 PDU（meter_index=1） | 说明 |
| --- | --- | --- | --- | --- | --- |
| 1 | `unit_state` | 768 | 04 | 0（AI 区） | 机组状态（16 位状态字） |
| 2 | `cool_set_temp` | 6401 | 03 | 1600（AO 区，派生） | 制冷设定，Int16 整数℃ |
| 3 | `heat_set_temp` | 6402 | 03 | 1602（AO 区，派生） | 制热设定，Int16 整数℃ |
| 4 | `ambient_temp` | 6195 | 04 | 1（AI 区，派生） | 环境温度，0.1℃ → Int16 整数℃ |
| 5 | `outlet_temp` | 1203 | 04 | 3（AI 区，派生） | 出水温度，Int16 原值透传 |
| 6 | `return_temp` | 6197 | 04 | 5（AI 区，派生） | 回水温度，0.1℃ → Int16 整数℃ |
| 7 | `run_mode` | 6400 | 03 | 1604（AO 区） | 设定模式 |
| 8 | `defrost_comp_count` | 782 | 04 | 7（AI 区） | 正在除霜压机数 |
| 9 | `water_flow_switch` | 81 | 02 | 3200（DI 区） | 水流开关 |
| 10 | `total_run_time` | 6178 | 04 | 8（AI 区） | 累计运行时间(h) |
| 11 | `comm_fault` | 1168 | 02 | 3201（DI 区） | 通讯故障 |
| 12 | `power_on_cmd` | 0 | 05 | 3200（DO 区） | 启动命令（只写） |
| 13 | `power_off_cmd` | 1 | 05 | 3201（DO 区） | 停机命令（只写） |
| 14 | `reset_cmd` | 8 | 05 | 3202（DO 区） | 复位命令（只写） |
| 15 | `module_setting` | 6433 | 03 | 1605（AO 区） | 00# 模块设置 |
| 16 | `comp1_current` | 1079 | 04 | 9（AI 区） | 1# 压机电流，只读，U16，0.1 A |
| 17 | `comp2_current` | 1111 | 04 | 10（AI 区） | 2# 压机电流，只读，U16，0.1 A |

**压机电流（点表协议 3.1.0）**

- U1 分两次 FC04 各读一字。缓存和 U2 保留原值，第一台可用 FC04 从 PDU 9 连读两字（30010、30011），也可从 PDU 0 连读 11 字。
- MQTT 主动上报和查询均按原值 × 0.1 换算为 A。例如 U2 读到 123 时，MQTT 上位机显示 12.3 A，无需再次换算。
- 新增的 96 个报警点和 3#、4# 压机电流暂未映射。第一台连读电流时请勿包含 30012、30013，否则返回异常码 02。

**温度读写（点表协议 3.0.0）**

- U2 五个温度点均使用单寄存器 Int16。环境、回水在网关内除以 10 并四舍五入，半度向远离零的方向取整，-32703 至 -32700 异常码原样保留。MQTT 源点和对应的 `*_up` 与 U2 数值相同。出水保留原始值。
- 制冷、制热设定和环境、回水的上位机倍率均为 1。原第二字 AI 2/4/6、AO 1601/1603 为只读零占位，支持连续读取。
- 制冷、制热分别写 AO 1600、1602 一个寄存器，下行写回 6401、6402。包含占位字的旧 Float32 写帧整帧拒绝（02）。

**只写命令**（`rw="w"`）：不参与主站轮询，只接受上位机 FC05/FC0F 写入。上行 DO 区 3200/3201/3202 与 DI 区 3200/3201 同 PDU，靠功能码区分（缓存按 `reg_type` 分区）。下行线圈地址 0/1/8 不连续，**不能一次 FC0F 批量写三条命令**，需逐点写。

`meter_index` 每加 1，四段基址各 +100：第 2 台 AI 区 100~、AO 区 1700~、DI/DO 区 3300~。

> 5 位地址 = PDU + 区基址（线圈 1 / 离散输入 10001 / 输入寄存器 30001 / 保持寄存器 40001）。例如 DO 3200 → 03201、DI 3200 → 13201、AI 0 → 30001、AO 1600 → 41601。

### 4.2.3 电表点表（point_table_id=3）

西安智能电表（标准 Modbus RTU，仅 FC03 读保持寄存器，9600/8N1，从站 1）。点表已精简为上位机真正需要的 **3 个下行地址 / 5 个寄存器**：

| 下行地址 | 点位 | 类型 | 说明 |
| --- | --- | --- | --- |
| 0x07 | `p_raw` | i16 | 总有功功率原始值，正=用电 / 负=倒送（派生源） |
| 0x1D~0x1E | `energy_forward_active` | u32（高字在前） | 正向有功电能，原值 |
| 0x1F~0x20 | `energy_reverse_active` | u32（高字在前） | 反向有功电能，原值 |

已删除全部无上行视图的仅采集点（相电压/电流、分相功率、无功、视在、功率因数、线电压、频率、无功电能、PT/CT 倍率），每轮轮询寄存器从 37 个降到 5 个。

**上位机映射**：只暴露 4 个点，均为 REAL（32 位浮点）：

| 规划地址 | PDU 地址 | 点位 | 值 |
| --- | --- | --- | --- |
| 46401 | 6400 | 正向有功电能 | 表内原始值（现场表显 22095 → 46401 读 22095） |
| 46403 | 6402 | 反向有功电能 | 表内原始值 |
| 46405 | 6404 | 正向有功功率 | `p_raw × 0.1` 取正部（kW） |
| 46407 | 6406 | 反向有功功率 | `p_raw × 0.1` 取绝对值（kW） |

- `meta.up_base = 6400`，实际基址 = `up_base + (meter_index - 1) × 100`。
- 功率换算放在策略 `scale`：`p_raw × 0.1 → p`，MQTT 的 `p` / `p_forward` / `p_reverse` 与上位机 6404/6406 是同一个工程值（原始 295 → 29.5），视图 `conv` 留空。
- 电能视图**不做倍率**：早期版本曾用 `conv.k=0.8`，导致 22095 被读成 17676，已移除；PT/CT 由现场上位机自行处理。
- 功率派生使用 `pos_neg`：正/负分别取正/取绝对值，幅值上限 32767。
- 未映射地址读回异常码 02。

### 4.2.4 热表点表（point_table_id=4）

超声波热表（标准 Modbus RTU，现场确认 FC03 可读，9600/8N1）：

- 下行：从机地址 1，仅轮询 6 个点位（各占 2 个寄存器，共 12 字 / 4 个地址块）
- 数据类型：`REAL4`（IEEE754 单精度）、`LONG`（32 位无符号整数）
- 上行：6 个点全部映射；原先仅采集的流速/声速/正反向累积量分量等 10 余个点位已删除
- 上行类型：4 个 REAL4 点（瞬时量/温度）原值透传；**累计热量 / 累计流量在热表里是 `LONG`(u32)，而上位机协议（44801 / 44805）声明为 `Real`，网关按 u32 → f32 重新编码输出**，上位机按浮点解析即可（MQTT 仍为 u32 原始整数；f32 有效位 24 位，原始值超过 1677 万后会有 ±1 个原始单位取整）
- **f32 半更新坏帧保护**（`point_store.write_down`，对所有点表的 f32 点生效）：现场实测该热表刷新寄存器时先清零高字、再写入新值，读到中间态即 `高字 0x0000 + 上次低字`，按 IEEE754 必然是非规格化数（上位机显示成 `e-41`）。处理方式为**用上一次有效帧的高字替换本次高字后重新解码**（低字本身可信），无可用前值时整帧丢弃并置 `0x0B`；NaN/inf 属合法浮点载荷，仍按原值透传不拦截。注意：该保护只对 REAL4 有效，**LONG 累计量的低字为真随机值，无法恢复**

| 上行偏移 | 上位机地址（meter_index=1） | 点位 | 来源 |
| --- | --- | --- | --- |
| 0 | 44801（PDU 4800） | 累计热量 | `heat_net`（LONG → 上行 f32） |
| 2 | 44803（PDU 4802） | 瞬时热量 | `heat_flow`（REAL4） |
| 4 | 44805（PDU 4804） | 累计流量 | `flow_net`（LONG → 上行 f32） |
| 6 | 44807（PDU 4806） | 瞬时流量 | `flow`（REAL4） |
| 8 | 44809（PDU 4808） | 回水温度 | `temp_return`（REAL4） |
| 10 | 44811（PDU 4810） | 供水温度 | `temp_supply`（REAL4） |

`meter_index` 每加 1，上行基址 +100：第 2 台为 44901（PDU 4900），第 3 台 45001（PDU 5000）。

未映射地址（如读 4812）返回异常码 02。

### 4.2.5 德力西电表点表（point_table_id=5）

DTSU6606csp 导轨电表（FC03 只读，**2400/8N1**，由 `port_override` 绑定）：

- 下行：从机地址 1，仅 3 个地址 / 5 个寄存器（正向电能 0x000A、反向电能 0x0014、总有功功率 0x0309）
- 数据类型：`u16` / `i16` / `u32`
- 上行：4 个点（原值透传，u32 整数；×0.01 的工程倍率由上位机解析）
- 全部点位 `rw="r"`；特殊命令 FE00/FE01 未纳入点表；已删除无上行视图的分相电参数、参变量、最大需量等点位

| 上行偏移 | 上位机地址（meter_index=1） | 点位 | 来源 |
| --- | --- | --- | --- |
| 0 | 46401（PDU 6400） | 正向有功电能 | `energy_forward_active`（u32，×0.01 kWh） |
| 2 | 46403（PDU 6402） | 反向有功电能 | `energy_reverse_active`（u32，×0.01 kWh） |
| 4 | 46405（PDU 6404） | 正向有功功率 | 派生：`p` 取正部（幅值，0~32767） |
| 6 | 46407（PDU 6406） | 反向有功功率 | 派生：`p` 取负部绝对值（幅值，0~32767） |

**派生点说明**：设备 `p`（0x0309，i16，反向为负）只有 1 个寄存器，而上位机需要 2 个寄存器。网关按下列规则编码：

```
正向 = max(p, 0)，反向 = max(-p, 0)     （p = -32768 时饱和为 32767）
上行 2 寄存器 = [0x0000, 幅值]           （高 16 位补 0，低 15 位为幅值）
```

点表写法：

```lua
{ id = "p", downlink = { dev = 1, fc = 3, addr = 0x0309, type = "i16", rw = "r" } },
{ id = "p_forward", from = "p", strategy = "pos_neg", args = { mode = "pos", max = 32767 },
  views = { { reg_type = 3, addr = 4, type = "u32", dir = "r" } } },
{ id = "p_reverse", from = "p", strategy = "pos_neg", args = { mode = "neg", max = 32767 },
  views = { { reg_type = 3, addr = 6, type = "u32", dir = "r" } } },
```

`meter_index` 每加 1，上行基址 +100：第 2 台为 46501（PDU 6500），第 3 台 46601（PDU 6600）。
未映射地址（如读 6408）返回异常码 02。

### 4.2.6 安科瑞电表点表（point_table_id=8）

安科瑞 DTSD1352/KC，U1 从站 59，9600/8N1。按现场抓包验证的顺序独立发送 10 条 FC03 只读请求，开关抓包不改变轮询。此映射与 ADL400 不通用。

| U1 地址 | 类型 | MQTT 标签 | 换算 |
| --- | --- | --- | --- |
| 0x0000 | u32 | energy_forward_raw | ×0.01 kWh |
| 0x002E | u16 | voltage_a | ×0.1 V |
| 0x0031 | u16 | current_a | ×0.01 A |
| 0x0037、0x0038 | u16 | pt_ratio、ct_ratio | 原值 |
| 0x0065、0x0067、0x0069、0x006B | i32 | power_active_a、power_active_b、power_active_c、power_active_total | ×0.001 kW |
| 0x0081 | i16 | frequency | ×0.01 Hz |

32 位数据高字在前。沿用项目正向电量标签，0x0000 实际为总有功电能，0x000A 为时钟。
MQTT 正向有功电能 `energy_forward_active` 和 U2 电量均为寄存器整数 × PT × CT × 0.01 kWh。两路独立换算，上位机只显示单位。U2 仅开放 46401（PDU 6400，每台步进 100），f32 只读。变比未就绪返回 0x06，读取失败或为零返回 0x0B。
现场 PT、CT 均为 1，功率按寄存器值直接换算，非 1 变比的表需另行核实倍率。

### 4.2.7 环宇电气电表点表（point_table_id=9）

环宇电气数显表（三相多功能电表，标准 Modbus RTU，**9600/8N1**，由 `port_override` 绑定 u1）。依据厂家《环宇电气数显表通讯规约 V1.2》附录一。上位机侧规划 4 个点，与 3/5/8 号表同一地址段。

**下行（u1，从站地址固定 1，FC03 只读）**

| 地址 | 点位 | 类型 | 说明 |
| --- | --- | --- | --- |
| 0x07 | 合相有功功率 P | `i16` | 原始单位 **W**；`P=Pa+Pb+Pc`、`Px=RX*PT*CT`；正=用电 / 负=倒送（派生源） |
| 0x1D~0x1E | 总有功电能 | `u32`（高字在前） | 0.01 kWh/LSB，仅 MQTT |
| 0x1F~0x20 | 正有功电能 +kwh | `u32`（高字在前） | 0.01 kWh/LSB |
| 0x21~0x22 | 反有功电能 -kwh | `u32`（高字在前） | 0.01 kWh/LSB |
| 0x29 | 电压变比 PT | `u16` | 内部采集点，不开放上行 |
| 0x2A | 电流变比 CT | `u16` | 内部采集点，不开放上行 |

**上行（u2，f32 只读）**

| 规划地址 | PDU 地址 | 点位 | 值 |
| --- | --- | --- | --- |
| 46401 | 6400 | 正向有功电能 | 原值 × 0.01 → kWh |
| 46403 | 6402 | 反向有功电能 | 原值 × 0.01 → kWh |
| 46405 | 6404 | 正向有功功率 | `P>0` 取幅值 × PT × CT × 0.001 → kW |
| 46407 | 6406 | 反向有功功率 | `P<0` 取绝对值 × PT × CT × 0.001 → kW |

`meter_index` 每加 1，上行基址 +100（46501/46601/46701…），与 3/5/8 号表一致；多台同型号表由现场在表上分别设通讯地址。

**点表写法（与 3/5/8 号表的关键差异：单位换算放进策略，视图 conv 留空）**

```lua
{ id = "p", downlink = { dev = 1, fc = 3, addr = 0x07, type = "i16", rw = "r" } },
{ id = "p_forward",
  from = "p", strategy = "signed_ptct",
  args = { mode = "pos", max = 32767, pt = "pt_ratio", ct = "ct_ratio", k = 0.001 },
  views = { { reg_type = 3, addr = 4, type = "f32", dir = "r" } } },
```

- `signed_ptct`（`strategies/signed_ptct.lua`）：`符号拆分（原始单位饱和）→ × PT × CT → × k`；`invertible=false`。
  一个派生点只能挂一个策略，而本表需要「符号拆分 + 变比」同时生效，故新增该策略（9 号表之前框架不支持策略串联）。
- **MQTT 与上位机同单位**：3/5/8 号表把单位换算放在视图 `conv.k` 上，MQTT 报的是原始单位；本表按现场要求把 `k` 放进策略，视图 `conv` 留空（schema 补 `k=1`），MQTT 与上位机拿到的都是 kW / kWh。
- MQTT 共 48 点。三路有功电能均使用 `scale`，不依赖 PT、CT。方向按协议保留，现场对比增量请使用原始整数，避免 f32 舍入。
- 现场样例：62657525 × 0.01 = 626575.25 kWh，417 × 1 × 50 × 0.001 = 20.85 kW。
- U1 每轮一次 FC03，0x00～0x2A 共 43 字。0x00～06 相电压 × PT × 0.1 V、电流（含零线）× CT × 0.001 A。0x08～12 分相有功、合相及分相无功与视在功率 × PT × CT × 0.001（kW、kvar、kVA）。0x13～16 功率因数 × 0.001，0x1A～1C 频率 × 0.01 Hz。
- 0x17～19 线电压使用 RX × PT × 0.1 V（现场 PT=1，3886 对应 388.6 V）。0x23～28 总、正、反无功电能按 × 0.01 kvarh 换算。两组均保留原始数值。

**异常语义**：源点未采集返回 0x06，采集失败返回 0x0B。PT/CT 失败或为零只影响功率，电能仍可读取。四个视图写入均返回 0x02。

### 4.2.8 大连 FS-L-R-180GMC 热泵（point_table_id=11）

U1 站号 1，19200 8N1。按 12.25 HP7 抓包用 FC03 读 5002～5014、5015～5031、5032～5046，只缓存标准点需要的字。U2 下表为首台 PDU 地址，台号每增加 1，地址加 100。MQTT 使用同名标准点，内部原始寄存器不对外开放。

| 上行功能码 | 上行 PDU | 下行 PDU | 规则 |
| --- | --- | --- | --- |
| FC04 | 0 | 5015、5043 | 5015 为 3～7 置 B0 待机，1 或 9 置 B2 运行，2 或 5043 bit11 总报警置 B9 故障。未连接、离线或未知不置运行或待机位。缺少严重等级及过渡态依据，其他位为 0 |
| FC04 | 1、3、5 | 5007、5032、5006 | 环境、出水、回水温度，保留探头异常码 -9999 |
| FC03/06/10 | 1600、1602 | 5002、5004 | 制冷、制热回水设定，写整数℃乘 10 后下发 FC06 |
| FC03/06/10 | 1604 | 5014 | 上行 1 制热、2 制冷分别对应设备 1、0。未知模式读 0，写非 1/2 返回 03 |
| FC03 | 1605 | 5031 | 只读模块台数，HP7 回包末字为 7 |
| FC02 | 3200 | 5044 bit5 | 按现场映射原位上报，未取反，联调需核对闭合极性 |
| FC04 / FC02 | 7、8 / 3201 | 无 | 除霜压机数、累计运行时间、通讯故障固定为 0，不代表实测值 |
| FC05/0F | 3200、3201、3202 | 5013、5013、430 | 置位依次触发 FC06 写 1、FC06 写 0、FC05 写 ON。清零不下发，同时启停返回 03 |

总表《05-热泵主机 (修改)》注④标注 PLC 温度为 Real ℃。本表按现有 2 号表的上行格式，五个温度均用 Int16 整数℃，下行有符号 0.1℃ 读数四舍五入，第二字只读补零。写温度只写首字。例：下行 326 上报 33，设定 45 下发 450。

回放测试运行 `lua tests/test_pt11_parity.lua`。首组实测数据对应状态 0x0201（本地关机且总报警）、环境温度 -9999、水流开关 1。停机和复位报文仅验证组帧，现场记录没有对应写入回显。

### 4.3 功能码支持

| 功能码 | 名称 | 从站应答 | 主站下发 |
| --- | --- | --- | --- |
| 0x01 | 读线圈 | ✅ | ✅ |
| 0x02 | 读离散量输入 | ✅ | ✅ |
| 0x03 | 读保持寄存器 | ✅ | ✅ |
| 0x04 | 读输入寄存器 | ✅ | ✅ |
| 0x05 | 写单线圈 | ✅ | ✅ |
| 0x06 | 写单寄存器 | ✅ | ✅ |
| 0x0F | 写多线圈 | ✅ | ✅ |
| 0x10 | 写多寄存器 | ✅ | ✅ |

异常码返回：0x01（非法功能）/ 0x02（非法地址、跨视图、只写视图被读）/ 0x03（非法数据值）/ 0x04（从站故障，网关侧数据或点表配置问题）/ 0x06（从站忙，点位尚未完成首轮采集）/ 0x08（写失败）/ 0x0B（目标无响应，已轮询但下游超时/CRC/异常）。

### 4.4 写操作规则与原子性

- **写穿透**：上位机写普通可写点 → 抢占 u1 → 按点位 `downlink.addr` 下发给从机 → 成功后回填缓存。
- **写派生点是反向换算**：沿 `from` 链逆推，视图 `conv` 逆换算，策略必须可逆（identity 天然可逆），最终按目标点 `downlink.type` 编码下发；类型/范围非法整帧返回 03。热泵设定值等单寄存器 Int16 点由上位机按 1 个寄存器写入。
- **FC10 原子性（数值层面）**：一条写多寄存器请求可跨多个点位组；网关在拿 u1 锁之前对**所有组**做预校验，任一组数值非法 → 整帧返回 03，一个寄存器都不写。预校验通过但总线超时/从机异常时仍可能部分写入（当前不做回滚）。
- **FC0F** 要求上行目标线圈连续且可写，下行按点转换。11 号表同帧同时触发启停时拒绝整帧。
- **只写点读回**：`rw="w"` 的点未参与轮询，初始缓存 `0xFFFF`、内部错误码 0x08（未采集）；上行读会映射为 **0x06 从站忙**，属预期。

---

## 5. MQTT 协议

### 5.1 Broker

- A 运维端使用 `broker.emqx.io:1883`，保留原主题和空账号。公共测试服务无法隔离其他用户，联调请使用隔离台架。
- B 公司端使用 `114.251.165.201:39116`，仅订阅 `/s/${project_id}`、发布 `/d/${project_id}`。连接参数固定在 `wireless/mqtt/basic.lua`，不支持远程修改。两路均使用 TCP 明文，源码及固件含凭据，请勿公开分发。
- 两路独立收发和重连。仅 A 触发原有心跳、配置和抓包事件。项目未设置时只启动 A，NET 亮 1 秒、灭 1 秒。项目已设置时两路订阅成功常亮，任一未就绪则亮 50 ms、灭 50 ms。
- 定时 `real`、`change` 和写成功后的 `real` 共用同一批点位和时间，分别编码。A 保留设备编号，B 将内部设备 1 映射为网关 SN。`callack`、`setack` 仅回请求方，`mid` 原样返回。快速上报仅 A 可发起和接收。
- A 保留断线队列。B 断线清队列，离线不缓存。启用 `report_real_enable` 时，B 首次连接或重连在点表和校时就绪后单独发送当前全量，不影响整点上报和变化快照。
- 协议版本：v3.1.1（LuatOS 内置 mqtt 库）
- 心跳：60s

### 5.2 身份

```lua
SN = mcu.unique_id():toHex()                      -- 例："03230619179356C9"
CLIENT_ID = "YEDtest_" .. board.name .. "_mqtt_" .. SN   -- 例："YEDtest_EPM_mqtt_03230619179356C9"
```

B 的 Client ID 在上述 A 的 ID 末尾追加 `_B`。调试工具应另取唯一 Client ID。

#### 项目设置和旧版 OTA 验收

使用 `specialMQTTX` 通过 A 读取网关参数，在网关配置中设置“所属项目 ID”。设备树“地点”仅供本地分组。ID 区分大小写，填完整名称如 `enering-gateway-hefei`，不含路径。通过 A 的 `/s2/${SN}` 写入示例：

```json
{"t":"set","d":{"03230619179356C9":{"project_id":"enering-gateway-hefei","mid":101}}}
```

修改后读取的是已保存的值。确认 `setack` 成功和 `sys_need_reboot=1` 后手动重启，重启前 B 重连仍使用旧项目。填精确值 `needSetProjectId` 可在重启后停用 B。新固件包需包含 `wireless/mqtt/protocol/company.lua`。

1. 先用 EPM、EHV 本地板从缺少 project_id 的旧版实际 OTA。收到两阶段应答后，仍需等 A 重新上线，通过 /s2 查 fw，核对点表、地址、台号、串口和原有数据。项目默认未配置，NET 慢闪。验证此状态下仍可再次 OTA。
2. 写项目并重启后，确认两路 subscribe success 和 NET 常亮。对比 A 的 `/d/${SN}` 中 `d["1"]` 与 B 的 `/d/enering-gateway-hefei` 中 `d["03230619179356C9"]`。按本机 SN 替换示例。
3. 在 B 的 `/s/enering-gateway-hefei` 发 `{"t":"call","d":{"03230619179356C9":{"ts":[],"mid":42}}}`。确认仅目标网关回应，键为其 SN。其他 SN、数字键 1 都应被忽略。用隔离台架验证 set 和批量消息，每台网关只处理自己的 SN。A 仍用 `/s/${SN}` 和数字设备键。
4. 单独断开 B 后验证 A 的设备查询、参数、心跳和 OTA。B 重连时只发当前全量。恢复出厂后确认清除项目，保留从站地址和台号。

### 5.3 A 运维端主题

| 方向 | 主题 | 内容 |
| --- | --- | --- |
| 订阅 | `/s/${SN}` | 主业务下行：`call`（查询缓存）、`set`（写入） |
| 订阅 | `/scr/${SN}` | 控制下行：`indexReal`、`his`、`ctr`（his/ctr 暂未实现） |
| 订阅 | `/s2/${SN}` | 网关自身参数：`call`、`set`、`ota` |
| 发布 | `/d/${SN}` | 实时数据：`real` / `change` / `callack` / `setack` / `realIndex` |
| 发布 | `/dcr/${SN}` | 控制应答：`indexRealAck` / `hisAck` / `ctrAck` |
| 发布 | `/d2/${SN}` | 网关参数：`callack` / `setack` / `change` / `otaDownloadAck` / `otaVerifyAck` |
| 发布 | `/d3/${SN}` | 在线心跳：`{"ts":"..."}`，qos1 + retain1，连接后立即发 + 每 60s 一次（见 5.9） |
| 发布 | `/d4/${SN}` | Modbus 远程抓包：`modbusTrace` 诊断包，qos0、不保留、不重试（见 5.10 / `MODBUS_TRACE.md`） |

> SN = 16 位大写 hex（UID），所有主题由 `wireless/mqtt/protocol/topics.lua` 统一生成。

### 5.4 通用 payload 结构

**下行（设备收到）**：
```json
{ "t": "<type>", "d": { "<dev_id>": { ...body..., "mid": 1234 } } }
```

**上行（设备发出）**：
```json
{ "t": "<type>", "ti": "2026-11-18 14:30:00", "d": { "<dev_id>": { ... } } }
```

`t` = type，`ti` = 时间字符串（仅数据类有，ack 类不带 ti），`d` = data（顶层始终以设备 id 为 key）。
`mid` = messageId，下行带什么值，上行原样带回。

### 5.5 设备 call（/s/${SN} → /d/${SN}）

下行：
```json
{"t":"call","d":{"240":{"ts":["run_state_fb","fault_alarm"],"mid":201}}}
```
- `ts` 缺省或空数组 → 返回该设备**全部点位**（两板行为一致）；
- 指定但不存在的 tag → 返回 `q:"0", v:"0"`（质量差但不破坏 callack 结构）。

上行：
```json
{"t":"callack","ti":"2026-11-18 14:34:48","d":{"240":{"run_state_fb":{"q":"1","t":"1794983687","v":"1"},"fault_alarm":{"q":"1","t":"1794983687","v":"0"},"mid":201}}}
```

### 5.6 设备 set（/s/${SN} → /d/${SN}）

下行：
```json
{"t":"set","d":{"240":{"onoff_cmd":"1","mid":301}}}
```
上行：
```json
{"t":"setack","d":{"240":{"r":{"success":"all"},"mid":301}}}
```

逐项独立，部分失败时：
```json
{"t":"setack","d":{"240":{"r":{"fail":["run_state_fb"],"not_found":["nope"]},"mid":301}}}
```
- 只读点（EHV 的 DI）→ 进 `fail`；
- 不存在的 tag → 进 `not_found`；
- 写入成功 → **自动补发一条 real**（协议 2.4 注：iot 不会自己改实时数据）。

**EHV 额外规则**：`mqtt_do_en=false` 时整台设备 set 统一回 `fail:["disabled"]`（只影响 MQTT 写入，Modbus 上位机写入不受影响）。

**EPM 额外规则**：`write_through_en=false` 时整台设备 set 统一回 `fail:["disabled"]`。

### 5.7 上报类型（report.lua）

| 类型 | 触发条件 | 间隔 | 内容 |
| --- | --- | --- | --- |
| `real` | 对齐整分钟整点（按 `upload_interval_min`，默认 5）；受 `report_real_enable` 管控，默认开启 | 5 分钟 | 全部点位，ti 和每个 tag 的 t 都是同一整点 |
| `change` | DI 变化即时唤醒；或按 `change_check_sec`（默认 5s）周期比对快照；受 `report_change_enable` 管控，默认开启 | 最多 5s（DI 变化 1s 内触发） | 只含本次变化的 tag |
| `realIndex` | `/scr/${SN}` 下发 `indexReal` 指令（服务器控制，不受上述开关影响） | iv 秒（指令指定） | 指定 tag 的快速上报；du 秒后自动停止 |

### 5.8 indexReal（/scr/${SN} → /dcr/${SN} + /d/${SN}）

下行：
```json
{"t":"indexReal","sti":"","du":"60","iv":"5","d":{"240":{"ts":["run_state_fb","fault_alarm"],"mid":401}}}
```
- `ts` 缺省 → 该设备全部 tag；
- `du` 必须在 `0~1800` 秒内，否则回 `indexRealAck fail:["param"]`；
- 收到后立刻回 ack，立刻发一条 realIndex，之后每 iv 秒发一条，du 秒后停止。

### 5.9 在线心跳（/d3/${SN}，retained）

网关连接成功后立即向 `/d3/${SN}` 发布一次，之后每 60 秒一次，`qos=1`、`retain=1`：

```json
{"ts":"1797945000"}
```

- broker 保存该主题最新一条，平台新订阅或重连时立即收到，用 `now - ts` 判断设备是否在线；
- `ts` 是 unix 秒**字符串**，与上报里 tag 的 `t` 字段风格一致；
- 校时完成前（`os.time() < 1600000000`）不发布，避免把 2000 年假时间戳写进 retained；
- 断线期间不发布、不入队，重连后立即补发一条（防止旧心跳挤占 sender 队列、挤掉真实数据）；
- 不受 `report_real_enable` / `report_change_enable` 影响；
- 恢复出厂（MQTT `sys_action=factoryReset` 或长按 7 秒）会向同一主题发一条**空 payload + retain=1**，删除 broker 上的保留消息；设备离线时发不出去，属已知限制。

平台侧注意：

1. 离线判定阈值建议 ≥ 3 个周期（180s）：一次 OTA 重启或 4G 重连就有十几秒到几十秒的 `ts` 空洞，阈值取 60~90s 会误报；
2. retained 重投递时 retain 标志为 1，每次重连都会收到最后一条，不能当新事件重复计数。

### 5.10 Modbus 远程抓包（/d4/${SN}）

两板共用，用于现场诊断 U1/U2 的原始 RTU 帧，详细字段与示例见根目录 [MODBUS_TRACE.md](MODBUS_TRACE.md)。

- 开关与时长走 `/s2/${SN}` 的三个参数：`modbus_trace_enable`（0/1）、`modbus_trace_port`（u1/u2/both）、`modbus_trace_minutes`（1~60）；
- 三项只保存在 RAM，默认 `0 / both / 10`，重启恢复默认；到期自动关闭并在 A 在线时发一条 `change`；
- 抓包结果发布到 `/d4/${SN}`，每条只含一种交互（u1 poll / u1 write / u2 slave），qos0、不保留、不重试；
- 帧内 `tx` / `rx` 为网关视角的十六进制 RTU 帧（含 CRC），`status` 区分 ok / timeout / crc_error / exception / ignored 等；
- 抓包不影响采集、从站应答与 OTA，只额外占用少量 RAM 与上行带宽。

---

## 6. 网关自身参数（/s2/${SN}）

### 6.1 模型

把网关当成一台"虚拟设备"，设备 id = 模组 UID（topics.SN）。
payload 结构与设备 call/set 完全相同，只是网关内部改为读写 `config.lua`。

### 6.2 参数白名单（按 profile 自动裁剪）

```
# EPM
u1_baudrate          (requires_reboot)
u1_databits          (requires_reboot)
u1_stopbits          (requires_reboot)
u1_parity            (requires_reboot)
u2_baudrate          (requires_reboot)
u2_databits          (requires_reboot)
u2_stopbits          (requires_reboot)
u2_parity            (requires_reboot)
upload_interval_min
change_check_sec
report_real_enable
report_change_enable
u2_reply_delay_ms
modbus_trace_enable   (仅 RAM，重启恢复 0)
modbus_trace_minutes  (仅 RAM，1~60)
modbus_trace_port     (仅 RAM，u1 / u2 / both)
write_through_en

# 站点身份（存 /site_cfg.json）
project_id           (requires_reboot, EPM / EHV)
vfd_table_id         (requires_reboot, 仅 EHV，0/7/12)
point_table_id       (requires_reboot, 仅 EPM；EHV 只读固定 1)
up_slave_addr        (requires_reboot, EPM / EHV)
meter_index          (requires_reboot, EPM / EHV)

# EHV
u2_baudrate          (requires_reboot)
u2_databits          (requires_reboot)
u2_stopbits          (requires_reboot)
u2_parity            (requires_reboot)
upload_interval_min
change_check_sec
report_real_enable
report_change_enable
u2_reply_delay_ms
modbus_trace_enable
modbus_trace_minutes
modbus_trace_port
mqtt_do_en
local_sample_ms      (requires_reboot)
```

> `requires_reboot` 表示修改后需要重启才生效，setack 成功同时 `sys_need_reboot` 状态翻转为 "1"。
> `u1_*` 在 EHV 上存在且可配（profile_ehv 的 u1.enabled=true，由 1 号点表绑定 8N2）。
> `modbus_trace_*` 三项不落盘，重启即恢复默认；组内任一值非法则整组拒绝。

### 6.3 只读状态（call 时额外返回，set 时回 readonly）

`model`（`Air780EPM` / `SW1004V-10`）、`fw`（`VERSION`）、`sn`、`imei`、`iccid`、`csq`、`ip`、`uptime_s`、`sys_need_reboot`、`sys_last_error`；EHV 额外以只读方式返回 `point_table_id="1"` 和 `active_vfd_table_id`。

### 6.4 动作（sys_action）

set 时可带 `"sys_action": "reboot"` 或 `"sys_action": "factoryReset"`：
- `reboot`：先落盘再重启；
- `factoryReset`：删除 `/gateway_cfg.json`（业务参数）后重启，恢复代码默认值；保留地址和台号，重置项目 ID 和 EPM 点表编号。

动作不是配置项，**不落盘、不可读**。

### 6.5 set 流程

1. 逐项校验 → setack（先回）；
2. 有变化的 tag 发一条 `t:"change"`（在 `/d2/${SN}` 上，与设备 change 分开）；
3. 如有 sys_action，500ms 后执行（留时间让 setack 发透）。

---

## 7. OTA

### 7.1 触发

发到 `/s2/${SN}`：
```json
{"t":"ota","d":{"<SN>":{"url":"http://host/firmware.bin","crc":"2339340852","size":"51200","mid":501}}}
```
- `crc` 支持十进制 / `0x` 前缀十六进制 / 纯十六进制；
- 任何参数缺失 / 多余 / 非法 → `otaDownloadAck fail:["param"]`；
- 升级中重复下发 → `otaDownloadAck fail:["busy"]`。

### 7.2 流程

1. 空间检查（剩余空间 ≥ 固件 / 0.9）；
2. HTTP GET 下载到 `/<PROJECT>_upgrade.bin`（当前 `PROJECT="Project"` → `/Project_upgrade.bin`，避免和其它工程冲突）；开机时会扫描根目录并删除所有 `*_upgrade.bin` 残留，避免失败包占满空间导致后续 OTA 直接 `no_space`；
3. 如有完整残留文件（size 一致），跳过下载直接 CRC；
4. CRC32 校验（crypto.crc32）。失败则自动重下一次；
5. 下载 + CRC 通过 → 先回 `otaDownloadAck success`，再回 `otaVerifyAck success`；
6. 等 500ms 让两条 ack 发透；
7. `fota.init()` → `fota.file(path)` → `fota.isDone()` → `fota.finish(true)` → 等 100ms → `rtos.reboot()`。

### 7.3 错误分类

| 失败环节 | otaDownloadAck r.fail | sys_last_error |
| --- | --- | --- |
| 参数错 | `["param"]` | `ota_param` |
| 升级中重复 | `["busy"]` | `ota_busy` |
| 剩余空间不足 | `["no_space"]` | `ota_no_space` |
| HTTP 下载（含 404/500/超时） | `["download"]` | `ota_http_XXX` / `ota_timeout` |
| 下载后 size 不符 | `["download"]` | `ota_size_mismatch` |
| CRC 校验失败 | — | `ota_crc_mismatch` |
| fota 写入失败 | — | `ota_flash_write` |
| OTA 任务异常（API 缺失等） | `["internal"]` | `ota_internal` |

> 下载失败 → 只发 otaDownloadAck，不发 otaVerifyAck；CRC 失败 → 先 ack success 再 ack verify fail。

### 7.4 并发保护

升级进行中（busy=true）：
- 再下发 OTA → `fail:["busy"]`；
- 下发 `sys_action: reboot/factoryReset` → cfg.on_set 里拦截，setack `fail:["busy"]`，同时 `sys_last_error="ota_busy"`。

---

## 8. 时间同步

`wireless/4g/sntp.lua` 负责对时：
- IP_READY 后自动触发；
- 对时成功 1 小时后再试一次；
- 对时失败 10 秒后重试；
- **上报有硬门限**：`TIME_VALID_MIN = 1600000000`（≈2020-09-13）。时间未同步前 report 拒绝任何 real/change/realIndex 上报，避免把 2000 年的假时间戳发到 broker；
- **DI 唤醒与 indexReal 同样受时间门限保护**。

---

## 9. 异常处理

| 场景 | 表现 |
| --- | --- |
| broker 断线 | basic.lua 各路独立等待 5s 后重连，采集/从站继续工作 |
| 下行队列满（32 条） | receiver 不丢弃，只 warn；broker 端负责限流 |
| 上行队列满（64 条） | sender 丢弃 + warn，继续维持采集链路 |
| 485 问答超时（EPM u1） | uart_lock 超时释放，主站继续下一个从机 |
| 从站口 60 秒无请求（EPM u2 / EHV u2） | hardware.lua 把 `silent_timeout` 端口的超时日志降级为 `log.debug` |
| 点表未配置/未注册/校验失败 | main.lua 打印原因并跳过 485/采集/从站/上报业务，网络、MQTT、OTA 仍无条件启动，可通过 `/s2` 远程改点表编号后重启恢复 |
| 板型未知（rtos.bsp() 不含 EPM/EHV） | main.lua 停止初始化所有硬件，只打印日志（EPM GPIO21/22 在 EHV 上是继电器，不动好过错误动） |
| 下行坏 JSON / 未知 type | 只 warn，不崩；MQTT 不发任何应答 |

---

## 10. 配置持久化

所有 `/s2/${SN}` set 的参数都会落盘，但分两个文件：

| 文件 | 内容 | 恢复出厂 |
| --- | --- | --- |
| `/gateway_cfg.json` | 业务参数（串口、上报、MQTT 等） | 删除 |
| `/site_cfg.json` | 站点身份（`project_id` / `point_table_id` / `up_slave_addr` / `meter_index`） | **保留文件**；项目重置为 `needSetProjectId`，EHV 的 `vfd_table_id` 重置为 7，EPM 的 `point_table_id` 重置为 9999，`up_slave_addr` / `meter_index` 保留；另有 `.bak` 备份，写坏时可回退 |

恢复出厂时除删除配置文件外，还会在重启前向 `/d3/${SN}` 发一条空 payload + retain=1 的消息，清除 broker 上保留的在线心跳（设备离线时发不出去，需平台按 `ts` 老化处理）。

`config.lua` 启动时：
1. 读 `/gateway_cfg.json`：存在则加载，不存在则建**空文件**（不写默认值，保证点表/profile 默认能生效）；
2. 读 `/site_cfg.json`：不存在则按板型默认值创建（EPM：`9999/1/1`；EHV：`up_slave_addr=240`、`meter_index=1`）；
3. 读取参数时分层回退：**用户显式设置过 > 点表 port_override > profile 默认**；换表时的整组覆写（见 3.2.1）会把点表值写成"用户显式设置过"，因此正常运行期实际以配置文件为准，`port_override` 只在换表那一刻生效、并作为兜底；
4. 旧版配置文件会自动迁移（删除与 profile 相同的串口键、把 `point_table_id` 搬到 site 文件）。

### 首次启动时的默认值

| 参数 | 默认值（EPM / EHV 分别按 profile 裁剪） |
| --- | --- |
| uX_baudrate | 9600 |
| uX_databits | 8 |
| uX_stopbits | 1（全部端口），点表可覆盖 |
| uX_parity | N |
| upload_interval_min | 5 |
| change_check_sec | 5 |
| report_real_enable | true |
| report_change_enable | true |
| u2_reply_delay_ms | 0（从站应答延时，0 = 立即回包，实时生效） |
| modbus_trace_enable / minutes / port | 0 / 10 / both（仅 RAM，重启恢复） |
| project_id | `needSetProjectId`（未配置时只启动 A 链路） |
| point_table_id | 9999（仅 EPM，出厂未配置哨兵值；2=热泵 3=西安电表 4=热表 5=德力西 6=温度传感器 8=安科瑞电表 9=环宇电气电表 10=湖北庄新款热表 11=大连180GMC热泵） |
| up_slave_addr | EPM 1 / EHV 240 |
| meter_index | 1（EPM / EHV） |
| write_through_en / mqtt_do_en | true |
| local_sample_ms | 500（仅 EHV） |

### 复位后生效的参数

串口波特率/数据位/停止位/校验位、`local_sample_ms`、`project_id`，以及 EHV 的 `vfd_table_id`、EPM 的 `point_table_id` 和两板的 `up_slave_addr` / `meter_index`，修改后需重启才生效（`sys_need_reboot="1"`）。
上报周期、变化检测周期、上报开关、从站应答延时 `u2_reply_delay_ms`、`modbus_trace_*` **不需要重启**（每轮循环或每笔应答实时重读参数）。

---

## 11. Lua 陷阱与已知坑（踩过的）

| 陷阱 | 现象 | 解决 |
| --- | --- | --- |
| `gpio.get()` 返回 0 或 1，而 Lua 中 `0 == true` | `v and 1 or 0` 永远得 1，DI 全高 | 改成显式 `(v == 0) and 0 or 1` |
| 设备 id 是数字（`slave_dev`），但 JSON 对象 key 永远是字符串 | JSON `"240"` 查不到 store.regs_by_tag[240] | `norm_dev()` 把字符串 key 转回数字再查 |
| real 整点对齐算好 boundary 后 NTP 校时跳变 | 把 2000 年算好的 boundary 用 2020 年时间戳上报 | 每次循环重新计算 next_boundary，且 `TIME_VALID_MIN` 把门控 |
| CRC32 参数 0xFFFFFFFF 在 32 位 Lua 上溢出 | 转字符串 hex 手动解析，最后 `& 0xFFFFFFFF` | 按位与取低 32 位 |
| require 扁平命名 | 打包后目录扁平化，**文件名必须全局唯一**（`up.lua` / `ack.lua` / `report.lua` / `cfg.lua` 都不允许重名） | 两个 profile 分别命名，其它文件全局唯一 |

---

## 12. 构建与下载

1. 用 LuatOS 工具链打开工程根目录；
2. 对 EPM 板：选择 Air780EPM 固件包，完整下载；
3. 对 EHV 板：选择 Air780EHV 固件包，完整下载；
4. 打包脚本（`platform.ini`）在两个板上完全相同，差异靠运行时 `rtos.bsp()` 识别。

### 开机日志关键行

```
[main] 工程名称: Project
[main] 固件版本: 1.261229.2
[main] 当前模组: RDA780EPM
[board] 识别到板型 EPM bsp=RDA780EPM
[config] 站点配置已加载 文件=/site_cfg.json
...
[master] 主站轮询启动 串口=u1 轮询间隔=5000ms
[master] 轮询成功 dev=1 fc=0x03 addr=7 qty=1
[master] 点表快照 ...
[mqtt.main] subscribe success
[mqtt.main.A] ...
[sntp] 时间同步成功 2026-12-29 20:54:00
```

---

## 13. 已移植功能清单（10 块）

| # | 块 | 涉及文件 | 状态 |
| --- | --- | --- | --- |
| 1 | 地基 | board.lua / profile_* / config.lua / ext_wdt.lua / net_led.lua / reset_btn.lua | ✅ |
| 2 | 数据层 | point_schema.lua / runtime_v2.lua / point_store.lua / addr_index.lua / collector.lua / uplink_read.lua / uplink_write.lua / data_src.lua / mqtt_write.lua | ✅ |
| 3 | Modbus 基础 | core.lua / hardware.lua / uart_lock.lua | ✅ |
| 4 | 主站采集 | master.lua（EPM 仪表/电表/热表 + EHV 变频器共用；写穿透收在 main.lua 的 write_485） | ✅ |
| 5 | 从站应答 | slave.lua | ✅ |
| 6 | EHV 本地 IO | di.lua / do.lua / sampler.lua（DO 写入由 main.lua 的 EHV writer 分发） | ✅ |
| 7 | 网络 + MQTT 链路 | net_4g.lua / sntp.lua / net_watchdog.lua / basic.lua / sender.lua / receiver.lua | ✅ |
| 8a | 上行协议 | up.lua / ack.lua / report.lua（real / change / realIndex） | ✅ |
| 8b | 下行协议 + OTA | down.lua / cfg.lua / ota.lua | ✅ |
| 9 | 扩展链路 | company.lua（B 公司项目）/ modbus_trace.lua（/d4 远程抓包）/ alive.lua（/d3 心跳） | ✅ |

### 未实现（原工程也没有）

- `/scr/${SN}` 的 `his` 历史召回、`ctr` 通用控制（目前只打占位日志，不回 ack）；
- OTA 断点续传（当前为整包复用，无 Range 请求）；

### 当前限制（已知，按需扩展）

- **MQTT 与 Modbus 上行是两套换算**：`mqtt_conv` 只作用于 MQTT 上报值，Modbus 上行按 `views[].conv` 编码。要做成同单位，应把换算放进策略（如 3 号表 `scale`、9 号表 `signed_ptct`），视图 `conv` 留空；
- **派生点策略目前有五类**：`pos_neg`（有符号量拆成正/负两个非负上行量，用于 3/5 号表功率）、`scale`（线性 `v×k+b`，用于 3 号表功率、9 号表电能）、`scale_ptct`（按运行期读到的 PT/CT 变比放大，用于 8 号表电能）、`signed_ptct`（符号拆分 + 变比 + 单位换算三合一，用于 9 号表功率）、`gmc`（180GMC 状态字/模式/设定值/水流位，用于 11 号表）。其它运算（求和、多源运算等）仍需新增策略文件并在 `strategy_registry` 登记；
- **策略可用 `(nil, errcode)` 表达失败原因**：`point_store` 会把第二返回值当作点位错误码透出（如 `0x0B`），上行读据此回对应异常码；只返回单值的策略行为不变；
- **无上行视图但未标 `internal` 的采集点仍会被 MQTT 上报**：`data_src` 遍历 `rt.point_ids()`，会带上 3 号表 `p_raw`、8 号表 `energy_forward_raw`/`pt_ratio`/`ct_ratio` 这类内部源点，上位机按协议总表忽略；标了 `internal` 的点（如 11 号表 `*_raw`）则完全不发布；若以后要求更细的点位级过滤，需要额外标记；
- **EHV 的 mqtt_do_en 只拦截 MQTT 下行**：Modbus 上位机走 u2 写 DO 不受此开关影响。如需要"什么都不能写 DO"的硬锁死，需新增更狠的开关（如 `do_write_en`）放在 `do_write.lua` 入口处；
- **上报数据层未就绪时不回 setack**：`runtime_v2.init()` 失败（点表未配置/未注册/校验不过）时，MQTT 下行 set 会直接 return，服务器等超时无响应。现场通过开机日志判断（"数据层未启动，业务已跳过"）；
- **设备数据 set 失败不写 sys_last_error**：只有网关参数写入失败才写 sys_last_error。设备数据写入失败（485 超时、tag 只读、值非法等）只体现在 setack 的 fail/not_found 数组里，服务器需在 setack 里查错；
- **FC10 原子性只覆盖“参数预校验”**：数值非法时整帧拒写；总线超时/从机异常仍可能部分写入；
- **FC0F 不支持非连续线圈**：一次批量写要求所有线圈可写且地址连续，否则回 02；
- **只写点不轮询**：`rw="w"` 的点初始缓存为 `0xFFFF`、内部错误码 0x08，上行读返回 0x06（从站忙）属预期。

---

## 14. 原厂支持渠道

- LuatOS 官方社区：https://wiki.luatos.com/
- Air780 模组手册：LuatOS 文档 → Air 系列 → Air780EPM / Air780EHV
- 工程原始两套固件与现场资料在 `_extra/`、`_fw_epm/`、`_fw_ehv/` 目录下，均已加入 `.gitignore`，不纳入版本管理。

---

## 15. 问题修复记录

### 2026-12-29 点表精简、双 MQTT 与远程抓包（当前版本 `1.261229.2`）

- **3/4/5 号点表精简**：3 号西安电表改为 3 个下行地址 / 5 个寄存器（0x07/0x1D/0x1F），电能原值透传、功率改用策略 `scale` ×0.1（早期 ×0.8 会把 22095 读成 17676，已移除）；4 号热表改为 6 点 / 12 寄存器 / 4 个地址块；5 号德力西改为 3 个地址 / 5 个寄存器。删除所有无上行视图的仅采集点，显著降低每轮轮询开销。
- **新增点表**：8 号安科瑞 DTSD1352/KC（U1 从站 59，10 条独立 FC03，U2 仅 46401）；9 号环宇电气（0x00 起 43 字，MQTT 48 点，`signed_ptct` 功率）；10 号湖北庄热表（CDAB 浮点，REG119/113）；11 号大连 180GMC（19200，三组 FC03，`gmc` 策略，上行沿用 2 号布局）。
- **策略扩展**：新增 `scale`（线性 `v×k+b`）与 `gmc`（状态字/模式/设定值/水流位），注册表共 5 个策略；仍按需字面量 require，未引用的策略不打包加载。
- **点表模型统一**：采集点用 `downlink`、上行用 `views`、派生用 `from/strategy/args`；meta 新增 `up_dev_id`、`stride`、`separate_reads`、`poll_ranges`；点位新增 `mqtt_unit/mqtt_conv`、`read_conv`、`constant`、`trigger_value`、`internal`。
- **2 号热泵**：新增 1#/2# 压机电流（下行 1079/1111，MQTT ×0.1 A）；温度设定改为单寄存器 Int16，原第二字只读补零，兼容现场连续读。
- **MQTT 双链路**：新增 B 公司项目链路（`company.lua`），只处理本机 SN、上行到 `/d/<project_id>`；A 保留运维链路，心跳、配置、抓包只跟随 A。项目未配置时只启动 A。
- **Modbus 远程抓包**：新增 `modbus_trace_enable/minutes/port` 三个 RAM 参数与 `/d4/${SN}` 诊断主题，U1/U2 原始帧可按轮/按秒上报，到期自动关闭，详见 `MODBUS_TRACE.md`。

### 2026-12-08 点表重构与从站写入加固

- **热泵 2 号点表**：按 `_extra` 点位表 `05-热泵主机 (修改)` 重写为 15 个源点 + 5 个上行 Real 派生点；上行改为四段分区 `{ do, di, ai, ao }`，每台 +100；修复 9 个“1 对 1”点漏写 `s_addr` 导致的上电崩溃（`store.lua: attempt to perform arithmetic on a nil value`）；`store.init` 增加 `s_addr` 缺失校验，点表错误时只打日志不崩。
- **上行缓存按 `reg_type` 分区**：改为 `cache_b[dev_id][reg_type][n_addr]`，解决 DI 3200 与 DO 3200 同 PDU 互相覆盖的问题；slave 读写统一按功能码换算 `reg_type`。
- **写派生点**：支持上位机对 Real 派生点（热泵 `*_set_temp_up`）反向写回 int16 源点，含 NaN/Inf/越界校验，非法返回 03。
- **FC10 写前预校验**：多组写寄存器在拿 u1 锁前统一校验，任一组非法则整帧不写，避免“失败帧里前半段已写入”。
- **3 号电表点表**：37 个点、FC03 只读、`up_base=6400`；电能 f32×0.8、功率派生 f32×0.08。实测下行 37 个寄存器 + PT/CT 读取正常，上行 6400/6402/6404/6406 数值正确。（该方案已于 2026-12-24 精简为 3 个地址 / 5 个寄存器，见上一条）
- **调试快照**：主站每轮轮询结束打印当前点表全量快照（`DEBUG_DUMP_POINTS`，每行 8 个 `tag=值`），跟随 `point_table_id` 自动切换，2~11 通用。

### 2026-11-19 串口等帧无总超时导致 u1 锁可能永久占用

- 问题：`modbus/hardware.lua` 的 `port_wait_response` 阶段 2 只判断“总线静默 8ms”作为帧结束条件，没有总超时。总线持续噪声、A/B 浮空或从机连续吐数据时，静默条件永远不成立，函数永不返回，持有 u1 锁的调用方（主站轮询 / 写穿透 / 从站应答）随之永久卡死。由于 `ext_wdt` 是独立任务仍在正常喂狗，外部看门狗不会复位，表现为“设备在线但不再采集、不再应答”的静默故障。
- 修改：阶段 2 增加总超时（复用 `timeout_ms`）。超时后打印 `帧未结束，强制丢弃` 的 warn，清空 `resp_buffer` 并按超时返回 `nil, -1`。
- 副作用：正常从机响应在 1~20ms 内收完，不会触发该上限，行为不变；异常场景下单次事务最多多消耗约一个 `timeout_ms`，随后按超时失败处理，半帧不会被误当成有效数据。
- 预期结果：u1 锁持有时间被封顶，总线异常后主站轮询与写穿透能自行恢复，不再出现永久停摆。

### 2026-11-19 MQTT qos>0 在途消息无 ACK 超时导致上行队列堵死

- 问题：`wireless/mqtt/sender.lua` 中 qos>0 的消息发出后进入 `send_item`，只有收到 msgid 匹配的 `PUBLISH_OK` 才会推进；msgid 不匹配仅打印 warn。若 broker 已收到但 ACK 丢失、而连接又未断开，`send_item` 会永久占位，后续所有上行消息都无法发送，只有等 MQTT 断线重连才恢复。
- 修改：为 `send_item` 记录发送时刻，sender task 在有在途项时每秒检查一次；超过 `ACK_TIMEOUT_MS`（10s）未收到 ACK 时，按失败计数重试，重试达到 `MAX_RETRY`（3 次）后回调失败并丢弃，队列继续发送下一条。迟到的旧 msgid ACK 仍按原有逻辑忽略。
- 副作用：弱网下可能出现重复投递（qos1 本身是 at-least-once，平台可按 `t`/`mid` 去重）；单条消息最坏多等待约 30s 后丢弃，但不影响后续消息。qos0 上行不受影响。
- 预期结果：ACK 丢失或 msgid 异常不再导致“在线但永久不上报”，发送队列可自愈。

### 2026-11-19 写穿透失败后缓存被写入请求值（已知问题，暂不修复）

- 现象：`modbus/slave.lua` 在写穿透超时/解帧失败时，仍调用 `store.write_by_a(dev_id, s_addr, req.value, errcode)`，把“期望值”连同异常码写进缓存。
- MQTT 侧风险：`real/change` 上报时 `v` 取缓存值、`q` 取异常码。若平台只解析 `v`、忽略 `q`，会看到“参数已改成新值”的假象，而现场从机实际未执行；正常一轮采集后会覆盖为真实值，但若从机离线或采集持续失败，该假值会长期保留。
- Modbus 侧表现：`handle_read` 发现任一点 errcode 非 0 即整段返回异常码，因此上位机不会读到假值，但同一次块读中的其它正常点也会连带变成异常。
- 处理决定：小批量试点阶段暂不修改；后续修复方向为“写失败不覆盖原缓存值，仅标记异常”，并确保读取异常只影响对应点位。

### 2026-11-19 远程切换点表后不自动重启（已知行为，暂不修复）

- 现象：平台 set `point_table_id` 成功后只把 `sys_need_reboot` 置为 `"1"`，设备不会自动重启；本地按住复位键才会重启。
- 影响：若平台忘记再下发 `sys_action:reboot`（或现场未断电重启），设备会继续按旧点表采集和上报，表现为“参数已改但没生效、点位不对、大量读超时”，不会越界访问或崩溃。
- 处理决定：小批量试点阶段保持现状，由平台在切换点表后补发 `sys_action:reboot`；后续可考虑在 `point_table_id` 变更且 `setack` 成功后自动延时重启。
