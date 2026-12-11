--[[
@module  main
@summary Air780 EPM / EHV 二合一网关固件入口
@version 1.0
@date    2026.11.18
@usage
]]

require "sys" 

PROJECT = "Epm"
VERSION = "1.261209.3"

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
    local cfg = require "config"

    -- 3. 数据层：
    --    旧格式点表（1/2/4/5）走 store；
    --    3 号点表已迁移到新模型，走 runtime_v2（自动按点表格式识别，无需配置开关）
    local store, pt, rt_v2, data_ok
    local cfg_pt_id = tonumber(cfg.get("point_table_id")) or 1

    if board.is_epm and cfg_pt_id == 3 then
        pt    = require "pt3_xian_meter"
        rt_v2 = require "runtime_v2"
        local ok, err = rt_v2.init(pt, {
            meter_index   = cfg.get("meter_index"),
            up_slave_addr = cfg.get("up_slave_addr"),
            clock         = os.time,
        })
        data_ok = ok
        if not ok then
            log.error("main", "runtime_v2 初始化失败，点表有误；已跳过业务，仅保活：" .. tostring(err))
        end
    else
        store   = require "store"
        pt      = require "point_table"
        data_ok = store.init(pt)
        if not data_ok then
            -- 点表有误时不启动业务，但仍然喂狗/闪灯，避免变成复位循环
            log.error("main", "store 初始化失败，点表有误；已跳过业务，仅保活")
        end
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
        if rt_v2 then
            -- 3 号点表：新模型已装配，采集/从站/MQTT 接线在后续步骤接入
            log.error("main", "3 号点表已切换到新模型(runtime_v2)",
                      "轮询块=" .. #rt_v2.poll_blocks(),
                      "点位=" .. #rt_v2.model.points,
                      "等待主站/从站/MQTT 接线")
        elseif board.is_epm then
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

        -- 7~9. 从站 / 网络 / 上报：仍依赖旧 store，新模型接线完成前跳过
        if not rt_v2 then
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
end

sys.run()
