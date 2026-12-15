--[[
@module  data_src
@summary MQTT 上行/下行数据源适配层（新模型 runtime_v2 单栈）
@version 2.0
@date    2026.12.12
@usage
  local ds = require "data_src"

  ds.ready()                     -- 数据层是否就绪
  ds.point_values()              -- { {dev_id, tag, values={v1,v2...}, errcode, ts}, ... }
  ds.slot_of(dev_id, tag)        -- { data=, ts=, errcode= } 或 nil
  ds.has_tag(dev_id, tag)        -- bool
  ds.set_by_tag(dev_id, tag, v)  -- ok, reason("not_found"|"readonly"|"write_fail")

说明：
- 旧 store 已废弃，本层只对接 runtime_v2；
- values[1] 是点位语义值；多寄存器点（u32/f32）额外带原始低位字，
  与旧载荷保持一致（平台侧解析代码不用改）；
- 派生点（无下行）只有 values[1]，ts 取源点位；
- 数据层未就绪（点表非法等保活场景）时所有查询返回空，绝不抛错，
  保证 MQTT/OTA 通道仍能工作。
]]
local rt = require "runtime_v2"

local _M = {}

local cache = { tag_map = nil }

local function ready()
    return rt.ready == true
end

-- (dev_id, tag) -> point
local function tag_map()
    if cache.tag_map then return cache.tag_map end
    local map = {}
    if ready() then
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
    end
    cache.tag_map = map
    return map
end

-- MQTT 设备号（报文 d 的 key）：与下行从机地址刻意解耦
--   解析顺序：点位 up_dev_id（一网关多设备） > 点表 meta.up_dev_id > 兜底 downlink.dev
--   单设备点表在 meta 里写 1（如 pt1/pt6），平台侧恒为 1，靠 topic 的 SN 区分网关；
--   downlink.dev（如 17）只用于 485 报文，绝不出现在 MQTT 侧。
function _M.dev_of(p)
    local seen = {}
    local dl_dev = nil
    while p do
        if p.up_dev_id then return p.up_dev_id end
        if not dl_dev and p.downlink then dl_dev = p.downlink.dev end
        if not p.from or seen[p.id] then break end
        seen[p.id] = true
        p = rt.get_point(p.from)
    end

    local meta = rt.model and rt.model.meta
    if meta and meta.up_dev_id then return meta.up_dev_id end
    return dl_dev
end

local function v2_point_values()
    local out = {}
    for _, pid in ipairs(rt.point_ids()) do
        local p = rt.get_point(pid)
        if p then
            local v, errcode, ts = rt.get(pid)
            local values = { v or 0 }

            -- 多寄存器采集点：附带原始低位字（与旧载荷一致）；派生点只有首值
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
    return ready()
end

function _M.point_values()
    if not ready() then return {} end
    return v2_point_values()
end

function _M.slot_of(dev_id, tag)
    if not ready() then return nil end
    local p = tag_map()[dev_id] and tag_map()[dev_id][tag]
    if not p then return nil end
    local v, errcode, ts = rt.get(p.id)
    return { data = v, ts = ts, errcode = errcode }
end

function _M.has_tag(dev_id, tag)
    if not ready() then return false end
    return tag_map()[dev_id] ~= nil and tag_map()[dev_id][tag] ~= nil
end

function _M.set_by_tag(dev_id, tag, value)
    if not ready() then return false, "not_found" end
    return rt.mqtt_set(dev_id, tag, value)
end

return _M
