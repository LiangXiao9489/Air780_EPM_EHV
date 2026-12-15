--[[
@module  mqtt_write
@summary MQTT 写入适配层：(dev_id, tag, value) -> 统一写管线
@version 1.0
@date    2026.12.11
@usage
  local mqtt_write = require "mqtt_write"
  mqtt_write.init(model, uplink_write, point_store)

  local ok, reason = mqtt_write.write(dev_id, tag, value)
  -- ok=true；失败 reason ∈ {"not_found", "readonly", "write_fail"}

为什么需要这一层：
  MQTT 用 (设备号, 点位 tag) 寻址，Modbus 从站用 (从站地址, 功能码, 寄存器地址) 寻址。
  两者都落到同一套点位与同一条写管线，区别只在「怎么找到点位」。
  本层负责把 (dev, tag) 映射成 point_id，再交给 uplink_write.write_point。

关键语义：
  * MQTT 写入的是「点语义值」（原始单位），不经过上行视图 conv。
    视图换算只服务于 Modbus 上位机，避免同一 tag 的 MQTT 值与上位机值混淆。
  * 派生点（from 链）自动继承源点所在的 dev，tag 仍可独立写入，逆推由 uplink_write 完成。
  * 返回值字符串与旧 store 常量一致（not_found / readonly / write_fail），
    便于 down.lua 平滑替换。
]]

local _M = {}

_M.ERR_NOT_FOUND = "not_found"
_M.ERR_READONLY  = "readonly"
_M.ERR_WRITE     = "write_fail"

local EX_ILLEGAL_ADDR = 0x02
local MAX_DEPTH = 16

local by_dev_tag = {}   -- by_dev_tag["1"]["ua"] = "ua"
local ulw = nil
local store = nil

local function warn(...)
    if log and log.warn then log.warn("mqtt_write", ...) end
end

-- MQTT 设备号（报文 d 的 key）：与下行从机地址解耦
--   解析顺序与 data_src.dev_of 保持一致：
--   点位 up_dev_id > 点表 meta.up_dev_id > 兜底 downlink.dev
local function point_dev(p, model)
    local depth = 0
    local dl_dev = nil
    while p and depth < MAX_DEPTH do
        depth = depth + 1
        if p.up_dev_id then return p.up_dev_id end
        if not dl_dev and p.downlink then dl_dev = p.downlink.dev end
        if not p.from then break end
        p = model.by_id[p.from]
    end

    local meta = model and model.meta
    if meta and meta.up_dev_id then return meta.up_dev_id end
    return dl_dev
end

-- ============================================================
-- 初始化：建 (dev, tag) -> point_id 索引
-- ============================================================
function _M.init(model, uplink_write, point_store)
    if type(model) ~= "table" or type(model.points) ~= "table" then
        return false, "model 无效"
    end
    if type(uplink_write) ~= "table" or type(uplink_write.write_point) ~= "function" then
        return false, "uplink_write 无效"
    end
    ulw = uplink_write
    store = point_store
    by_dev_tag = {}

    for i = 1, #model.points do
        local p = model.points[i]
        local dev = point_dev(p, model)
        if dev ~= nil then
            local key = tostring(dev)
            by_dev_tag[key] = by_dev_tag[key] or {}
            by_dev_tag[key][p.id] = p.id
        else
            warn("点位无法确定设备号，MQTT 不可写", "point_id=" .. tostring(p.id))
        end
    end
    return true
end

-- ============================================================
-- 写入
--   返回：true / false, reason
-- ============================================================
function _M.write(dev_id, tag, value)
    if not ulw then return false, _M.ERR_WRITE end

    local key = tostring(dev_id)
    local dev_map = by_dev_tag[key]
    local pid = dev_map and dev_map[tostring(tag)]
    if not pid then
        return false, _M.ERR_NOT_FOUND
    end

    if type(value) ~= "number" or value ~= value then
        return false, _M.ERR_WRITE
    end

    local ok, code = ulw.write_point(pid, value)
    if ok then return true end
    if code == EX_ILLEGAL_ADDR then
        return false, _M.ERR_READONLY
    end
    return false, _M.ERR_WRITE
end

-- 某设备下的全部 tag（call 全量查询用）
function _M.tags(dev_id)
    local list = {}
    local dev_map = by_dev_tag[tostring(dev_id)]
    if dev_map then
        for tag in pairs(dev_map) do list[#list + 1] = tag end
    end
    return list
end

return _M
