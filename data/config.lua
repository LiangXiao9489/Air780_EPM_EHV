--[[
@module  config
@summary 网关运行时配置（JSON 文件持久化，按板型裁剪默认值）
@version 3.0
@date    2026.12.07
@usage
所有"运行时可配置"的参数集中管理，文件系统落盘，重启不丢失。

文件分成两个（v3.0 起）：
  /gateway_cfg.json  业务参数：上报周期、变化阈值、MQTT/串口参数等
                     恢复出厂（长按 7 秒）会删除本文件
  /site_cfg.json     站点身份：project_id / point_table_id / vfd_table_id / up_slave_addr / meter_index
                     恢复出厂不删除（否则多台网关会撞从站地址）

优先级（仅串口参数涉及）：
  用户在文件里显式设置过 > 点表运行期覆盖(port_override) > profile 默认
  "显式设置过" 用 has(key) 判断（文件里有没有这个 key）
  因此首次启动不再把默认值写进 gateway 文件，只建空文件。

对外 API：
  get(key)              读参数：文件缺这个 key 时按 站点默认 / 本板默认 回退
  has(key)              该 key 是否被显式设置过（文件里是否存在）
  set(key, val)         改内存 + 立刻落盘到对应文件
  set_many(tbl)         批量改业务参数，只落盘一次
  bind_port_params(meta) 换表即覆写：按点表生效值整组写串口参数（仅 u1 等下行口）
  factory_reset()       删除 gateway 文件（保留 site 文件）+ 重启

main.lua require 顺序要求：
  require "board"    ← 最先
  require "config"   ← hardware 初始化串口时要读它
  require "hardware"
]]

local board   = require "board"
local profile = board.profile

local _M = {}

-- ============================================================
-- 文件路径与版本
-- ============================================================
local CONFIG_PATH = "/gateway_cfg.json"
local SITE_PATH   = "/site_cfg.json"
local CFG_VER     = 2      -- gateway 文件结构版本（用于旧文件迁移）

-- ============================================================
-- 默认参数：按板型生成
-- ============================================================
local DEFAULT_CFG = {}

-- 串口参数：只生成本板启用的端口
for name, port in pairs(profile.ports) do
    if port.enabled then
        DEFAULT_CFG[name .. "_baudrate"] = port.baudrate
        DEFAULT_CFG[name .. "_databits"] = port.databits
        DEFAULT_CFG[name .. "_stopbits"] = port.stopbits
        DEFAULT_CFG[name .. "_parity"]   = port.parity
    end
end

-- 业务参数（两板一致）
DEFAULT_CFG.upload_interval_min = 5   -- MQTT 实时数据上报间隔（分钟）
DEFAULT_CFG.change_check_sec    = 5   -- 变化数据检测周期（秒）

-- 主动上行开关（默认关闭，由平台下发 1 开启）
DEFAULT_CFG.report_real_enable   = true
DEFAULT_CFG.report_change_enable = true

-- 从站应答延时（毫秒）：u2 收到请求并处理完成后，再等这么久才回包
-- 默认 0 = 立即回包；用于适配要求"慢应答"的上位机，实时生效（无需重启）
DEFAULT_CFG.u2_reply_delay_ms = 0

-- 写使能（名字按板型）
DEFAULT_CFG[profile.write_enable_key] = true

-- 本地采样周期（仅 EHV）
if profile.local_sample_ms then
    DEFAULT_CFG.local_sample_ms = profile.local_sample_ms
end

-- ============================================================
-- 站点身份默认值（EPM / EHV）
-- point_table_id 2~99 = 已注册点表；9999 = 出厂未配置哨兵值（不跑 485 业务，仅保活+MQTT/OTA）
--                      仅 EPM；1 号归 EHV。EHV 固定使用 1 号点表，不走站点配置、只读展示
-- up_slave_addr 网关对上位机的 Modbus 从站地址（EPM 默认 1 / EHV 默认 240，均可配）
-- meter_index   第几台设备，用于计算上行寄存器基址（EPM 第几台表 / EHV 第几台循环泵）
--               两板都通过 MQTT 暴露；EHV 的它只偏移上行地址，不改变频器下行从站号
-- ============================================================
local UNSET_PROJECT = "needSetProjectId"
local SITE_DEFAULT = { project_id = UNSET_PROJECT }

function _M.valid_project(value)
    return type(value) == "string" and #value >= 1 and #value <= 64
        and value:match("^[a-zA-Z0-9_-]+$") ~= nil
