--[[
@module  collector
@summary 采集调度：把下行绑定分组成轮询块，并把应答拆回各点位
@version 1.0
@date    2026.12.11
@usage
  local collector = require "collector"
  collector.init(model, point_store, { max_regs = 125, max_bits = 2000 })

  -- 轮询（modbus_rtu）
  for _, blk in ipairs(collector.blocks()) do
      local words, errcode = <主站发请求并解析>   -- 由 master.lua 提供
      collector.on_response(blk, words, errcode)
  end

  -- 本地 IO（local_gpio，EHV）
  for _, blk in ipairs(collector.local_blocks()) do
      local words, errcode = local_io.read(blk.points[1].pid)  -- 由 board 层提供
      collector.on_response(blk, words, errcode)
  end

分组规则与旧 master.lua 保持一致：
  * 只轮询有 downlink 且 rw ~= "w" 的点（只写点不参与采集）
  * 按 (dev, fc) 分组，地址连续才合并，单块不能超过 max_regs / max_bits
  * 只读/读写点都参与轮询（rw="rw" 也要采回当前值）
]]
local _M = {}

local blocks_cache = nil
local local_blocks_cache = nil
local store_ref = nil

local function warn(...)
    if log and log.warn then log.warn("collector", ...) end
end

local function is_bit_fc(fc)
    return fc == 1 or fc == 2 or fc == 5 or fc == 15
end

-- ============================================================
-- 初始化：构建轮询块
-- ============================================================
function _M.init(model, point_store, opts)
    if type(model) ~= "table" or type(model.downlinks) ~= "table" then
        return false, "model 无效"
    end
    store_ref = point_store
    opts = opts or {}
    local max_regs = opts.max_regs or 125
    local max_bits = opts.max_bits or 2000

    local modbus, localio = {}, {}
    for _, d in ipairs(model.downlinks) do
        if d.rw ~= "w" then
            if d.kind == "local_gpio" then
                localio[#localio + 1] = d
            else
                modbus[#modbus + 1] = d
            end
        end
    end

    -- ---- modbus：按 (dev, fc, addr) 排序后合并连续地址 ----
    table.sort(modbus, function(a, b)
        if a.dev ~= b.dev then return a.dev < b.dev end
        if a.fc ~= b.fc then return a.fc < b.fc end
        return a.addr < b.addr
    end)

    -- 显式指定的读块可跨过未映射的寄存器，仅将需要的字写入缓存。
    local ranges = model.meta and model.meta.poll_ranges
    local list, cur = {}, nil
    for _, r in ipairs(ranges or {}) do
        local limit = is_bit_fc(r.fc) and max_bits or max_regs
        if type(r.start) ~= "number" or type(r.qty) ~= "number" or r.start < 0
            or r.qty < 1 or r.qty > limit or r.start + r.qty > 65536
            or r.start % 1 ~= 0 or r.qty % 1 ~= 0 then
            return false, "轮询块范围非法"
        end
        list[#list + 1] = { dev = r.dev, fc = r.fc, start = r.start, qty = r.qty, points = {} }
    end
    for _, d in ipairs(modbus) do
        local limit = is_bit_fc(d.fc) and max_bits or max_regs
        if ranges then
            cur = nil
            for _, r in ipairs(list) do
                if r.dev == d.dev and r.fc == d.fc and d.addr >= r.start
                    and d.addr + d.count <= r.start + r.qty then
                    if cur then return false, "重复覆盖轮询点: " .. d.point_id end
                    cur = r
                end
            end
            if not cur then return false, "轮询块未覆盖: " .. d.point_id end
        elseif not cur
            or (model.meta and model.meta.separate_reads) -- 保留逐点请求边界
            or cur.dev ~= d.dev
            or cur.fc ~= d.fc
            or d.addr ~= cur.start + cur.qty
            or cur.qty + d.count > limit
        then
            cur = { dev = d.dev, fc = d.fc, start = d.addr, qty = 0, points = {} }
            list[#list + 1] = cur
        end
        cur.points[#cur.points + 1] = {
            pid = d.point_id, offset = d.addr - cur.start, count = d.count,
        }
        if not ranges then cur.qty = cur.qty + d.count end
    end
    for _, r in ipairs(list) do
        if #r.points == 0 then return false, "空轮询块" end
    end
    blocks_cache = list

    -- ---- 本地 IO：每个点一块（离散点，无需合并）----
    local llist = {}
    for _, d in ipairs(localio) do
        llist[#llist + 1] = {
            dev = d.dev, fc = d.fc, kind = "local_gpio",
            start = d.ch or 0, qty = d.count,
            points = { { pid = d.point_id, offset = 0, count = d.count } },
        }
    end
    local_blocks_cache = llist

    return true
end

function _M.blocks()
    return blocks_cache or {}
end

function _M.local_blocks()
    return local_blocks_cache or {}
end

-- ============================================================
-- 应答分发：把一段连续字拆回各点位缓存
--   words   : 1..qty 的字数组（失败时为 nil）
--   errcode : 0 表示成功，非 0 透传给每个点位
-- ============================================================
function _M.on_response(blk, words, errcode)
    if not store_ref then return false, "未初始化" end
    errcode = errcode or 0

    if errcode ~= 0 or type(words) ~= "table" then
        for _, it in ipairs(blk.points) do
            local filler = {}
            for i = 1, it.count do filler[i] = 0xFFFF end
            store_ref.write_down(it.pid, filler, errcode ~= 0 and errcode or 0x0B)
        end
        return false
    end

    for _, it in ipairs(blk.points) do
        local slice = {}
        local ok = true
        for i = 1, it.count do
            local w = words[it.offset + i]
            if w == nil then ok = false; break end
            slice[i] = w
        end
        if not ok then
            warn("应答字数不足", "pid=" .. tostring(it.pid),
                 "offset=" .. tostring(it.offset), "count=" .. tostring(it.count))
            local filler = {}
            for i = 1, it.count do filler[i] = 0xFFFF end
            store_ref.write_down(it.pid, filler, 0x04)
        else
            store_ref.write_down(it.pid, slice, 0)
        end
    end
    return true
end

return _M
