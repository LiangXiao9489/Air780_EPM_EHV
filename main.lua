--[[
@module  main
@summary Air780 EPM / EHV 二合一网关固件入口
@version 1.0
@date    2026.11.18
@usage
]]

require "sys" 

PROJECT = "Project"
VERSION = "1.261224.6"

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

    -- 3. 数据层：编号全局唯一且与板型绑定
    --    1 号 = EHV 专用（本机 3DI/1DO + 变频器）；2~99 = EPM 专用（modbus 转 modbus）
    --    号段允许不连续：新增点表只需在 pt_index.lua 里加一行（必须字面量 require）
    --    约定：点表编号无效只关闭「业务」（485/采集/从站/上报），
    --          绝不能顺带把网络/MQTT/OTA 关掉，否则现场无法远程恢复
    local pt, rt_v2, data_ok, data_reason
    local cfg_pt_id = tonumber(cfg.get("point_table_id"))
    local table_no  = cfg_pt_id

    if board.is_epm then
        if cfg_pt_id == 9999 then
            -- 出厂未配置哨兵值：不加载任何点表，进入保活模式（仅网络/MQTT/OTA 在跑），
            -- 等待远程 /s2 下发 point_table_id 后重启恢复。绝不能因此关掉网络，否则变砖。
            data_ok = false
            data_reason = "出厂未配置点表（哨兵值 9999），已跳过 485 业务，等待远程下发 point_table_id 后重启恢复"
        else
            local pt_index = require "pt_index"
            pt = pt_index.load(cfg_pt_id)
        end
    else
        -- EHV 只认 1 号点表（本机 3DI/1DO + 变频器），其它编号一律不加载
        table_no = 1
        pt = require "pt1_ehv_pump"
    end

    if not pt then
        -- 9999 分支已设置过 data_reason，这里只处理「未注册的其它编号」
        if data_reason == nil then
            data_ok = false
            data_reason = "点表编号未注册（EPM 已注册 2~10；9999 表示出厂未配置）"
        end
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

    if data_ok then
        log.error("main", "数据层就绪",
                  "板型=" .. board.name, "点表编号=" .. tostring(table_no))
    else
        -- 注意：这里必须继续往下执行，网络/MQTT/OTA 不能因为点表错误而停掉
        log.error("main", "数据层未启动，业务已跳过（485/采集/从站/上报）",
                  "点表编号=" .. tostring(table_no),
                  "原因=" .. tostring(data_reason),
                  "网络+MQTT+OTA 仍会启动，可通过 /s2 改 point_table_id 后重启恢复")
    end

    -- 4. 设备支撑（无论数据层是否就绪都要运行）
    require "ext_wdt"
    require "net_led"
    require "reset_btn"

    -- 5. 传输层与采集链路：仅数据层就绪才启动
    if data_ok then
        local hardware = require "hardware"

        -- 点表可声明运行期端口覆盖（如电表点表把 u1 改成 8N1），必须在 init 之前
        if pt.meta.port_override then
            hardware.set_port_override(pt.meta.port_override)
        end

        hardware.init()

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
            require "master"
        end

        -- 7. 从站应答（两板共用，走 u2）
        require "slave"

        log.error("main", "点表已切换到新模型(runtime_v2)",
                  "编号=" .. tostring(table_no),
                  "轮询块=" .. #rt_v2.poll_blocks(),
                  "本地块=" .. #rt_v2.local_blocks(),
                  "点位=" .. #rt_v2.model.points,
                  "采集+从站已接入")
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