end
local SITE_KEYS    = {}

-- 未配置点表的哨兵值：合法但不对应任何点表，上电后进入保活模式等待远程下发
local UNCONFIGURED_TABLE_ID = 9999

if board.is_epm then
    SITE_DEFAULT.point_table_id = UNCONFIGURED_TABLE_ID
    SITE_DEFAULT.up_slave_addr  = 1
    SITE_DEFAULT.meter_index    = 1
elseif board.is_ehv then
    -- EHV：网关对上位机地址默认 240，可配（多台上游总线时用它区分网关）
    -- meter_index 供上行地址百位偏移使用，1~32 可通过 /s2 配置，修改后重启生效
    SITE_DEFAULT.vfd_table_id = 7  -- 旧 EHV 不落盘、不重绑 U1，仍接日业
    SITE_DEFAULT.up_slave_addr = 240
    SITE_DEFAULT.meter_index   = 1
end

for k in pairs(SITE_DEFAULT) do SITE_KEYS[k] = true end

-- 内存镜像
local cfg  = {}   -- gateway 文件内容（只含显式设置过的 key）
local scfg = {}   -- site 文件内容

-- ============================================================
-- 内部：读写 JSON 文件
-- ============================================================
local function save_to(path, t)
    local f = io.open(path, "w")
    if f then
        f:write(json.encode(t))
        f:close()
    else
        log.error("config", "写入失败，磁盘可能满了", "文件=" .. path)
    end
end

-- 读文件；不存在返回 nil
local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local raw = f:read("*a")
    f:close()
    local ok, t = pcall(json.decode, raw)
    if not ok or type(t) ~= "table" then
        log.warn("config", "文件损坏，按空表处理", "文件=" .. path)
        return {}
    end
    return t
end

-- ============================================================
-- 内部：加载 site 文件（缺失则用默认值创建）
-- ============================================================
local site_existed = false
local using_backup = false

local function load_site()
    -- 仅"站点身份"有定义的板型才建/读 site 文件（EPM / EHV）
    if next(SITE_DEFAULT) == nil then
        scfg = {}
        return
    end

    local t = read_file(SITE_PATH)
    if not t or not next(t) then
        local backup = read_file(SITE_PATH .. ".bak")
        if backup and next(backup) then
            t = backup
            using_backup = true
            log.warn("config", "站点配置从备份恢复")
        elseif board.is_ehv and (t or backup) then
            -- 站点文件损坏且备份不可用，避免误用 PT7。正常旧配置缺少该键仍默认 7。
            t = {vfd_table_id = -1}
        end
    end
    if t then
        site_existed = true
        scfg = t
        if not _M.valid_project(scfg.project_id) then scfg.project_id = nil end
        log.info("config", "站点配置已加载", "文件=" .. SITE_PATH)
    else
        scfg = {}
        for k, v in pairs(SITE_DEFAULT) do scfg[k] = v end
        save_to(SITE_PATH, scfg)
        log.info("config", "站点配置不存在，已用默认值创建", "文件=" .. SITE_PATH)
    end
end

-- ============================================================
-- 内部：加载 gateway 文件
-- 首次启动只建空文件：默认值不落盘，这样 has() 能区分"用户设置过"与"默认值"
-- 旧版文件（_cfg_ver 缺失）做一次迁移：
--   1) 删掉与 profile 默认值相同的串口键（旧版启动时被默认值填充，不算用户设置）
--   2) point_table_id 迁到 site 文件
-- ============================================================
local function load_gateway()
    local t = read_file(CONFIG_PATH)

    if t == nil then
        cfg = { _cfg_ver = CFG_VER }
        save_to(CONFIG_PATH, cfg)
        log.info("config", "首次启动，创建空配置文件", "文件=" .. CONFIG_PATH)
        return
    end

    cfg = t
    if cfg._cfg_ver == CFG_VER then
        return
    end

    -- ---- 旧文件迁移 ----
    for name, p in pairs(profile.ports) do
        if p.enabled then
            for _, field in ipairs({ "baudrate", "databits", "stopbits", "parity" }) do
                local key = name .. "_" .. field
                if cfg[key] ~= nil and cfg[key] == DEFAULT_CFG[key] then
                    cfg[key] = nil
                end
            end
        end
    end

    if cfg.point_table_id ~= nil then
        if board.is_epm and not site_existed then
            scfg.point_table_id = tonumber(cfg.point_table_id) or SITE_DEFAULT.point_table_id
            save_to(SITE_PATH, scfg)
        end
        cfg.point_table_id = nil
    end

    cfg._cfg_ver = CFG_VER
    save_to(CONFIG_PATH, cfg)
    log.info("config", "配置已迁移", "版本=v" .. CFG_VER)
