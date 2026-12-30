--[[
@module  main
@summary Air780 EPM / EHV 二合一网关固件入口
@version 1.0
@date    2026.11.18
@usage
]]

require "sys" 

PROJECT = "Project"
VERSION = "1.261230.1"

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

    -- 网络和 OTA 不依赖现场点表。捕获 require、组合、模型和硬件初始化异常。
    require "ext_wdt"
    require "net_led"
    require "reset_btn"

    local rt_v2
    local function start_data()
        local table_no = board.is_ehv and 1 or tonumber(cfg.get("point_table_id"))
        local pt, reason
        if board.is_epm and table_no == 9999 then return false, "尚未配置点表" end
        local index = require "pt_index"
        if board.is_ehv then
            local vfd = tonumber(cfg.get("vfd_table_id"))
            log.info("main", "EHV 变频器", tostring(vfd))
            pt, reason = index.pump(vfd)
        else
            pt = index.load(table_no)
        end
        if not pt then return false, reason or ("无效点表 " .. tostring(table_no)) end

        rt_v2 = require "runtime_v2"
        local ok, err = rt_v2.init(pt, {
            meter_index   = cfg.get("meter_index"),
            up_slave_addr = cfg.get("up_slave_addr"),
            clock         = os.time,
        })
        if not ok then return false, err end

        local hardware = require "hardware"

        -- 点表可声明运行期端口覆盖（如电表点表把 u1 改成 8N1），必须在 init 之前
        if pt.meta.port_override then
            hardware.set_port_override(pt.meta.port_override)
        end

        local local_only = board.is_ehv and #rt_v2.poll_blocks() == 0
        hardware.init(local_only)

        -- 6. 采集链路与下行写入（板型相关）
        -- 485 写穿透：EPM 的 u1 接仪表/电表/热表，EHV 的 u1 接变频器，组帧逻辑完全一致
        local core = require "core"
        local uart_lock = require "uart_lock"
        local trace = require "modbus_trace"

        local function write_485(p, words)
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
            local mark = trace.start("write")
            local sent = hardware.u1_send(adu)
            local resp_adu, _, partial = hardware.u1_wait_response(2000)
            uart_lock.unlock()

            if not resp_adu then
                trace.master(mark, sent, adu, partial, nil, nil, true)
                log.warn("main", "写穿透 超时 dev=" .. tostring(dl.dev) .. " addr=" .. tostring(dl.addr))
                return nil, 0x0B
            end
            local resp, err = core.decode_response(resp_adu, fc)
            trace.master(mark, sent, adu, resp_adu, resp, err)
            if not resp then
                log.warn("main", "写穿透 解帧失败 内部错误=0x" .. string.format("%02X", err))
                return nil, 0x04
            end
            if resp.is_exception then
                log.warn("main", "写穿透 从机异常 ec=0x" .. string.format("%02X", resp.exception_code))
                return nil, resp.exception_code
            end
            return true
        end

        if board.is_epm then
            -- EPM：主站轮询 u1 + 写穿透（点位下行编码后的原始字 → u1 总线）
            rt_v2.set_writer(write_485)
            require "master"
        else
            -- EHV：本机 3DI/1DO + u1 轮询/写变频器，两种值源由 writer 分发
            local di_mod = require "di"
            local do_mod = require "do"

            di_mod.init()
            do_mod.init()

            rt_v2.set_writer(function(p, words)
                local dl = p.downlink
                if not dl then
                    return nil, 0x04
                end
                if (dl.kind or "modbus_rtu") == "local_gpio" then
                    if not do_mod.set(dl.ch, words[1]) then
                        log.warn("main", "本地 DO 写入失败",
                                 "point_id=" .. tostring(p.id), "ch=" .. tostring(dl.ch))
                        return nil, 0x04
                    end
                    return true
                end
                return write_485(p, words)
            end)

            require "sampler"
            if not local_only then require "master" end
        end

        -- 7. 从站应答（两板共用，走 u2）
        require "slave"

        log.error("main", "点表已切换到新模型(runtime_v2)",
                  "编号=" .. tostring(table_no),
                  "轮询块=" .. #rt_v2.poll_blocks(),
                  "本地块=" .. #rt_v2.local_blocks(),
                  "点位=" .. #rt_v2.model.points,
                  "采集+从站已接入")
        return true
    end

    local called, ready, why = pcall(start_data)
    if not called or not ready then
        if type(rt_v2) == "table" then rt_v2.ready = false end
        log.error("main", "数据业务不可用，继续启动 MQTT/OTA", tostring(called and why or ready))
    elseif board.is_ehv then
        cfg.active_vfd_table_id = tonumber(cfg.get("vfd_table_id"))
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

    -- 10. 在线心跳（retained）：/d3/${SN}，连接后立即发一次 + 每 60s 一次
    --     独立于上报开关，平台用它的 ts 判断设备是否在线
    require "alive"
end

sys.run()
