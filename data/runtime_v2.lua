--[[
@module  runtime_v2
@summary 新模型运行时装配：点表 -> model -> 地址索引 -> 缓存 -> 读写管线 -> 采集调度
@version 1.0
@date    2026.12.11
@usage
  local rt = require "runtime_v2"
  if rt.is_new(pt) then
      local ok, err = rt.init(pt, {
          meter_index    = 1,        -- site_cfg.meter_index
          up_slave_addr  = 1,        -- site_cfg.up_slave_addr
          writer         = nil,      -- 硬件就绪后 rt.set_writer(fn) 二次绑定
          clock          = os.time,
      })
  end

  -- 采集
  for _, blk in ipairs(rt.poll_blocks()) do ... rt.on_poll(blk, words, err) end
  -- 上位机
  rt.read(up_dev, reg_type, addr, qty)
  rt.write(up_dev, reg_type, addr, words)
  -- MQTT
  rt.mqtt_set(dev, tag, value)
  rt.point_ids() / rt.get(pid) / rt.get_raw(pid) / rt.get_point(pid)

装配顺序不可调整：
  model(结构校验) -> addr_index(地址展开，依赖 meter_index) -> store -> 读/写管线 -> 采集块
任何一步失败都返回 false + 原因，调用方据此决定「仅保活」。
]]
local schema     = require "point_schema"
local addr_index = require "addr_index"
local point_store = require "point_store"
local uplink_read = require "uplink_read"
local uplink_write = require "uplink_write"
local mqtt_write = require "mqtt_write"
local collector  = require "collector"
local registry   = require "strategy_registry"

local _M = {}

_M.ready   = false
_M.mode    = "v2"
_M.model   = nil
_M.index   = nil
_M.store   = point_store

local function warn(...)
    if log and log.warn then log.warn("runtime_v2", ...) end
end

-- 是否为「新模型格式」点表（有 points 数组，无旧 regs 数组）
function _M.is_new(pt)
    return type(pt) == "table" and type(pt.points) == "table" and pt.regs == nil
end

-- ============================================================
-- 装配
-- ============================================================
function _M.init(pt, opts)
    opts = opts or {}
    if not _M.is_new(pt) then
        return false, "不是新格式点表"
    end

    local model, err = schema.load(pt, { strategies = registry })
    if not model then
        return false, "点表校验失败: " .. tostring(err)
    end

    local meter_index = tonumber(opts.meter_index) or 1
    local up_dev = tonumber(opts.up_slave_addr)
        or tonumber((pt.meta and pt.meta.up_slave_addr) or nil) or 1

    local idx, ierr = addr_index.build(model, {
        meter_index    = meter_index,
        default_up_dev = up_dev,
        stride         = pt.meta and pt.meta.stride or nil,
    })
    if not idx then
        return false, "地址展开失败: " .. tostring(ierr)
    end

    local impls = registry.build_impls()

    -- 启动期暴露「点表引用了但实现没加载」的策略，避免运行期才发现
    if log and log.error then
        local missing, seen = {}, {}
        for i = 1, #model.points do
            local s = model.points[i].strategy
            if s and not impls[s] and not seen[s] then
                seen[s] = true
                missing[#missing + 1] = s
            end
        end
        if #missing > 0 then
            log.error("runtime_v2", "策略实现缺失，相关派生点将为 nil",
                      table.concat(missing, ","))
        end
    end

    local ok, serr = point_store.init(model, {
        strategies = impls,
        clock      = opts.clock or os.time,
    })
    if not ok then
        return false, "缓存初始化失败: " .. tostring(serr)
    end

    ok, serr = uplink_read.init(idx, point_store)
    if not ok then
        return false, "读管线初始化失败: " .. tostring(serr)
    end

    ok, serr = uplink_write.init(idx, point_store, {
        strategies = impls,
        writer     = opts.writer,
    })
    if not ok then
        return false, "写管线初始化失败: " .. tostring(serr)
    end

    ok, serr = mqtt_write.init(model, uplink_write, point_store)
    if not ok then
        return false, "MQTT 写适配初始化失败: " .. tostring(serr)
    end

    ok, serr = collector.init(model, point_store, { max_regs = 125, max_bits = 2000 })
    if not ok then
        return false, "采集调度初始化失败: " .. tostring(serr)
    end

    _M.model = model
    _M.index = idx
    _M.ready = true

    log.info("runtime_v2", "新模型装配完成",
             "点位=" .. #model.points,
             "下行=" .. #model.downlinks,
             "视图=" .. #model.views,
             "上行条目=" .. tostring(idx.entry_count),
             "meter_index=" .. meter_index,
             "up_dev=" .. up_dev,
             "MQTT设备号=" .. tostring(model.meta.up_dev_id or "(随下行dev)"),
             "轮询块=" .. #collector.blocks())
    return true
end

function _M.set_writer(fn)
    return uplink_write.set_writer(fn)
end

-- 本点表实际使用的上行从站地址（从站白名单用）
function _M.up_devs()
    if _M.index and _M.index.up_devs then return _M.index.up_devs end
    return {}
end

-- ============================================================
-- 采集
-- ============================================================
function _M.poll_blocks()
    return collector.blocks()
end

function _M.local_blocks()
    return collector.local_blocks()
end

function _M.on_poll(blk, words, errcode)
    return collector.on_response(blk, words, errcode)
end

-- ============================================================
-- 上位机（Modbus 从站）
-- ============================================================
function _M.read(up_dev, reg_type, addr, qty)
    return uplink_read.read(up_dev, reg_type, addr, qty)
end

function _M.write(up_dev, reg_type, addr, words)
    return uplink_write.write(up_dev, reg_type, addr, words)
end

-- ============================================================
-- MQTT
-- ============================================================
function _M.mqtt_set(dev, tag, value)
    return mqtt_write.write(dev, tag, value)
end

function _M.tags(dev)
    return mqtt_write.tags(dev)
end

-- ============================================================
-- 缓存访问（report / call 用）
-- ============================================================
function _M.point_ids()
    return point_store.point_ids()
end

function _M.get(pid)
    return point_store.get(pid)
end

function _M.get_raw(pid)
    return point_store.get_raw(pid)
end

function _M.get_point(pid)
    return point_store.get_point(pid)
end

return _M