end

-- ============================================================
-- 对外 API
-- ============================================================

-- 读参数：站点身份走 site 文件，其余走 gateway 文件；都缺失时用默认值
-- EHV 首次换表时将 U1 和型号一起写入带备份的站点文件。
-- 未换表的旧设备仍使用 gateway 文件中的手动串口配置。
local VFD_KEYS = { u1_baudrate=true, u1_databits=true, u1_stopbits=true, u1_parity=true }
local function vfd_port_key(key)
    return board.is_ehv and VFD_KEYS[key] and type(scfg.vfd_u1) == "table" and scfg.vfd_u1[key] ~= nil
end

function _M.get(key)
    if vfd_port_key(key) then return scfg.vfd_u1[key] end
    -- 旧 EHV 首次读取也应显示日业实际使用的 8N2。
    if board.is_ehv and key == "u1_stopbits" and cfg[key] == nil
        and (scfg.vfd_table_id == nil or tonumber(scfg.vfd_table_id) == 7) then return 2 end
    if SITE_KEYS[key] then
        local v = scfg[key]
        if v == nil then return SITE_DEFAULT[key] end
        return v
    end

    local v = cfg[key]
    if v == nil then
        return DEFAULT_CFG[key]
    end
    return v
end

-- 该参数是否被显式设置过（文件里存在）
function _M.has(key)
    if vfd_port_key(key) then return true end
    if SITE_KEYS[key] then
        return scfg[key] ~= nil
    end
    return cfg[key] ~= nil
end

-- 站点写入前保留可恢复的旧值，读回成功后才替换内存。正常升级不迁移旧文件。
local function verified_write(path, raw)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(raw)
    f:close()
    f = io.open(path, "r")
    if not f then return false end
    local actual = f:read("*a")
    f:close()
    return actual == raw
end

local function save_site(next_site)
    local raw = json.encode(next_site)
    local backup = SITE_PATH .. ".bak"
    if not raw then return false end
    -- 上次写入中断时，不能再次截断唯一有效的备份。
    if not using_backup then
        local previous = json.encode(scfg)
        if not previous or not verified_write(backup, previous) then return false end
        using_backup = true
    end
    if not verified_write(SITE_PATH, raw) then return false end
    using_backup = false
    scfg = next_site
    os.remove(backup)
    return true
end

local function update_site(changes)
    local copy = {}
    for k,v in pairs(scfg) do copy[k] = v end
    for k,v in pairs(changes) do copy[k] = v end
    local ok, saved = pcall(save_site, copy)
    if not ok or not saved then
        log.error("config", "站点配置保存失败")
        return false
    end
    return true
end

-- 写参数：站点身份需读回确认
function _M.set(key, val)
    if vfd_port_key(key) then
        local port = {}
        for k, v in pairs(scfg.vfd_u1) do port[k] = v end
        port[key] = val
        return update_site({vfd_u1 = port})
    end
    if SITE_KEYS[key] then
        if key == "project_id" and not _M.valid_project(val) then return false end
        return update_site({[key] = val})
    else
        cfg[key] = val
        save_to(CONFIG_PATH, cfg)
    end
end

