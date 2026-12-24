--[[
@module  uplink_read
@summary 上行读管线：把 (从站地址, 功能码, 地址, 数量) 变成 Modbus 应答字数组
@version 1.0
@date    2026.12.11
@usage
  local uplink_read = require "uplink_read"
  uplink_read.init(idx, point_store)          -- idx=addr_index.build 的产物
  local words, code = uplink_read.read(up_dev, reg_type, addr, qty)
  -- words: 1..qty 的字数组；失败时 nil + Modbus 异常码

每个地址的求值分两条路径：
  1) 原值透传（有 raw、view 与 downlink 类型/字节序一致、conv 为恒等）
       word = raw[member_index+1]            -- 逐字节一致，无浮点往返
  2) 投影转换（其余情况，含所有派生点）
       v = point_store.get(pid)              -- 策略已在点位层算完
       v = v * conv.k + conv.b               -- 视图级线性换算
       words = codec.encode(view.type, v)    -- 视图级类型编码
       word = words[member_index+1]

Modbus 异常码四档（对现有 0x08 的修正）：
  0x02 非法数据地址：未映射 / 跨视图 / 只写视图被读
  0x06 从站忙      ：点位从未采集过（上电后第一轮轮询未完成）
  0x0B 目标无响应  ：已轮询但失败（超时 / CRC / 从机异常 / 未知错误）
  0x04 从站故障    ：网关侧数据或配置问题（策略未实现、点位缺失、下游地址/值非法）

帧级行为：一次读跨越多个地址时，任一地址失败 → 整帧异常（Modbus 读是原子的）。
]]
local codec = require "mb_codec"

local _M = {}

-- Modbus 异常码
_M.EX_ILLEGAL_ADDR     = 0x02
_M.EX_ILLEGAL_VALUE    = 0x03
_M.EX_DEVICE_FAILURE   = 0x04
_M.EX_SLAVE_BUSY       = 0x06
_M.EX_TARGET_NO_RESP   = 0x0B

-- point_store 内部错误码
local P_ERR_NOT_FOUND = 0x02
local P_ERR_NO_STRAT  = 0x04
local P_ERR_UNINIT    = 0x08

local idx_ref = nil
local store_ref = nil

local function warn(...)
    if log and log.warn then log.warn("uplink_read", ...) end
end

-- ============================================================
-- 初始化
-- ============================================================
function _M.init(idx, point_store)
    if type(idx) ~= "table" or type(idx.resolve) ~= "function" then
        return false, "addr_index 无效"
    end
    if type(point_store) ~= "table" or type(point_store.get) ~= "function" then
        return false, "point_store 无效"
    end
    idx_ref = idx
    store_ref = point_store
    return true
end

-- ============================================================
-- point_store 错误码 -> Modbus 异常码（四档）
-- ============================================================
local function map_err(errcode, ts)
    if errcode == P_ERR_UNINIT then
        -- 从未采集过 -> 忙；已有时间戳却仍是未初始化 -> 按通信失败
        if (ts or 0) == 0 then return _M.EX_SLAVE_BUSY end
        return _M.EX_TARGET_NO_RESP
    elseif errcode == P_ERR_NO_STRAT or errcode == P_ERR_NOT_FOUND then
        return _M.EX_DEVICE_FAILURE
    elseif errcode == _M.EX_ILLEGAL_ADDR or errcode == _M.EX_ILLEGAL_VALUE then
        -- 下游从机明确回了地址/值非法：属于网关侧数据或点表配置问题
        return _M.EX_DEVICE_FAILURE
    else
        -- 超时 / CRC / 0x0B 等通信类问题
        return _M.EX_TARGET_NO_RESP
    end
end

-- 是否可走原值透传
local function can_passthrough(p, view)
    if not p.downlink or p.downlink.read_conv then return false end
    if view.type ~= p.downlink.type then return false end
    if (view.order or "ABCD") ~= (p.downlink.order or "ABCD") then return false end
    local conv = view.conv
    local k = (conv and conv.k) or 1
    local b = (conv and conv.b) or 0
    return k == 1 and b == 0
end

-- ============================================================
-- 单个地址求值：成功返回 word；失败返回 nil, 异常码
-- ============================================================
local function eval_entry(entry)
    local pid = entry.point_id
    local p = store_ref.get_point(pid)
    if not p then
        warn("点位缺失", "point_id=" .. tostring(pid))
        return nil, _M.EX_DEVICE_FAILURE
    end

    local view = entry.view
    local mi = entry.member_index or 0

    -- ---- 原值透传（仅采集点，且错误码必须为 0）----
    local raw, rerr, rts = store_ref.get_raw(pid)
    if raw ~= nil then
        if rerr ~= 0 then
            return nil, map_err(rerr, rts)
        end
        if can_passthrough(p, view) then
            local w = raw[mi + 1]
            if w == nil then
                warn("原值透传字数不足", "point_id=" .. tostring(pid), "member_index=" .. mi)
                return nil, _M.EX_DEVICE_FAILURE
            end
            return w & 0xFFFF
        end
    end

    -- ---- 投影转换 ----
    local v, verr, vts = store_ref.get(pid)
    if v == nil then
        return nil, map_err(verr, vts)
    end

    local conv = view.conv
    local out = v * ((conv and conv.k) or 1) + ((conv and conv.b) or 0)

    local words = codec.encode(view.type, out, { order = view.order, round = "round" })
    if not words then
        warn("视图编码失败", "point_id=" .. tostring(pid), "type=" .. tostring(view.type))
        return nil, _M.EX_DEVICE_FAILURE
    end
    local w = words[mi + 1]
    if w == nil then
        warn("视图编码字数不足", "point_id=" .. tostring(pid), "member_index=" .. mi)
        return nil, _M.EX_DEVICE_FAILURE
    end
    return w & 0xFFFF
end

-- ============================================================
-- 读入口
--   一次读可以跨多个视图（上位机常一次读一大片连续地址），
--   每个地址独立求值；任一地址未映射/只写/求值失败 -> 整帧异常
--   返回：words 数组 / nil, 异常码
-- ============================================================
function _M.read(up_dev, reg_type, addr, qty)
    if not idx_ref or not store_ref then
        return nil, _M.EX_DEVICE_FAILURE
    end
    qty = qty or 1

    local out = {}
    for i = 0, qty - 1 do
        local a = addr + i
        local entry = idx_ref.lookup(up_dev, reg_type, a)
        if not entry then
            warn("读地址未映射", "up_dev=" .. tostring(up_dev),
                 "reg_type=" .. tostring(reg_type), "addr=" .. a)
            return nil, _M.EX_ILLEGAL_ADDR
        end
        if entry.dir == "w" then
            warn("读命中只写视图", "point_id=" .. tostring(entry.point_id), "addr=" .. a)
            return nil, _M.EX_ILLEGAL_ADDR
        end

        local w, code = eval_entry(entry)
        if w == nil then
            return nil, code
        end
        out[i + 1] = w
    end
    return out
end

return _M
