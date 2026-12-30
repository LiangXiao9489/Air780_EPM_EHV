--[[
@module  cfg
@summary 网关自身参数模型：把网关当成一台"虚拟设备"，UID 作为设备 id
@version 2.0
@date    2026.11.18
@usage
服务端对 /s2/${sn} 发 call/set，payload 结构与设备完全相同：
  { "t":"call", "d":{ "03230619179356C9":{ "ts":["u1_baudrate"], "mid":123 } } }

区别只在网关内部：设备 set 走 store 的写入实现，参数 set 走 config.lua 落盘。

按板型裁剪（本版新增）：
  参数白名单 REG 与全量读取顺序 PARAM_ORDER 都由 board.profile 生成：
    - 只有 enabled 的串口才出现 uX_baudrate / uX_databits / uX_stopbits / uX_parity
    - 写使能参数名取 profile.write_enable_key
      （EPM = write_through_en，EHV = mqtt_do_en）
    - local_sample_ms 仅 EHV 有
  这样不用维护两份参数表，加板型只改 profile。

连接后主动上报（本版新增）：
  MQTT 连接成功（basic.lua publish "MQTT_CONNECTED"，仅 A 触发）后，
  主动向 /d2/${sn} 上报一次全量参数+状态，等价于服务端下发：
    { "t":"call", "d":{ "${sn}":{ "ts":[] } } }
  上报前等待系统时间同步，避免 t 字段出现 2000 年假时间戳。

其它规则与 EPM 原工程一致：
  call —— 读参数 + 读状态（含 sys_need_reboot / sys_last_error）
  set  —— 改参数 + 落盘 + setack + change 上报 + sys_need_reboot 标记
  动作 —— sys_action: reboot / factoryReset
]]

local topics  = require "topics"
local up      = require "up"
local ack     = require "ack"
local sender  = require "sender"
local config  = require "config"
local board   = require "board"
local profile = board.profile

local trace = require "modbus_trace"
local cfg = {}

-- ============================================================
-- 参数注册表：白名单 + 校验规则（按板型生成）
-- type          number / string / bool
-- min / max     仅 number 有效
-- enum          仅 string 有效
-- requires_reboot  写入后必须重启才生效（内部元数据，不是可读 tag）
-- ============================================================
local REG = {
    modbus_trace_enable = { type = "number", min = 0, max = 1, trace = true },
    modbus_trace_minutes = { type = "number", min = 1, max = 60, trace = true },
    modbus_trace_port = { type = "string", enum = {u1=true, u2=true, both=true}, trace = true },
    upload_interval_min = { type = "number", min = 1,  max = 60 },
    change_check_sec    = { type = "number", min = 1,  max = 60 },
    -- 主动上行开关：1=开启 0=关闭（默认关闭）
    report_real_enable   = { type = "bool" },
    report_change_enable = { type = "bool" },
    -- 从站应答延时：处理完成后延时这么久再回包，0 = 立即回包（实时生效，不标记重启）
    u2_reply_delay_ms    = { type = "number", min = 0, max = 2000 },
}

-- 全量读取时的输出顺序（Lua 表无序，固定顺序方便平台对比）
local PARAM_ORDER = {}

