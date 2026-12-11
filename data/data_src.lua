--[[
@module  data_src
@summary MQTT 上行/下行数据源适配层（新模型 runtime_v2 / 旧 store 双栈）
@version 1.0
@date    2026.12.11
@usage
  local ds = require "data_src"

  ds.ready()                     -- 数据层是否就绪
  ds.point_values()              -- { {dev_id, tag, values={v1,v2...}, errcode, ts}, ... }
  ds.slot_of(dev_id, tag)        -- { data=, ts=, errcode= } 或 nil
  ds.has_tag(dev_id, tag)        -- bool
  ds.set_by_tag(dev_id, tag, v)  -- ok, reason("not_found"|"readonly"|"write_fail")

说明：
- 新模型下 values[1] 是点位语义值；多寄存器点（u32/f32）额外带原始低字，
  与旧 store.get_point_values() 的载荷保持一致；
- 派生点（无下行）只有 values[1]，ts 取源点位，和旧 calc 行为一致。
]]
local store = require "store"
local rt    = require "runtime_v2"

local _M = {}

-- ============================================================
-- 新模型侧
-- ============================================================
local cache = { tag_map = nil }

-- (dev_id, tag) -> point
local function tag_map()
    if cache.tag_map then return cache.tag_map end
    local map = {}
    for _, pid in ipairs(rt.point_ids()) do
        local p = rt.get_point(pid)
        if p then
            local dev = _M.dev_of(p)
            if dev ~= nil then
                map[dev] = map[dev] or {}
                map[dev][p.id] = p
            end
        end
    end
    cache.tag_map = map
    return map
end

-- 点位所属下行设备号：派生点沿 from 链回溯到采集点
function _M.dev_of(p)
    local seen = {}
    while p do
        if p.downlink then return p.downlink.dev end
        if not p.from or seen[p.id] then return nil end
        seen[p.id] = true
        p = rt.get_point(p.from)
    end
    return nil
end

local function v2_point_values()
    local out = {}
    for _, pid in ipairs(rt.point_ids()) do
        local p = rt.get_point(pid)
        if p then
            local v, errcode, ts = rt.get(pid)
            local values = { v or 0 }

            -- 多寄存器采集点：附带原始低字（与旧载荷一致）；派生点只有首值
            if p.downlink and (p.downlink.count or 1) > 1 then
                local raw = rt.get_raw(pid)
                for i = 2, p.downlink.count do
                    values[i] = (raw and raw[i]) or 0
                end
            end

            out[#out + 1] = {
                dev_id  = _M.dev_of(p),
                tag     = p.id,
                values  = values,
                errcode = errcode or 0,
                ts      = ts or 0,
            }
        end
    end
    return out
end

-- ============================================================
-- 对外接口
-- ============================================================
function _M.ready()
    if rt.ready then return true end
    local regs = store.get_all_regs()
    return regs and #regs > 0
end

function _M.point_values()
    if rt.ready then return v2_point_values() end
    return store.get_point_values()
end

function _M.slot_of(dev_id, tag)
    if rt.ready then
        local p = tag_map()[dev_id] and tag_map()[dev_id][tag]
        if not p then return nil end
        local v, errcode, ts = rt.get(p.id)
        return { data = v, ts = ts, errcode = errcode }
    end
    return store.get_slot_by_tag(dev_id, tag)
end

function _M.has_tag(dev_id, tag)
    if rt.ready then
        return tag_map()[dev_id] ~= nil and tag_map()[dev_id][tag] ~= nil
    end
    return store.get_reg_by_tag(dev_id, tag) ~= nil
end

function _M.set_by_tag(dev_id, tag, value)
    if rt.ready then
        return rt.mqtt_set(dev_id, tag, value)
    end
    return store.set_by_tag(dev_id, tag, value)
end

return _M
