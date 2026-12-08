--[[
@module  main
@summary Air780 EPM / EHV 二合一网关固件入口
@version 1.0
@date    2026.11.18
@usage
]]

require "sys" 

PROJECT = "air780EpmEhvCombo_XiAn_1"
VERSION = "1.0001"

pm.ioVol(pm.IOVOL_ALL_GPIO, 3300)

-- 日志开关：放开只输出error
-- log.setLevel(log.LOG_ERROR) 

-- 启动信息（用 error 级别，日志被屏蔽时仍能打印）
log.error("main", "====================================================")
log.error("main", "====================================================")
log.error("main", "工程名称: " .. PROJECT)
log.error("main", "固件版本: " .. VERSION)
log.error("main", "当前模组: " .. rtos.bsp())
log.error("main", "芯片SN: " .. mcu.unique_id():toHex())
log.error("main", "====================================================")
log.error("main", "====================================================")

-- 1. 板型识别：必须最先，后续所有硬件资源都依赖它
local board = require "board"

if not board.is_known then
    -- 未知板型：只打印，不初始化任何硬件，避免误操作 GPIO
    log.error("main", "未知板型 bsp=" .. board.bsp .. "，已停止硬件初始化")
else
    -- 2. 配置：默认值按板型裁剪，require 即加载/落盘
    require "config"

    -- 3. 数据层：点表展开 + 缓存初始化（显式调用，采集侧不再负责 init）
    local store    = require "store"
    local pt       = require "point_table"
    local data_ok  = store.init(pt)
    if not data_ok then
        -- 点表有误时不启动业务，但仍然喂狗/闪灯，避免变成复位循环
        log.error("main", "store 初始化失败，点表有误；已跳过业务，仅保活")
    end

    -- 4. 设备支撑（无论数据层是否就绪都要运行）
    require "ext_wdt"
    require "net_led"
    require "reset_btn"

    -- 5. 传输层：按板型动态初始化 1~N 路 485
    if data_ok then
        local hardware = require "hardware"

        -- 点表可声明运行期端口覆盖（如电表点表把 u1 改成 8N1），必须在 init 之前
        if pt.meta.port_override then
            hardware.set_port_override(pt.meta.port_override)
        end

        hardware.init()

        -- 6. 采集链路（板型相关）
        if board.is_epm then
            -- EPM：u1 互斥锁 + 485 写穿透 + 主站轮询
            require "uart_lock"

            local write_through = require "write_through"
            store.set_writer(write_through.write)

            require "master" 
        else
            -- EHV：本地 DI/DO 采集，写入 store 后由从站/上报消费
            local di_mod = require "di"
            local do_mod = require "do"

            di_mod.init()
            do_mod.init()

            store.set_writer(require("do_write").write)
            require "sampler"
        end

        -- 7. 从站应答（两板共用，走 u2）
        require "slave"

        -- 8. 网络与 MQTT 链路（两板完全相同）
        require "net_4g"
        require "sntp"
        -- require "net_watchdog"   -- 网络看门狗：需要时再放开
        require "basic"

        -- 9. 上行协议：real / change / realIndex（两板共用，数据源来自 store）
        require "report"
    end
end

sys.run()
