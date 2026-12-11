--[[
@module  main
@summary Air780 EPM / EHV 二合一网关固件入口
@version 1.0
@date    2026.11.18
@usage
]]

require "sys" 

PROJECT = "Epm"
VERSION = "1.261211.1"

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
    --    EPM 只认新模型点表（2/3/4/5），1 号测试表已废弃；
    --    EHV 本轮仍走旧 store（未迁移，保持原样）
    --    约定：点表编号不支持只关闭「业务」（485/采集/从站/上报），
    --          绝不能顺带把网络/MQTT/OTA 关掉，否则现场无法远程恢复
    local store, pt, rt_v2, data_ok, data_reason
    local cfg_pt_id = tonumber(cfg.get("point_table_id"))

    if board.is_epm then
        -- 新增已迁移点表时，在这里加一个 elseif 分支即可
        -- 必须使用字面量 require（LuatOS 打包只登记字面量模块）
        if cfg_pt_id == 2 then
            pt = require "pt2_heat_pump"
        elseif cfg_pt_id == 3 then
            pt = require "pt3_xian_meter"
        elseif cfg_pt_id == 4 then
            pt = require "pt4_heat_meter"
        elseif cfg_pt_id == 5 then
            pt = require "pt5_dtsu6606"
        end

        if not pt then
            data_ok = false
            data_reason = "点表编号不支持（1 号测试表已废弃，仅支持 2/3/4/5）"
        else
            rt_v2 = require "runtime_v2"
            local ok, err = rt_v2.init(pt, {
                meter_index   = cfg.get("meter_index"),
                up_slave_addr = cfg.get("up_slave_addr"),
                clock         = os.time,
            })
            data_ok = ok
            if not ok then
                data_reason = "runtime_v2 初始化失败：" .. tostring(err)
            end
        end
    else
        -- EHV：本地 DI/DO 仍由旧 store 驱动，本轮不动
        store = require "store"
        pt    = require "point_table"
        if not pt then
            data_ok = false
            data_reason = "point_table 未返回本板点表"
        else
            data_ok = store.init(pt)
            if not data_ok then
                data_reason = "store 初始化失败，点表有误"
            end
        end
    end

    if data_ok then
        log.error("main", "数据层就绪",
                  "板型=" .. board.name, "点表编号=" .. tostring(cfg_pt_id))
    else
        -- 注意：这里必须继续往下执行，网络/MQTT/OTA 不能因为点表错误而停掉
        log.error("main", "数据层未启动，业务已跳过（485/采集/从站/上报）",
                  "点表编号=" .. tostring(cfg_pt_id),
                  "原因=" .. tostring(data_reason),
                  "网络+MQTT+OTA 仍会启动，可通过 /s2 改 point_table_id 后重启恢复")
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
            -- 新模型：采集 / 从站应答 / 写穿透 已接入
            require "uart_lock"
            local core = require "core"
            local uart_lock = require "uart_lock"

            -- 新模型写穿透：点位下行编码后的原始字 → u1 总线
            rt_v2.set_writer(function(p, words)
                local dl = p.downlink
                if not dl or (dl.kind or "modbus_rtu") ~= "modbus_rtu" then
                    return nil, 0x04
                end

                local n = #words
                local fc, adu
                if dl.type == "bool" then
                    if n == 1 then
                        fc = core.FC_WRITE_SINGLE_COIL
                        adu = core.encode_request({
                            dev_id = dl.dev, fc = fc, addr = dl.addr, value = words[1],
                        })
                    else
                        fc = core.FC_WRITE_MULTIPLE_COILS
                        adu = core.encode_request({
                            dev_id = dl.dev, fc = fc, addr = dl.addr, qty = n, values = words,
                        })
                    end
                else
                    if n == 1 then
                        fc = core.FC_WRITE_SINGLE_REGISTER
                        adu = core.encode_request({
                            dev_id = dl.dev, fc = fc, addr = dl.addr, value = words[1],
                        })
                    else
                        fc = core.FC_WRITE_MULTIPLE_REGISTERS
                        adu = core.encode_request({
                            dev_id = dl.dev, fc = fc, addr = dl.addr, qty = n, values = words,
                        })
                    end
                end
                if not adu then
                    return nil, 0x03
                end

                if not uart_lock.lock("v2_write") then
                    log.warn("main", "写穿透 获取 u1 锁超时")
                    return nil, 0x0B
                end
                hardware.u1_send(adu)
                local resp_adu = hardware.u1_wait_response(2000)
                uart_lock.unlock()

                if not resp_adu then
                    log.warn("main", "写穿透 超时 dev=" .. tostring(dl.dev) .. " addr=" .. tostring(dl.addr))
                    return nil, 0x0B
                end
                local resp, err = core.decode_response(resp_adu, fc)
                if not resp then
                    log.warn("main", "写穿透 解帧失败 内部错误=0x" .. string.format("%02X", err))
                    return nil, 0x04
                end
                if resp.is_exception then
                    log.warn("main", "写穿透 从机异常 ec=0x" .. string.format("%02X", resp.exception_code))
                    return nil, resp.exception_code
                end
                return true
            end)

            require "master"
            require "slave"

            log.error("main", "点表已切换到新模型(runtime_v2)",
                      "编号=" .. cfg_pt_id,
                      "轮询块=" .. #rt_v2.poll_blocks(),
                      "点位=" .. #rt_v2.model.points,
                      "采集+从站已接入")
        else
            -- EHV：本地 DI/DO 采集，写入 store 后由从站/上报消费
            local di_mod = require "di"
            local do_mod = require "do"

            di_mod.init()
            do_mod.init()

            store.set_writer(require("do_write").write)
            require "sampler"
        end

        -- 7. 从站应答（两板共用，走 u2）—— 新模型已在上面启动过
        if not rt_v2 then
            require "slave"
        end
    end

    -- 8. 网络与 MQTT 链路：与数据层解耦，必须无条件启动
    --    远程改参数（/s2 set point_table_id 等）和 OTA 升级都依赖这条通道；
    --    点表无效时如果连这里也跳过，设备就彻底失去远程恢复能力（变砖）
    require "net_4g"
    require "sntp"
    -- require "net_watchdog"   -- 网络看门狗：需要时再放开
    require "basic"

    -- 9. 上行协议：real / change / realIndex（两板共用）
    --    数据层未就绪时 report task 内部会自动等待，不会空转上报
    require "report"
end

sys.run()