-- 串口参数：只生成启用的端口，顺序固定为 u1 → u2 → u3
for _, name in ipairs({ "u1", "u2", "u3" }) do
    local port = profile.ports[name]
    if port and port.enabled then
        REG[name .. "_baudrate"] = { type = "number", min = 1200, max = 115200, requires_reboot = true }
        REG[name .. "_databits"] = { type = "number", min = 5,    max = 8,      requires_reboot = true }
        REG[name .. "_stopbits"] = { type = "number", min = 1,    max = 2,      requires_reboot = true }
        REG[name .. "_parity"]   = { type = "string", enum = { N = true, E = true, O = true },
                                     requires_reboot = true }

        PARAM_ORDER[#PARAM_ORDER + 1] = name .. "_baudrate"
        PARAM_ORDER[#PARAM_ORDER + 1] = name .. "_databits"
        PARAM_ORDER[#PARAM_ORDER + 1] = name .. "_stopbits"
        PARAM_ORDER[#PARAM_ORDER + 1] = name .. "_parity"
    end
end

PARAM_ORDER[#PARAM_ORDER + 1] = "upload_interval_min"
PARAM_ORDER[#PARAM_ORDER + 1] = "change_check_sec"
PARAM_ORDER[#PARAM_ORDER + 1] = "report_real_enable"
PARAM_ORDER[#PARAM_ORDER + 1] = "report_change_enable"
PARAM_ORDER[#PARAM_ORDER + 1] = "u2_reply_delay_ms"
PARAM_ORDER[#PARAM_ORDER + 1] = "modbus_trace_enable"
PARAM_ORDER[#PARAM_ORDER + 1] = "modbus_trace_minutes"
PARAM_ORDER[#PARAM_ORDER + 1] = "modbus_trace_port"

-- 项目和点表恢复出厂时重置，地址、台号保留。
REG.project_id = { type = "project", requires_reboot = true }
PARAM_ORDER[#PARAM_ORDER + 1] = "project_id"
-- EPM：点表编号(point_table_id) + 网关对上位机地址(up_slave_addr) + 台号(meter_index)
-- EHV：点表固定 1 号（只读展示）+ 网关对上位机地址(up_slave_addr，默认 240) + 台号(meter_index)
--      meter_index 只偏移上行地址（DI/DO/AI/AO 各区每台 +100），不改变频器下行从站号
if board.is_epm then
    -- 1 号归 EHV 专用；EPM 允许写 2~99（已注册点表）或 9999（出厂未配置哨兵值，仅保活）
    -- allow_sentinel 让 9999 绕过 min/max 校验，其余越界值仍被拒绝
    REG.point_table_id = { type = "number", min = 2, max = 99, requires_reboot = true, allow_sentinel = 9999 }
    REG.up_slave_addr  = { type = "number", min = 1, max = 247, requires_reboot = true }
    REG.meter_index    = { type = "number", min = 1, max = 32,  requires_reboot = true }

    PARAM_ORDER[#PARAM_ORDER + 1] = "point_table_id"
    PARAM_ORDER[#PARAM_ORDER + 1] = "up_slave_addr"
    PARAM_ORDER[#PARAM_ORDER + 1] = "meter_index"
elseif board.is_ehv then
    REG.up_slave_addr = { type = "number", min = 1, max = 247, requires_reboot = true }
    -- 一台网关一台循环泵：meter_index 决定上行四个区的地址偏移（每台 +100）
    REG.meter_index   = { type = "number", min = 1, max = 32,  requires_reboot = true }
    REG.vfd_table_id = { type = "number", min = 0, max = 99, requires_reboot = true }
    PARAM_ORDER[#PARAM_ORDER + 1] = "vfd_table_id"
    PARAM_ORDER[#PARAM_ORDER + 1] = "active_vfd_table_id"
    -- point_table_id 不在 REG：由 status_get 以只读形式返回固定值 1
    PARAM_ORDER[#PARAM_ORDER + 1] = "point_table_id"
    PARAM_ORDER[#PARAM_ORDER + 1] = "up_slave_addr"
    PARAM_ORDER[#PARAM_ORDER + 1] = "meter_index"
end

-- 写使能（EPM：write_through_en / EHV：mqtt_do_en）
REG[profile.write_enable_key] = { type = "bool" }
PARAM_ORDER[#PARAM_ORDER + 1] = profile.write_enable_key

-- 本地采样周期（仅 EHV）
if profile.local_sample_ms then
    REG.local_sample_ms = { type = "number", min = 100, max = 10000, requires_reboot = true }
    PARAM_ORDER[#PARAM_ORDER + 1] = "local_sample_ms"
end

-- 只读状态 key（不落盘，每次读都现取）
local STATUS_ORDER = {
    "model", "fw", "sn", "imei", "iccid", "csq", "ip", "uptime_s",
    "sys_need_reboot", "sys_last_error",
}

-- 只读 key 白名单：被写入时按"存在但不可写"处理（fail），而不是 not_found
local READONLY = {
    model = true, fw = true, sn = true, imei = true, iccid = true,
    csq = true, ip = true, uptime_s = true,
    sys_need_reboot = true, sys_last_error = true,
    -- EHV 的点表编号固定 1，只允许读；EPM 的该项在 REG 中（可写），REG 优先于此表
    point_table_id = true,
    active_vfd_table_id = board.is_ehv,
}

-- ============================================================
-- 运行时状态
-- ============================================================
-- 校时门限：/d2 主动上报前必须等系统时间同步
local TIME_VALID_MIN = 1600000000

-- 有待重启生效的参数（重启后自然清零）
local pending_reboot = false
-- 最近一次失败原因（readonly / invalid_value / flash_fail / ota_*）
local last_error = ""

-- 供外部模块（ota 等）写入失败原因
function cfg.set_last_error(val)
    last_error = tostring(val or "")
end

-- ============================================================
-- 只读状态取值
-- ============================================================
local function status_get(key)
    if key == "model" then
        return profile.model or board.name
    elseif key == "fw" then
        return tostring(VERSION or "unknown")
    elseif key == "sn" then
        return topics.SN
    elseif key == "imei" then
        return tostring((mobile and mobile.imei()) or "")
    elseif key == "iccid" then
        return tostring((mobile and mobile.iccid()) or "")
    elseif key == "csq" then
        return tostring((mobile and mobile.csq()) or 0)
    elseif key == "ip" then
        return tostring(socket.localIP(socket.LWIP_GP) or "0.0.0.0")
    elseif key == "uptime_s" then
        return tostring(math.floor((mcu.ticks and mcu.ticks() or 0) / 1000))
    elseif key == "sys_need_reboot" then
        return pending_reboot and "1" or "0"
    elseif key == "sys_last_error" then
        return last_error
    elseif key == "active_vfd_table_id" and board.is_ehv then
        return tostring(config.active_vfd_table_id or -1)
    elseif key == "point_table_id" then
        -- EHV 固定 1 号点表，只读展示；EPM 的该项在 REG 中，不会走到这里
        if board.is_ehv then return "1" end
        return nil
    end
    return nil
end

-- ============================================================
-- 单个 tag 组装成 { v }（/d2 只上报值，不带 q/t）
-- ============================================================
local function tag_of(key)
    if REG[key] then
        return {
            v = tostring(REG[key].trace and trace.get(key) or config.get(key)),
        }
    end

    local sv = status_get(key)
    if sv ~= nil then
        return {
            v = sv,
        }
    end

    return nil
end

-- ============================================================
-- 对外：call 读参数/状态（由 down.lua 调用）
-- body.ts 缺省或空数组 → 返回本板全部参数 + 全部状态
-- ============================================================
function cfg.on_call(dev_key, body)
    local keys = body.ts
    if not keys or #keys == 0 then
        keys = {}
        for _, k in ipairs(PARAM_ORDER)  do keys[#keys + 1] = k end
        for _, k in ipairs(STATUS_ORDER) do keys[#keys + 1] = k end
    end

    local result = {}
    for _, key in ipairs(keys) do
        local item = tag_of(key)
        if item then
            result[key] = item
        else
            -- 拿不到的参数不破坏 callack 结构，只回一个空值
            log.warn("mqtt.cfg", "call 未知参数", key)
            result[key] = { v = "0" }
        end
    end

    if body.mid ~= nil then result.mid = body.mid end

    local payload = up.with_time("callack", os.date("%Y-%m-%d %H:%M:%S"), { [dev_key] = result })
    sender.publish(topics.UP_CFG, payload, 1)
    log.info("mqtt.cfg", "callack 已发送", "dev=" .. dev_key, "count=" .. #keys)
end

-- ============================================================
-- 可执行动作：set 时只接受下列取值
-- 动作不是配置项，不落盘、不可读，执行后通常伴随重启
-- ============================================================
local ACTIONS = {
    reboot       = true,   -- 立即重启（让落盘的串口参数等生效）
    factoryReset = true,   -- 删除 /gateway_cfg.json 后重启（保留 /site_cfg.json 站点身份）
}

-- ============================================================
-- 参数校验：返回 转换后的值, 错误码（错误码为 nil 表示通过）
-- ============================================================
local function validate(meta, raw)
    if meta.type == "project" then
        if config.valid_project(raw) then return raw end
        return nil, "invalid_value"
    elseif meta.type == "number" then
        local n = tonumber(raw)
        if n == nil then return nil, "invalid_value" end
        if math.floor(n) ~= n then return nil, "invalid_value" end   -- 本文件所有 number 参数都是整数
        if meta.allow_sentinel ~= nil and n == meta.allow_sentinel then
            return n, nil    -- 哨兵值绕过 min/max（如 point_table_id=9999 表示未配置）
        end
        if n < meta.min or n > meta.max then return nil, "invalid_value" end
        return n, nil

    elseif meta.type == "string" then
        local s = tostring(raw)
        if meta.enum and not meta.enum[s] then return nil, "invalid_value" end
        return s, nil

    elseif meta.type == "bool" then
        if raw == true  or raw == "1" or raw == 1 then return true,  nil end
        if raw == false or raw == "0" or raw == 0 then return false, nil end
        return nil, "invalid_value"
    end

    return nil, "invalid_value"
end

-- ============================================================
-- 对外：set 改参数（由 down.lua 调用）
-- 规则与设备 set 一致：逐项独立，失败的进 fail / not_found，不影响其它项
-- 写成功后：先回 setack，再发一条 change（只含真正变化的 tag）
-- ============================================================
-- 只在选表时加载，点表文件异常不能阻止 /s2 和 OTA 初始化。
local function selected_table(tag, val)
    local index = require "pt_index"
    if tag == "vfd_table_id" then
        local pt = index.pump(val)
        if not pt then return nil end
        local schema = require "point_schema"
        if not schema.load(pt) then return nil end
        return pt
    end
    return index.load(val)
end

function cfg.on_set(dev_key, body)
    local changed = {}          -- tag -> 新值字符串
    local fail_tags = {}
    local not_found_tags = {}
    local trace_values, trace_invalid = {}, false
    local reboot_before = pending_reboot
    local action_req = nil       -- 待执行动作（reboot / factoryReset）

    -- 同一包先切表，再应用现场显式指定的 U1 参数，不依赖 pairs 遍历顺序。
    local tags = {}
    local selector = board.is_ehv and "vfd_table_id" or "point_table_id"
    if body[selector] ~= nil then tags[1] = selector end
    for key in pairs(body) do
        if key ~= selector then tags[#tags+1] = key end
    end
    for _, tag in ipairs(tags) do
        local raw = body[tag]
        if tag == "sys_action" then
            local act = tostring(raw)
            if ACTIONS[act] then
                action_req = act
                log.info("mqtt.cfg", "set 动作受理", act)
            else
                fail_tags[#fail_tags + 1] = tag
                last_error = "invalid_value"
                log.warn("mqtt.cfg", "set 未知动作", act)
            end

        elseif tag ~= "mid" then
            local meta = REG[tag]
            if meta then
                local val, code = validate(meta, raw)
                local pt
                if not code and tag == selector and val ~= 9999 then
                    local ok, result = pcall(selected_table, tag, val)
                    if ok and type(result) == "table" and type(result.meta) == "table" then pt = result
                    else code = "invalid_value" end
                end
                if code ~= nil then
                    fail_tags[#fail_tags + 1] = tag
                    if meta.trace then trace_invalid = true end
                    last_error = code
                    log.warn("mqtt.cfg", "set 值非法", tag, tostring(raw), code)
                elseif meta.trace then
                    trace_values[tag] = val
                else
                    local old = config.get(tag)
                    local saved, bound
                    if tag == "vfd_table_id" then
                        if tostring(old) ~= tostring(val) then
                            saved, bound = config.select_vfd(val, pt.meta)
                        end
                    else
                        saved = config.set(tag, val)
                    end
                    if saved == false then
                        fail_tags[#fail_tags + 1] = tag
                        last_error = "save_failed"
                    elseif tostring(old) ~= tostring(val) then
                        changed[tag] = tostring(val)
                        -- 只有真的改了值才标记待重启：全量回写未变化的需重启参数时不误报
                        if meta.requires_reboot then pending_reboot = true end

                        if tag == "point_table_id" and pt then
                            bound = config.bind_port_params(pt.meta)
                        end
                        for _, k in ipairs(bound or {}) do
                            changed[k] = tostring(config.get(k))
                        end
                    end
                    if saved ~= false then log.info("mqtt.cfg", "set 成功", tag, tostring(old) .. " -> " .. tostring(val)) end
                end

            elseif READONLY[tag] then
                fail_tags[#fail_tags + 1] = tag
                last_error = "readonly"
                log.warn("mqtt.cfg", "set 只读项", tag)

            else
                -- 本板没有的参数（例如 EPM 的 vfd_table_id）也走这里
                not_found_tags[#not_found_tags + 1] = tag
                log.warn("mqtt.cfg", "set 未知参数", tag)
            end
        end
    end

    -- 抓包参数整组校验后一次生效，避免无效端口使抓包意外在两个串口开启。
    if next(trace_values) then
        if trace_invalid then
            for key in pairs(trace_values) do fail_tags[#fail_tags + 1] = key end
        else
            for key, value in pairs(trace_values) do
                if trace.get(key) ~= value then changed[key] = tostring(value) end
            end
            if not trace.configure(trace_values) then
                last_error = "trace_timer_failed"
                fail_tags[#fail_tags + 1] = "modbus_trace_enable"
                changed.modbus_trace_enable = nil
            end
        end
    end

    -- 本次写入把"待重启"从 0 翻到 1：作为一条状态变化一并上报
    local reboot_flipped = (pending_reboot and not reboot_before)

    -- 1. 先回 setack
    local r
    if #fail_tags == 0 and #not_found_tags == 0 then
        r = { success = "all" }
    else
        r = {}
        if #fail_tags > 0 then r.fail = fail_tags end
        if #not_found_tags > 0 then r.not_found = not_found_tags end
    end
    sender.publish(topics.UP_CFG, ack.build("setack", dev_key, r, body.mid), 1)
    log.info("mqtt.cfg", "setack 已发送", "dev=" .. dev_key,
             "success=" .. tostring(#fail_tags == 0 and #not_found_tags == 0),
             "fail=" .. #fail_tags, "not_found=" .. #not_found_tags)

    -- 2. 再发 change（只含变化的参数；无变化则不发）
    local d = {}
    local n = 0
    for tag, v in pairs(changed) do
        d[tag] = { v = v }
        n = n + 1
    end
    if reboot_flipped then
        d["sys_need_reboot"] = { v = "1" }
        n = n + 1
    end

    if n > 0 then
        local payload = up.with_time("change", os.date("%Y-%m-%d %H:%M:%S"), { [dev_key] = d })
        sender.publish(topics.UP_CFG, payload, 1)
        log.info("mqtt.cfg", "change 已发送", "count=" .. n)
    end

    -- 3. 动作放在最后执行：留 500ms 让 sender 把 setack 发出去，避免设备先重启、平台收不到应答
    if action_req then
        sys.taskInit(function()
            sys.wait(500)
            if action_req == "reboot" then
                log.warn("mqtt.cfg", "执行动作 reboot")
                rtos.reboot()
            else
                log.warn("mqtt.cfg", "执行动作 factoryReset")
                if config.factory_reset() == false then last_error = "save_failed" end
            end
        end)
    end
end

-- ============================================================
-- 对外：连接成功后主动全量上报一次网关参数
-- 等价于服务端对 /s2/${sn} 下发 { "t":"call", "d":{ "${sn}":{ "ts":[] } } }
-- 每次重连都会重报一次，保证平台能拿到网关最新参数
-- ============================================================
-- 是否已有一次"等校时后上报"的任务在等，避免重连瞬间重复起 task
local report_pending = false

-- 主动上报时固定携带的 mid（字符串），便于平台识别这类网关主动上报
local REPORT_ALL_MID = "123456789"

function cfg.report_all()
    -- 时间已同步：直接上报（on_call 只拼 JSON + 入发送队列，耗时很短）
    if os.time() >= TIME_VALID_MIN then
        cfg.on_call(topics.SN, { ts = {}, mid = REPORT_ALL_MID })
        log.info("mqtt.cfg", "MQTT 连接成功，已全量上报网关参数")
        return
    end

    -- 时间未同步：等校时完成再报，避免 t 字段出现 2000 年假时间戳
    if report_pending then return end
    report_pending = true

    sys.taskInit(function()
        while os.time() < TIME_VALID_MIN do
            sys.wait(1000)
        end
        report_pending = false
        cfg.on_call(topics.SN, { ts = {}, mid = REPORT_ALL_MID })
        log.info("mqtt.cfg", "MQTT 连接成功，已全量上报网关参数")
    end)
end

-- MQTT 连接成功事件（basic.lua 连接成功后 publish）
sys.subscribe("MQTT_CONNECTED", function()
    cfg.report_all()
end)

sys.subscribe("MODBUS_TRACE_EXPIRED", function()
    if trace.get("modbus_trace_enable") == 0 and sender.trace_connection() then
        local d = { modbus_trace_enable = { v = "0" } }
        sender.publish(topics.UP_CFG, up.with_time("change", os.date("%Y-%m-%d %H:%M:%S"),
            { [topics.SN] = d }), 1)
    end
end)

return cfg
