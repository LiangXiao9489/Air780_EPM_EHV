--[[
@module  alive
@summary MQTT 在线心跳（retained message）：连接成功后立即发一次，之后每 60s 一次
@version 1.0
@date    2026.12.22
@usage
require 即启动一个 task，向 /d3/${SN} 发布 {"ts":"<unix 秒字符串>"}，qos=1、retain=1。
broker 会保存该主题最新一条，平台新订阅或重连时立即收到，用 ts 新鲜度判断设备是否在线。

发送时机（"不发的时机"比"发的时机"更重要）：
1、连接成功（basic.lua 的 "MQTT_CONNECTED"）→ 立即发一条；
2、已连接常驻 → 每 60s 一条；
3、断线（"MQTT_DISCONNECTED"）→ 完全不入队。sender 队列断线不丢、重连补发，
   若断线期间继续入队，旧心跳会挤占队列（上限 64，满了丢最旧）并挤掉真实数据；
4、校时完成前（os.time() < 2020-09-13）→ 不发，避免把 2000 年假时间戳写进 retained。

注意事项：
1、心跳走 sender 队列，与 real/change 共用串行发送通道，单条约几十字节，流量可忽略；
2、不受 report_real_enable / report_change_enable 开关影响，两者互相独立；
3、平台侧离线判定阈值建议 ≥ 3 个周期（180s），一次 OTA 重启就有十几秒的 ts 空洞；
4、retained 重投递时 retain 标志为 1，平台不能当新事件重复计数。
]]

local topics = require "topics"
local sender = require "sender"
local config = require "config"

local alive = {}

-- 心跳周期（毫秒）
local PERIOD_MS = 60000

-- 校时门限：未校时 os.time() 停在 2000-01-01，假时间戳不能进 retained
-- 1600000000 ≈ 2020-09-13 12:26:40 UTC
local TIME_VALID_MIN = 1600000000

-- 连接事件唤醒用（MQTT_CONNECTED 时 publish，让 task 立刻发一条）
local WAKE_TOPIC = "MQTT_ALIVE_WAKE"

-- 断线期间不入队：只在 true 时发布
local connected = false

local function send_alive()
    if not connected then return end

    local now = os.time()
    if now < TIME_VALID_MIN then return end

    -- qos=1、retain=1：broker 存档该主题最新一条
    sender.publish(topics.UP_ALIVE, json.encode({ ts = tostring(now) }), 1, 1)
    log.info("mqtt.alive", "心跳已入队", "ts=" .. tostring(now))
end

local function alive_task()
    while true do
        -- 1. 断线期间阻塞等连接事件；5s 兜底轮询，防止连接事件早于本 task 就绪
        while not connected do
            sys.waitUntil(WAKE_TOPIC, 5000)
        end

        -- 2. 校时完成前不发，每秒重试一次；期间断线则退出等待
        while connected and os.time() < TIME_VALID_MIN do
            sys.wait(1000)
        end

        -- 3. 连上后立即发一条
        send_alive()

        -- 4. 周期等待；连接事件会提前唤醒（重连后立刻补发）
        sys.waitUntil(WAKE_TOPIC, PERIOD_MS)
    end
end

-- 清除 broker 上保存的 retained 心跳：MQTT 规范里 retain=1 + 空 payload 即删除该主题保留消息
-- 设备退网/恢复出厂后必须清一次，否则平台上该 SN 会永久残留一条旧心跳，被误判为"长期离线"
function alive.clear()
    sender.publish(topics.UP_ALIVE, "", 1, 1)
    log.warn("mqtt.alive", "已请求清除 retained 心跳", "topic=" .. topics.UP_ALIVE)
end

sys.subscribe("MQTT_CONNECTED", function()
    connected = true
    sys.publish(WAKE_TOPIC)
end)

sys.subscribe("MQTT_DISCONNECTED", function()
    connected = false
end)

-- 恢复出厂（MQTT sys_action 指令 / 长按 7 秒按键两条路径都走 config.factory_reset）
-- 时先清掉 broker 上的保留消息，再由配置层等待 800ms 后重启
config.set_pre_reset(alive.clear)

sys.taskInit(alive_task)

return alive
