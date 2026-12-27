--[[
@module  topics
@summary MQTT 主题模板（唯一的 topic 字符串来源）
@version 1.0
@date    2026.11.13
@usage
与公司内部 MQTT 协议一致（协议文档 mqtt协议内容.md）。
所有上行/下行 topic 集中在这里定义，basic.lua 的 SUB_TABLE、
sender 发布时的 topic 都从这里拿，避免散落在多处。

topic 格式：/{动作}/{sn}
  sn = 模组 UID（mcu.unique_id():toHex()，8 字节 → 16 位 hex）
]]

local topics = {}

-- 模组唯一标识（UID 已验证 8 字节，16 字符 hex）
local SN = mcu.unique_id():toHex()
topics.SN = SN     -- 网关自身作为"虚拟设备"时的设备 id

-- ============================================================
-- 下行订阅（broker → 设备）
-- ============================================================
topics.SUB_DATA    = "/s/" .. SN     -- 主业务下行：call（查询）、set（写入）
topics.SUB_CONTROL = "/scr/" .. SN   -- 控制下行：indexReal、his、ctr
topics.SUB_CFG     = "/s2/" .. SN    -- 网关自身参数下行：call（读）、set（写）

-- 订阅表同时作为接收白名单，新增管理主题默认只对 A 开放。
topics.SUB_TABLE = {
    [topics.SUB_DATA]    = 0,
    [topics.SUB_CONTROL] = 0,
    [topics.SUB_CFG]     = 0,
}

topics.SUBSCRIPTIONS = {
    A = topics.SUB_TABLE,
    -- B 项目订阅在 A 启动后注册，未配置时无 B 入口。
}

-- ============================================================
-- 上行发布（设备 → broker）
-- ============================================================
topics.UP_DATA         = "/d/" .. SN    -- 实时数据：real / change / callack / setack / realIndex
topics.UP_CONTROL_ACK  = "/dcr/" .. SN  -- 控制应答：indexRealAck / hisAck / ctrAck
topics.UP_CFG          = "/d2/" .. SN   -- 网关自身参数：callack / setack / change
-- 在线心跳：qos=1、retain=1，payload 为 {"ts":"<unix 秒字符串>"}
-- retain 由 broker 保存最新一条，平台新订阅/重连时立即收到，用 ts 新鲜度判断在线
topics.UP_ALIVE        = "/d3/" .. SN

-- 以后扩展用（占位）
-- topics.UP_OTA    = "/do/" .. SN
-- topics.SUB_OTA   = "/so/" .. SN

topics.UP_TRACE = "/d4/" .. SN  -- U1/U2 Modbus 抓包，QoS 0，不保留

return topics