-- 单次提交型号和完整串口参数，避免断电后新型号配旧串口。
-- 纯 IO 不使用 U1，保留原参数。下次选择变频器会重新绑定。
function _M.select_vfd(id, meta)
    local changes = { vfd_table_id = id }
    local bound = {}
    if id ~= 0 then
        local u1 = meta.port_override.u1
        local port = {}
        for key in pairs(VFD_KEYS) do
            port[key] = u1[key:sub(4)]
            bound[#bound+1] = key
        end
        changes.vfd_u1 = port
    end
    return update_site(changes), bound
end

-- 批量写业务参数：改内存后只落盘一次
-- 逐 key 调 set() 会连续写 4~8 次文件，中途掉电可能留下"波特率已改、停止位未改"的半套参数
function _M.set_many(tbl)
    local n = 0
    for k, v in pairs(tbl) do
        cfg[k] = v
        n = n + 1
    end
    if n > 0 then save_to(CONFIG_PATH, cfg) end
    return n
end

-- ============================================================
-- 点表串口参数绑定（换表即覆写）
-- ============================================================
-- 语义：点表编号变更时，把该点表自带的串口参数全量写进 gateway 文件并落盘，
--       之后现场手动改 uX_* 会一直保留，直到下一次换表再被整组覆盖。
-- 覆盖范围：u1（下行设备口）+ 点表 port_override 里显式出现的其它端口。
--           u2（上位机从站口）不在范围内：上位机波特率由现场决定，不能跟着点表跑。
-- 生效值：port_override[field] 或 profile 默认——缺什么补什么，保证四字段全量，
--         避免从 pt5(2400) 换到没有 port_override 的 pt6 时残留 2400。
-- 返回：生效值真正发生变化的 key 列表（供 /s2 change 上报），没变化返回空表
function _M.bind_port_params(meta)
    local ov = (meta and meta.port_override) or {}

    -- 目标端口集合
    local targets = { u1 = true }
    for name in pairs(ov) do targets[name] = true end

    local vals    = {}
    local changed = {}

    for name in pairs(targets) do
        local p = profile.ports[name]
        if p and p.enabled then
            local o = ov[name] or {}
            for _, field in ipairs({ "baudrate", "databits", "stopbits", "parity" }) do
                local key = name .. "_" .. field
                local v   = o[field]
                if v == nil then v = p[field] end
                if v ~= nil then
                    -- 与"当前生效值"比较：没有显式 key 时生效值是 profile 默认，
                    -- 这样从干净设备选 pt5 也能识别出 baudrate 由 9600 变成 2400
                    if _M.get(key) ~= v then changed[#changed + 1] = key end
                    vals[key] = v
                end
            end
        end
    end

    _M.set_many(vals)
    return changed
end

-- 恢复出厂前置回调：MQTT 侧注册（清除 broker 上保留的心跳消息等）
-- 回调里只做"入队"这类轻量动作，真正发出去要靠下面的等待窗口
local pre_reset_hook
function _M.set_pre_reset(fn)
    pre_reset_hook = fn
end

-- 恢复出厂：清空业务配置 → 删除 gateway 文件 → 删除站点身份中的点表编号 → 重启
-- 站点身份中：point_table_id 重置为未配置哨兵值（重新等待远程下发），
--            但保留 up_slave_addr / meter_index，避免多台网关恢复出厂后从站地址冲突
function _M.factory_reset()
    log.warn("config", "恢复出厂设置！（保留站点从站地址与台号，点表重置为未配置）")
    local reset = {project_id = UNSET_PROJECT}
    if SITE_KEYS.point_table_id then reset.point_table_id = UNCONFIGURED_TABLE_ID end
    if board.is_ehv then
        reset.vfd_table_id = SITE_DEFAULT.vfd_table_id
        reset.vfd_u1 = {} -- 清除换表绑定和手动参数，启动时用 PT7 默认值
    end
    if not update_site(reset) then return false end
    cfg = {}
    os.remove(CONFIG_PATH)
    log.info("config", "业务配置文件已删除，点表已重置为未配置，即将重启...")

    -- 重启前留给外部一次善后机会：MQTT 指令与长按按键两条恢复出厂路径都会走到这里。
    -- 典型用途是清掉 broker 上的 retained 心跳，否则平台上该 SN 会永久残留一条旧心跳。
    if pre_reset_hook then
        pcall(pre_reset_hook)
        -- 等 QoS1 的 PUBACK 回来再重启；PC 单测环境没有 sys 时跳过等待
        if sys and sys.wait then sys.wait(800) end
    end

    rtos.reboot()
end

-- ============================================================
-- 模块加载时自动 init（require "config" 即运行）
-- 前提：main.lua 已先 require "board"
-- ============================================================
load_site()
load_gateway()

-- 开机锁定运行项目。远程 set 只改待生效值，断线重连也不切换项目。
local project = _M.get("project_id")
if _M.valid_project(project) and project ~= UNSET_PROJECT then
    _M.active_project = project
end

do
    local site_desc = (next(SITE_DEFAULT) ~= nil) and ("站点文件=" .. SITE_PATH) or "无站点文件"
    log.info("config", "初始化完成", "文件=" .. CONFIG_PATH, site_desc, "板型=" .. board.name)
end

return _M
