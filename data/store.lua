--[[
@module  store
@summary 寄存器缓存层（整个网关共享的数据中枢）
@version 2.0
@date    2026.11.18
@usage
本模块负责寄存器缓存的全生命周期管理，是网关唯一的数据源：
  - 主站轮询 / 本地采样 → 写缓存
  - 从站应答上位机     → 读缓存
  - MQTT report/down    → 读缓存 / 经 writer 写缓存

每个 slot 同时存 A 侧 (dev_id, s_addr) 和 B 侧 (dev_id, n_addr)：
  cache_a[dev_id][s_addr] = slot   — 下行采集侧更新用
  cache_b[dev_id][reg_type][n_addr] = slot   — 上行从站读取用
EPM 的 s_addr 与 n_addr 不同（协议转换）；EHV 二者相同（100 转 100）。

写入路径由板型决定，通过 set_writer() 注册：
  EPM → write_through（485 写穿透到从机）
  EHV → do_write（本机继电器）

对外 API：
  init(pt)                            展开点表建 slot（main 调用，只调用一次）
  set_writer(fn)                      注册写入实现 fn(reg, val) -> ok, err
  set_by_tag(dev_id, tag, val)        统一写入入口（down.lua 用）
  write_by_a(dev_id, s_addr, data, err)  采集成功后写缓存
  read_by_b(dev_id, reg_type, n_addr)  从站读缓存（返回 data, errcode）
  read_by_a(dev_id, s_addr)           按 A 侧地址读（调试用）
  get_reg_by_b(dev_id, reg_type, n_addr)  从站查完整点表配置
  get_reg_by_tag(dev_id, tag)         按 tag 查完整配置（含 ch / rw）
  read_by_tag(dev_id, tag)            按 tag 读缓存值
  get_slot_by_tag(dev_id, tag)        按 tag 取 slot（data/errcode/ts）
  get_all_regs()                      展开后的完整 reg 表（采集用）
  get_regs_by_dev(dev_id)             按设备取 regs
  get_devs()                          返回 slave_dev 列表（下行设备号）
  get_uplink_devs()                   返回上行从站地址列表（重映射后）
  get_up_dev(down_dev)                下行设备号 → 上行地址（无映射返回自身）
  get_down_dev(up_dev)                上行地址 → 下行设备号（未知返回 nil）
  get_primary_dev()                   返回第一个设备 id（本地 IO 用）
  has_n_addr(dev_id, reg_type, n_addr) 判断 B 侧地址是否存在
  get_point_values()                  按点位聚合当前缓存值（上报用）

持久化：纯 RAM，重启后由采集侧重新填充。
]]

local _M = {}

-- ============================================================
-- 错误码
-- ============================================================
_M.ERR_UNINIT = 0x08   -- 未采集过（缓存状态标记，永不上总线）

-- set_by_tag 失败原因（字符串，down.lua 归类用）
_M.ERR_NOT_FOUND = "not_found"
_M.ERR_READONLY  = "readonly"
_M.ERR_NO_WRITER = "no_writer"
_M.ERR_WRITE     = "write_fail"

-- ============================================================
-- 缓存状态
-- ============================================================
local cache_a = {}        -- cache_a[dev_id][s_addr] = slot
local cache_b = {}        -- cache_b[dev_id][reg_type][n_addr] = slot
local regs_by_b = {}      -- regs_by_b[dev_id][reg_type][n_addr] = 完整 reg
local regs_by_tag = {}    -- regs_by_tag[dev_id][tag] = 完整 reg（仅 group_offset==0）
local expanded_regs = {}  -- 展开后的完整点表
local dev_list = {}       -- slave_dev 原样（下行设备号）
local up2down = {}        -- 上行从站地址 → 下行设备号
local down2up = {}        -- 下行设备号 → 上行从站地址
local uplink_dev_list = {}-- 上行从站地址列表（顺序同 slave_dev）

local writer = nil        -- fn(reg, val) -> ok, err

-- ============================================================
-- 写入实现注册（板型相关）
-- ============================================================
function _M.set_writer(fn)
    writer = fn
    log.info("store", "写入实现已注册", fn and "ok" or "nil")
end

