-- 没有项目时慢闪，已配置但未全部在线时快闪，双在线常亮。
local half_period = require("config").active_project and 50 or 1000
local board   = require "board"
local profile = board.profile

local LED_PIN = profile and profile.led_pin

if not LED_PIN then
    log.warn("net_led", "本板未定义 LED 引脚，跳过")
    return {}
end

-- 当前连接状态（默认离线，先快闪着等）
local mqtt_online = false

-- 事件回调（只改状态，task 负责刷灯）
sys.subscribe("MQTT_ALL_ONLINE", function(online)
    if mqtt_online ~= online then
        mqtt_online = online
        log.info("net_led", online and "双 MQTT 在线 → 常亮" or "MQTT 未全部在线 → 快闪")
    end
end)

-- 主 task：根据状态决定灯行为
local function net_led_task()
    gpio.setup(LED_PIN, 0, gpio.PULLDOWN)

    while true do
        if mqtt_online then
            -- 常亮：设 1，然后睡一个长周期，醒来再确认状态没变
            gpio.set(LED_PIN, 1)
            sys.wait(1000)
        else
            -- 依照启动时的项目状态闪烁
            gpio.set(LED_PIN, 1)
            sys.wait(half_period)
            gpio.set(LED_PIN, 0)
            sys.wait(half_period)
        end
    end
end

sys.taskInit(net_led_task)
log.info("net_led", half_period == 50 and "等待双连接，快闪" or "项目未配置，慢闪")
