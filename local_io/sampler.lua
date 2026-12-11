--[[
@module  sampler
@summary 本地 IO 采样任务：把 DI/DO 状态定时写入新模型缓存（仅 EHV 加载）
@version 2.0
@date    2026.12.12
@usage
采样周期取配置项 local_sample_ms（默认 500ms）。

采样对象：点表中 kind="local_gpio" 的下行点（collector.local_blocks() 已按点分块）
  下行 rw="r"  → di.get(ch)      本机 4 路 DI
  下行 rw="rw" → do.get(ch)      本机 DO 状态表（不读 GPIO，GPIO3 读回不可靠）

写入走 rt.on_poll -> collector -> point_store，与 485 采集完全同一条路径：
  - 上行从站（u2）能读到实时值
  - MQTT 的 call 能读到不超过一个采样周期的值
  - report 的变化检测按自己的 change_check_sec 比较缓存

DI 跳变时额外 publish MQTT_REPORT_WAKE：
  change 检测默认 5 秒一轮，短于 5 秒的脉冲会被整段漏掉，必须主动唤醒。
]]
local rt     = require "runtime_v2"
local config = require "config"
local di     = require "di"
local do_mod = require "do"

sys.taskInit(function()
    sys.wait(1000)

    while not rt.ready do
        sys.wait(500)
    end

    local period = tonumber(config.get("local_sample_ms")) or 500
    log.info("sampler", "本地采样启动", "周期=" .. period .. "ms",
             "采样点=" .. #rt.local_blocks())

    local last_di = {}

    while true do
        for _, blk in ipairs(rt.local_blocks()) do
            local words = {}
            local errcode = 0

            for _, it in ipairs(blk.points) do
                local p  = rt.get_point(it.pid)
                local dl = p and p.downlink
                local v

                if not dl or dl.ch == nil then
                    errcode = 0x04
                elseif dl.rw == "r" then
                    v = di.get(dl.ch)
                else
                    v = do_mod.get(dl.ch)
                end

                if v == nil then
                    errcode = 0x04
                    v = 0
                end
                words[it.offset + 1] = v

                -- DI 跳变：打日志并唤醒上报 task，避免短脉冲被漏报
                if errcode == 0 and dl and dl.rw == "r" and last_di[it.pid] ~= v then
                    last_di[it.pid] = v
                    log.info("sampler", "DI 变化", tostring(it.pid) .. "=" .. v)
                    sys.publish("MQTT_REPORT_WAKE")
                end
            end

            rt.on_poll(blk, words, errcode)
        end

        sys.wait(period)
    end
end)