-- ============================================================
-- 判断 (dev_id, n_addr) 是否在 cache_b 里
-- ============================================================
local function has_n_addr(dev_id, reg_type, n_addr)
    return cache_b[dev_id] and cache_b[dev_id][reg_type]
        and cache_b[dev_id][reg_type][n_addr] ~= nil
end
_M.has_n_addr = has_n_addr

-- ============================================================
-- 初始化（从点表展开，建 slot + 双向索引）
-- ============================================================
function _M.init(pt)
    cache_a = {}
    cache_b = {}
    regs_by_b = {}
    regs_by_tag = {}
    expanded_regs = {}
    dev_list = {}

    if type(pt) ~= "table" or type(pt.regs) ~= "table" then
        log.error("store", "点表为空或格式错误")
        return false
    end

    local slave_dev = pt.meta.slave_dev or {}
    local regs_tpl = pt.regs or {}
    dev_list = slave_dev

    -- 上行地址映射：meta.uplink_dev = {[下行设备号] = 上行从站地址}，缺省=相同
    up2down = {}
    down2up = {}
    uplink_dev_list = {}
    local uplink_map = pt.meta.uplink_dev or {}

    -- 站点身份（/site_cfg.json）：上行从站地址 + 第几台表
    local config    = require "config"
    local site_up   = tonumber(config.get("up_slave_addr"))
    local meter_idx = tonumber(config.get("meter_index")) or 1
    local up_base_cfg = pt.meta.up_base              -- 数字（3/4/5 表）或按区表（热泵）
    local up_base_num = tonumber(up_base_cfg)
    local up_shift  = (meter_idx - 1) * 100          -- 每台步进 100
    local up_desc = "-"
    if type(up_base_cfg) == "table" then
        up_desc = "分区"
    elseif up_base_num and up_base_num > 0 then
        up_desc = tostring(up_base_num + up_shift)
    end

    if site_up ~= nil then
        if site_up < 1 or site_up > 247 or site_up % 1 ~= 0 then
            log.error("store", "站点身份错误", "up_slave_addr=" .. tostring(site_up))
            return false
        end
    end
    if meter_idx < 1 or meter_idx > 32 or meter_idx % 1 ~= 0 then
        log.error("store", "站点身份错误", "meter_index=" .. tostring(meter_idx))
        return false
    end

    for _, dev_id in ipairs(slave_dev) do
        local up_dev = site_up or uplink_map[dev_id] or dev_id
        if type(up_dev) ~= "number" or up_dev < 1 or up_dev > 247
            or up_dev % 1 ~= 0 then
            log.error("store", "点表错误", "dev_id=" .. dev_id,
                      "上行地址非法=" .. tostring(up_dev))
            return false
        end
        if up2down[up_dev] then
            log.error("store", "点表错误", "上行地址重复=" .. up_dev,
                      "dev_id=" .. dev_id)
            return false
        end
        up2down[up_dev] = dev_id
        down2up[dev_id] = up_dev
        uplink_dev_list[#uplink_dev_list + 1] = up_dev
    end

    log.info("store", "开始初始化", "设备数=" .. #slave_dev, "模板寄存器数=" .. #regs_tpl)

    for _, dev_id in ipairs(slave_dev) do
        cache_a[dev_id] = {}
        cache_b[dev_id] = {}
        regs_by_b[dev_id] = {}

        for _, tpl in ipairs(regs_tpl) do
            local reg_type = tpl.reg_type
            if reg_type == nil then
                log.error("store", "点表错误", "dev_id=" .. dev_id,
                          "tag=" .. tostring(tpl.tag) .. " 缺少 reg_type")
                return false
            end
            cache_b[dev_id][reg_type] = cache_b[dev_id][reg_type] or {}
            regs_by_b[dev_id][reg_type] = regs_by_b[dev_id][reg_type] or {}
            local count    = tpl.reg_count or 1
            local is_calc  = tpl.calc ~= nil      -- 派生点：不对应下行寄存器，按来源 tag 计算
            -- 区基址：数字 up_base（3/4/5 表）或按区表（热泵 tpl.zone）
            local zone_base = up_base_num or 0
            if type(up_base_cfg) == "table" then
                zone_base = tonumber(up_base_cfg[tpl.zone]) or 0
            end
            -- n_addr 为"台内偏移"，实际上行地址 = 区基址 + (meter_index-1)*100 + 偏移
            -- n_addr 省略（nil）= 仅采集、不上行
            local n_addr   = tpl.n_addr
            if n_addr ~= nil then n_addr = zone_base + up_shift + n_addr end

            -- 按区 up_base 时，有上行地址的点必须声明合法 zone
            if n_addr ~= nil and type(up_base_cfg) == "table" and not up_base_cfg[tpl.zone] then
                log.error("store", "点表错误", "dev_id=" .. dev_id,
                          "tag=" .. tostring(tpl.tag) .. " 缺少 zone 或 zone 非法=" .. tostring(tpl.zone))
                return false
            end

            if type(count) ~= "number" or count < 1 then
                log.error("store", "点表错误", "dev_id=" .. dev_id,
                          "tag=" .. tostring(tpl.tag), "reg_count 非法=" .. tostring(tpl.reg_count))
                return false
            end
            if (reg_type == 1 or reg_type == 2) and count > 1 then
                log.error("store", "点表错误", "dev_id=" .. dev_id,
                          "tag=" .. tostring(tpl.tag), "线圈/离散输入不支持 reg_count>1")
                return false
            end
            if is_calc and tpl.s_addr ~= nil then
                log.error("store", "点表错误", "dev_id=" .. dev_id,
                          "tag=" .. tostring(tpl.tag), "派生点不能同时指定 s_addr")
                return false
            end
            if not is_calc and tpl.s_addr == nil then
                log.error("store", "点表错误", "dev_id=" .. dev_id,
                          "tag=" .. tostring(tpl.tag), "非派生点缺少 s_addr")
                return false
            end

            -- 区间不重叠校验（n_addr 为空表示不上行，不参与上行校验）
            for i = 0, count - 1 do
                if not is_calc and cache_a[dev_id][tpl.s_addr + i] then
                    log.error("store", "点表错误", "dev_id=" .. dev_id,
                              "s_addr=" .. (tpl.s_addr + i) .. " 重复或区间重叠")
                    return false
                end
                if n_addr ~= nil and cache_b[dev_id][reg_type][n_addr + i] then
                    log.error("store", "点表错误", "dev_id=" .. dev_id,
                              "n_addr=" .. (n_addr + i) .. " 重复或区间重叠")
                    return false
                end
            end

            -- 离散输入/输入寄存器强制只读
            local rw = tpl.rw or "r"
            if reg_type == 2 or reg_type == 4 then
                rw = "r"
            end

            for i = 0, count - 1 do
                local s_addr  = (not is_calc) and (tpl.s_addr + i) or nil
                local cur_n   = (n_addr ~= nil) and (n_addr + i) or nil

                local slot = {
                    dev_id  = dev_id,
                    s_addr  = s_addr,
                    n_addr  = cur_n,
                    data    = 0xFFFF,
                    errcode = _M.ERR_UNINIT,
                    ts      = 0,
                }
                if s_addr ~= nil then
                    cache_a[dev_id][s_addr] = slot
                end
                if cur_n ~= nil then
                    cache_b[dev_id][reg_type][cur_n] = slot
                end

                local full_reg = {
                    dev_id       = dev_id,
                    num          = tpl.num,
                    tag          = tpl.tag,
                    s_addr       = s_addr,
                    n_addr       = cur_n,
                    base_s_addr  = tpl.s_addr,
                    base_n_addr  = n_addr,
                    reg_type     = reg_type,
                    reg_count    = count,
                    group_offset = i,
                    data_type    = tpl.data_type,
                    up_type      = tpl.up_type,      -- 上行编码类型（缺省=data_type，原值透传）
                    up_scale     = tpl.up_scale,     -- 上行倍率（仅 up_type 存在时生效）
                    calc         = tpl.calc,         -- 派生点定义（from/mode/max）
                    scale_factor = tpl.scale_factor,
                    rw           = rw,
                    ch           = tpl.ch,          -- 仅 EHV 的 DI/DO 有值
                    bits         = (i == 0) and tpl.bits or nil,
                }
                if cur_n ~= nil then
                    regs_by_b[dev_id][reg_type][cur_n] = full_reg
                end
                expanded_regs[#expanded_regs + 1] = full_reg

                if i == 0 then
                    regs_by_tag[dev_id] = regs_by_tag[dev_id] or {}
                    regs_by_tag[dev_id][tpl.tag] = full_reg
                end
            end
        end
    end

    log.info("store", "初始化完成",
             "总slot数=" .. #expanded_regs,
             "设备数=" .. #dev_list,
             "上行地址=" .. tostring(uplink_dev_list[1] or "-"),
             "上行基址=" .. up_desc)
    return true
end

-- ============================================================
-- 采集侧写入
-- ============================================================
function _M.write_by_a(dev_id, s_addr, data, err)
    local slot = cache_a[dev_id] and cache_a[dev_id][s_addr]
    if not slot then
        log.warn("store", "write_by_a",
                 "dev_id=" .. tostring(dev_id),
                 "s_addr=" .. tostring(s_addr),
                 "slot不存在")
        return false
    end
    slot.data = data
    slot.errcode = err or 0
    slot.ts = os.time()
    return true
end

-- ============================================================
-- 读取
-- ============================================================
function _M.read_by_b(dev_id, reg_type, n_addr)
    local by_type = cache_b[dev_id] and cache_b[dev_id][reg_type]
    local slot = by_type and by_type[n_addr]
    if not slot then
        return nil, 0x02
    end
    return slot.data, slot.errcode
end

function _M.read_by_a(dev_id, s_addr)
    local slot = cache_a[dev_id] and cache_a[dev_id][s_addr]
    if not slot then return nil, 0x02 end
    return slot.data, slot.errcode
end

-- ============================================================
-- 点表查询
-- ============================================================
function _M.get_reg_by_b(dev_id, reg_type, n_addr)
    local by_type = regs_by_b[dev_id] and regs_by_b[dev_id][reg_type]
    return by_type and by_type[n_addr] or nil
end

function _M.get_all_regs()
    return expanded_regs
end

function _M.get_regs_by_dev(dev_id)
    local result = {}
    for _, r in ipairs(expanded_regs) do
        if r.dev_id == dev_id then
            result[#result + 1] = r
        end
    end
    return result
end

function _M.get_devs()
    return dev_list
end

-- 上行/下行设备号映射（从站地址重映射用）
function _M.get_uplink_devs()
    return uplink_dev_list
end

function _M.get_up_dev(down_dev)
    return down2up[down_dev] or down_dev
end

function _M.get_down_dev(up_dev)
    return up2down[up_dev]
end

function _M.get_primary_dev()
    return dev_list[1]
end

-- ============================================================
-- 派生点：按来源 tag + 变换规则计算（不对应下行寄存器）
-- calc = { from = "p", mode = "pos" | "neg" | "raw", max = 32767 }
-- ============================================================
local function calc_value(dev_id, calc)
    if not calc or not calc.from then return nil, 0x02 end
    local v, err = _M.read_by_tag(dev_id, calc.from)
    if v == nil then return nil, err or 0x02 end

    local mode = calc.mode or "raw"
    if mode == "pos" then
        if v <= 0 then v = 0 end
    elseif mode == "neg" then
        if v >= 0 then v = 0 else v = -v end
    end

    local maxv = calc.max or 32767
    if v > maxv then v = maxv end
    return v, 0
end

-- 上行读：统一处理普通点位与派生点（slave 用）
-- 返回: value, errcode, reg
function _M.read_up(dev_id, reg_type, n_addr)
    local reg = _M.get_reg_by_b(dev_id, reg_type, n_addr)
    if not reg then return nil, 0x02, nil end
    if reg.calc then
        local v, err = calc_value(dev_id, reg.calc)
        return v, err, reg
    end
    local data, err = _M.read_by_b(dev_id, reg_type, n_addr)
    return data, err, reg
end

-- MQTT 专用：按 tag 查 reg / 读缓存值
-- ============================================================
function _M.get_reg_by_tag(dev_id, tag)
    if not regs_by_tag[dev_id] then return nil end
    return regs_by_tag[dev_id][tag]
end

function _M.read_by_tag(dev_id, tag)
    local reg = _M.get_reg_by_tag(dev_id, tag)
    if not reg then
        return nil, _M.ERR_UNINIT
    end
    -- 派生点：按来源点位计算
    if reg.calc then
        return calc_value(dev_id, reg.calc)
    end
    -- 未映射上行的点位（n_addr=nil）直接读采集侧缓存
    if reg.n_addr == nil then
        return _M.read_by_a(dev_id, reg.base_s_addr)
    end
    return _M.read_by_b(dev_id, reg.reg_type, reg.n_addr)
end

function _M.get_slot_by_tag(dev_id, tag)
    local reg = _M.get_reg_by_tag(dev_id, tag)
    if not reg then return nil end
    -- 派生点：构造临时 slot，ts 取来源点位时间
    if reg.calc then
        local v, err = calc_value(dev_id, reg.calc)
        if v == nil then return nil end
        local src = _M.get_slot_by_tag(dev_id, reg.calc.from)
        return { data = v, errcode = err or 0, ts = src and src.ts or 0 }
    end
    if reg.n_addr == nil then
        return cache_a[dev_id] and cache_a[dev_id][reg.base_s_addr]
    end
    local by_type = cache_b[dev_id] and cache_b[dev_id][reg.reg_type]
    return by_type and by_type[reg.n_addr]
end

-- ============================================================
-- 统一写入入口（down.lua / 从站写穿透共用）
-- 返回: true / false, reason
-- ============================================================
function _M.set_by_tag(dev_id, tag, val)
    local reg = _M.get_reg_by_tag(dev_id, tag)
    if not reg then
        return false, _M.ERR_NOT_FOUND
    end
    if reg.rw ~= "rw" and reg.rw ~= "w" then
        return false, _M.ERR_READONLY
    end
    if (reg.reg_count or 1) > 1 then
        -- 多寄存器写由 down.lua 走专用路径，这里不处理
        return false, _M.ERR_WRITE
    end
    if not writer then
        log.error("store", "未注册写入实现，无法写入", "tag=" .. tostring(tag))
        return false, _M.ERR_NO_WRITER
    end

    local ok, err = writer(reg, val)
    if not ok then
        return false, err or _M.ERR_WRITE
    end

    -- 写成功后同步缓存，保证从站/MQTT 立即读到新值
    _M.write_by_a(dev_id, reg.s_addr, val, 0)
    return true
end

-- ============================================================
-- 调试/上报用：按点位聚合当前所有缓存值
-- ============================================================
function _M.get_point_values()
    local result = {}
    local seen = {}

    for _, reg in ipairs(expanded_regs) do
        if reg.group_offset == 0 then
            -- 去重键用 tag：n_addr 可能跨设备重复，也可能为空（仅采集点）
            local key = reg.dev_id .. ":" .. reg.tag
            if not seen[key] then
                seen[key] = true

                local values = {}
                local errcode = 0
                local ts = 0
                if reg.calc then
                    -- 派生点：值按来源点位计算，时间戳用来源点位
                    local v, err = calc_value(reg.dev_id, reg.calc)
                    local src = _M.get_slot_by_tag(reg.dev_id, reg.calc.from)
                    values[1] = v
                    errcode = err or 0
                    ts = src and src.ts or 0
                else
                    local dev_cache = cache_a[reg.dev_id] or {}
                    for i = 0, (reg.reg_count or 1) - 1 do
                        local slot = dev_cache[reg.base_s_addr + i]
                        if slot then
                            values[#values + 1] = slot.data
                            if i == 0 then ts = slot.ts or 0 end
                            if errcode == 0 and slot.errcode and slot.errcode ~= 0 then
                                errcode = slot.errcode
                            end
                        else
                            values[#values + 1] = nil
                        end
                    end
                end

                result[#result + 1] = {
                    tag          = reg.tag,
                    dev_id       = reg.dev_id,
                    reg_type     = reg.reg_type,
                    reg_count    = reg.reg_count or 1,
                    data_type    = reg.data_type,
                    scale_factor = reg.scale_factor,
                    bits         = reg.bits,
                    values       = values,
                    errcode      = errcode,
                    ts           = ts,
                }
            end
        end
    end

    return result
end

return _M
