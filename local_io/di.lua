--[[
@module  di
@summary 4 路 DI 采集驱动（仅 EHV 加载）
@version 1.0
@date    2026.11.18
@usage
引脚来自 board.profile.di_pins，顺序即 CH1~CH4。
硬件：上拉输入，外部干接点闭合到 GND 时引脚读到 0，断开时读到 1。
对外返回"接点状态"（与引脚电平相反）：闭合/接通 = 1，断开 = 0。
]]

local board = require "board"

local pins = board.profile.di_pins or {}

local _M = {}

-- 初始化：全部配置为上拉输入
function _M.init()
    for i = 1, #pins do
        gpio.setup(pins[i], nil, gpio.PULLUP)
    end
    log.info("di", "初始化完成", "通道数=" .. #pins)
end

-- 读取指定通道，返回接点状态 0/1（1=接通，0=断开）；通道非法返回 nil
function _M.get(ch)
    local pin = pins[ch]
    if not pin then
        return nil
    end
    local v = gpio.get(pin)
    if v == nil then
        return nil
    end
    -- 上拉输入，引脚电平与接点状态相反：闭合到 GND = 低电平 = 接通
    -- 这里统一翻成接点状态，上位机/MQTT 看到的都是 1=接通、0=断开
    -- 注意：Lua 里 0 是真值，不能写 v and 1 or 0
    if v == 1 or v == true then
        return 0
    end
    return 1
end

return _M
