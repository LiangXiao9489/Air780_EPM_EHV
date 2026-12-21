--[[
@module  point_store
@summary 点位语义值缓存（新模型）：raw 原始字 + value 语义值 双存
@version 1.0
@date    2026.12.11
@usage
  local point_store = require "point_store"
  point_store.init(model)                       -- model 来自 point_schema.load

  -- 采集侧（step8 的 collector 调用）
  point_store.write_down("ua", {0x0953}, 0)     -- 原始字 + 错误码

  -- 读（MQTT 上报 / 上行视图求值的值来源）
  local v, err, ts = point_store.get("ua")      -- 派生点自动按 from 链求值
  local words, err, ts = point_store.get_raw("ua")  -- 原始字（仅采集点）

  -- 写穿透成功后回填缓存（step6 调用）
  point_store.write_value("cool_set_temp", 22)

设计要点：
  * raw 与 value 双存：
      raw   = 采集到的原始寄存器字数组（原值透传、分字读取、逐字节兼容旧行为用）
      value = codec 解码后的语义值（i16 已带符号；MQTT 语义值、派生点计算用）
  * 派生点不建 slot，读时按 from 链现算，ts 取源点（与旧 calc 行为一致）
  * 错误时 value=nil 且 errcode 置位；raw 保留采集侧写入的内容（通常 0xFFFF）
  * 不读 config、不碰硬件、不依赖 log：站点参数与策略实现均由调用方注入
]]

local codec = require "mb_codec"

local _M = {}

-- ============================================================
-- 错误码 / 返回原因
-- ============================================================
_M.ERR_UNINIT    = 0x08          -- 尚未采集过（与旧 store.ERR_UNINIT 一致）
_M.ERR_NOT_FOUND = 0x02          -- 点位不存在
_M.ERR_NO_RAW    = "derived"     -- 派生点没有原始字
_M.ERR_NO_STRAT  = 0x04          -- 策略未实现（从站设备故障）
_M.ERR_OVERFLOW  = "overflow"    -- 编码溢出（写回填时）

-- ============================================================
-- 内部状态
-- ============================================================
local slots = {}       -- slots[point_id] = { raw={}, value=, errcode=, ts=, point= }
local order = {}       -- 点表顺序的 point_id 数组
local by_point = {}    -- point_id -> point（model.by_id）
local strategies = {}  -- name -> { forward=fn, backward=fn }
local clock = function() return os.time() end

local function warn(...)
    if log and log.warn then log.warn("point_store", ...) end
end

