# Modbus 远程抓包协议

EPM、EHV 共用。将下文的 SN 替换为网关实际序列号，包括 JSON 的设备键。
先订阅 `/d4/SN` 和 `/d2/SN`，再向 `/s2/SN` 发送普通非保留消息。
若 broker 限制主题权限，需允许网关发布、诊断客户端订阅对应的 `/d4/SN`。

## 开启、读取和关闭

开启两路，持续 10 分钟。

```json
{"t":"set","d":{"SN":{"mid":"101","modbus_trace_enable":1,"modbus_trace_port":"both","modbus_trace_minutes":10}}}
```

读取当前配置。

```json
{"t":"call","d":{"SN":{"mid":"102","ts":["modbus_trace_enable","modbus_trace_port","modbus_trace_minutes"]}}}
```

立即停止。

```json
{"t":"set","d":{"SN":{"mid":"103","modbus_trace_enable":0}}}
```

参数通过 `/d2/SN` 返回，沿用 setack、callack、change，值为字符串。
开关为 0 或 1，端口为 u1、u2 或 both，时长为 1～60 的整数分钟，默认分别为 0、both、10。
三项只保存在 RAM，组内任一值非法则整组拒绝。启用期间重设任一项会清空旧批次并重新计时。
到期自动关闭，在线时发送 change。重启恢复默认，断网期间计时继续，重连时全量参数反映当前状态。

## 抓包消息

`/d4/SN` 每条消息只含一种交互。下例为一次 U1 无应答。

```json
{
  "cmd":"modbusTrace","port":"u1","kind":"poll","round":125,
  "seq":42,"part":1,"parts":1,"ts":1798000001,"cost_ms":820,
  "total":1,"ok":0,"fail":1,"ignored":0,"dropped":0,
  "frames":[
    {"ts":1798000000,"tick_ms":95000,"ms":800,"dev":1,"fc":3,
     "addr":0,"qty":2,"tx":"010300000002C40B","rx":"","status":"timeout"}
  ]
}
```

| port | kind | 频率 | 请求 | 应答 |
|---|---|---|---|---|
| u1 | poll | 从下一完整轮开始，轮结束上报，带 round | tx | rx |
| u1 | write | 写穿透，每秒汇总 | tx | rx |
| u2 | slave | 每秒汇总 | rx | tx |

- 无交互时不发空包。每次启动后 seq 递增，按 SN、seq 和 part 重组，part 从 1 开始。重启后清空旧分包。每包最多 4 条，批次统计在各分包重复，不能重复累加。
- 顶层 ts 为打包时的 Unix 秒，cost_ms 为采集批次经过的毫秒。帧 ts 为交互开始的 Unix 秒，tick_ms 为网关本机毫秒计数，可在同一次开机期间对照 U1、U2。未校时时以本机计数为准。
- U1 从提交发送前计时至收到并解析应答或超时。U2 从取到完整请求计时至提交应答，包含配置的应答延时。ms 不代表物理线上的精确传输时间。
- tx、rx 为网关视角的十六进制 RTU 帧，含 CRC。空字符串表示无对应帧。tx 表示交给发送接口的字节，不能证明对端已收到。请求中的地址为原始零基地址。坏帧的 dev、fc、addr、qty 仅供参考，缺字节时可能省略。
- status 可为 ok、timeout、frame_timeout（未等到静默，保留残帧）、crc_error、length_error、fc_error、addr_error、param_error、exception_error、decode_error、exception、send_error、ignored（非本机地址）、broadcast（广播无回包）、no_reply。exception 字段为从站异常码，err 为网关解码错误码。广播计入 ok，ignored 单列，total = ok + fail + ignored。统计仅描述帧交互，不保证业务值正确。
- 每批最多缓存 48 条，超出数计入 dropped，单方向超过 256 字节保留前 256 字节并置 truncated。独立低优先级队列最多 16 包或 16 KiB，QoS 0、不保留、不重试。拥塞可能缺包，可检查 seq 和 parts。停止、掉线时清空未发送记录。获取串口锁失败或组帧失败时未发生通信，不生成抓包记录。