-- ============================================================
-- 初始化
--   opts.strategies: { [name] = { forward=fn(v, args, ctx), backward=fn(v, args, ctx) } }
--   opts.clock:      测试注入的时钟函数，默认 os.time
-- ============================================================
function _M.init(model, opts)
    opts = opts or {}
    if type(model) ~= "table" or type(model.points) ~= "table" then
        return false, "model 无效"
    end

    slots = {}
    order = {}
    by_point = model.by_id or {}
    strategies = opts.strategies or {}
    clock = opts.clock or function() return os.time() end

    for i = 1, #model.points do
        local p = model.points[i]
        order[#order + 1] = p.id
        if p.downlink then
            local n = p.downlink.count or 1
            local raw = {}
            for k = 1, n do raw[k] = 0xFFFF end
            slots[p.id] = {
                raw     = raw,
                value   = nil,
                errcode = _M.ERR_UNINIT,
                ts      = 0,
                point   = p,
            }
        end
    end
    return true
end

-- ============================================================
-- 采集侧写入：原始字 + 错误码
--   words: 字数组（长度必须等于 downlink.count）
--   errcode: 0 表示采集成功；非 0 表示总线失败/异常
-- ============================================================
function _M.write_down(pid, words, errcode)
    local slot = slots[pid]
    if not slot then
        warn("write_down 未找到采集点", "point_id=" .. tostring(pid))
        return false, _M.ERR_NOT_FOUND
    end
    local p = slot.point
    local n = p.downlink.count or 1
    if type(words) ~= "table" or #words < n then
        warn("write_down 字数不足", "point_id=" .. tostring(pid),
             "need=" .. n, "got=" .. tostring(type(words) == "table" and #words or "nil"))
        return false, "bad_words"
    end

    for i = 1, n do slot.raw[i] = words[i] & 0xFFFF end
    slot.ts = clock()

    if errcode == nil or errcode == 0 then
        local v, derr = codec.decode(p.downlink.type, slot.raw, { order = p.downlink.order })
        if v == nil then
            slot.value = nil
            slot.errcode = _M.ERR_NO_STRAT   -- 解码失败归为设备侧数据错误
            warn("write_down 解码失败", "point_id=" .. tostring(pid), tostring(derr))
            return false, derr
        end
        slot.value = v
        slot.errcode = 0
        return true
    else
        slot.value = nil
        slot.errcode = errcode
        return true
    end
end

-- ============================================================
-- 派生点求值（内部）：from 链 + 策略正向
-- ============================================================
local function eval_derived(p)
    local src_v, src_err, src_ts = _M.get(p.from)
    if src_v == nil then
        return nil, src_err or _M.ERR_NOT_FOUND, src_ts or 0
    end
    if p.strategy then
        local impl = strategies[p.strategy]
        if not impl or not impl.forward then
            warn("策略未注入 forward", "point_id=" .. tostring(p.id), "strategy=" .. tostring(p.strategy))
            return nil, _M.ERR_NO_STRAT, src_ts
        end
        -- 策略第二返回值可选：策略可用 (nil, errcode) 表达「算不出来」的原因，
        -- 例如变比点采集失败要透出 0x0B，而不是笼统的 0x04（其余策略仍只返回单值）
        local ok, res, rerr = pcall(impl.forward, src_v, p.args, { get = _M.get })
        if not ok then
            warn("策略执行失败", "point_id=" .. tostring(p.id), tostring(res))
            return nil, _M.ERR_NO_STRAT, src_ts
        end
        if res == nil then
            if type(rerr) == "number" then
                return nil, rerr, src_ts
            end
            return nil, _M.ERR_NO_STRAT, src_ts
        end
        return res, 0, src_ts
    end
    -- identity
    return src_v, 0, src_ts
end

-- ============================================================
-- 读语义值
--   返回：value, errcode, ts
--   尚未采集：nil, 0x08, 0
--   采集失败：nil, errcode, ts
-- ============================================================
function _M.get(pid)
    local p = by_point[pid]
    if not p then return nil, _M.ERR_NOT_FOUND, 0 end

    if p.from then
        return eval_derived(p)
    end

    local slot = slots[pid]
    if not slot then return nil, _M.ERR_NOT_FOUND, 0 end
    return slot.value, slot.errcode, slot.ts
end

-- ============================================================
-- 读原始字（仅采集点）
--   返回：words, errcode, ts；派生点返回 nil, "derived"
-- ============================================================
function _M.get_raw(pid)
    local p = by_point[pid]
    if not p then return nil, _M.ERR_NOT_FOUND, 0 end
    if p.from then return nil, _M.ERR_NO_RAW, 0 end
    local slot = slots[pid]
    if not slot then return nil, _M.ERR_NOT_FOUND, 0 end
    return slot.raw, slot.errcode, slot.ts
end

-- ============================================================
-- 写穿透成功后回填缓存：value -> encode -> raw
--   返回：true / false, reason
-- ============================================================
function _M.write_value(pid, value)
    local slot = slots[pid]
    if not slot then return false, _M.ERR_NOT_FOUND end
    local p = slot.point
    local words, overflow, derr = codec.encode(p.downlink.type, value, {
        order = p.downlink.order,
        round = "round",
    })
    if not words then return false, derr or "encode_fail" end
    if overflow then return false, _M.ERR_OVERFLOW end
    for i = 1, #words do slot.raw[i] = words[i] end
    slot.value = value
    slot.errcode = 0
    slot.ts = clock()
    return true
end

-- ============================================================
-- 查询辅助
-- ============================================================
function _M.get_slot(pid)
    return slots[pid]
end

function _M.get_point(pid)
    return by_point[pid]
end

function _M.point_ids()
    return order
end

return _M
