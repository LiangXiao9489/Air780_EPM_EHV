--[[
@module  uplink_write
@summary 上行写管线：上位机写入 / MQTT 写入 -> 逆变换 -> 下行写穿透 -> 回填缓存
@version 1.0
@date    2026.12.11
@usage
  local uplink_write = require "uplink_write"
  uplink_write.init(idx, point_store, {
      strategies = { pos_neg = {...}, ... },   -- 需要 backward 的实现
      writer     = function(point, words) ... end,  -- 下行总线写入（step8 注入）
  })
  local ok, code = uplink_write.write(up_dev, reg_type, addr, words)
  -- MQTT 通道（按点位 tag 写，value 为点语义值，不经视图换算）
  local ok2, code2 = uplink_write.write_point(point_id, value)

写入流程（读的逆过程）：
  1. idx.resolve(..., "w")：必须整段覆盖一个视图，否则 0x02
  2. codec.decode(view.type, words) -> 上位机语义值（非法数据 -> 0x03）
  3. 逆视图换算：v = (v - conv.b) / conv.k（k=0 -> 0x04）
  4. 沿 from 链逆推：identity 直接传，策略需 backward（缺失 -> 0x04）
  5. 到达有 downlink 的目标点：codec.encode(downlink.type, v)（溢出 -> 0x03）
  6. writer(point, words) 写总线（失败透传其异常码）
  7. 成功后 point_store.write_down(target, words, 0) 回填缓存

整帧原子性：
  * resolve 保证一次写只落在一个视图上，跨视图 -> 0x02；
  * 任一预校验失败（类型/换算/范围）都不会调用 writer，缓存不变。
]]
local codec = require "mb_codec"

local _M = {}

-- Modbus 异常码
_M.EX_ILLEGAL_ADDR   = 0x02
_M.EX_ILLEGAL_VALUE  = 0x03
_M.EX_DEVICE_FAILURE = 0x04
_M.EX_TARGET_NO_RESP = 0x0B

local MAX_DEPTH = 16

local idx_ref = nil
local store_ref = nil
local strategies = {}
local writer = nil

local function warn(...)
    if log and log.warn then log.warn("uplink_write", ...) end
end

-- ============================================================
-- 初始化
-- ============================================================
function _M.init(idx, point_store, opts)
    opts = opts or {}
    if type(idx) ~= "table" or type(idx.resolve) ~= "function" then
        return false, "addr_index 无效"
    end
    if type(point_store) ~= "table" or type(point_store.get_point) ~= "function" then
        return false, "point_store 无效"
    end
    idx_ref = idx
    store_ref = point_store
    strategies = opts.strategies or {}
    writer = opts.writer
    return true
end

-- 运行期注册下行 writer（硬件初始化晚于数据层，需要二次绑定）
function _M.set_writer(fn)
    writer = fn
    return true
end

-- ============================================================
-- 逆推：从派生点语义值得到「有 downlink 的目标点 + 目标点语义值」
--   返回 target_pid, target_value / nil, 异常码
-- ============================================================
local function resolve_target(pid, value)
    local depth = 0
    while depth < MAX_DEPTH do
        depth = depth + 1
        local p = store_ref.get_point(pid)
        if not p then
            warn("逆推点位缺失", "point_id=" .. tostring(pid))
            return nil, nil, _M.EX_DEVICE_FAILURE
        end
        if p.downlink then
            return pid, value, 0
        end
        if not p.from then
            warn("逆推点既无 downlink 也无 from", "point_id=" .. tostring(pid))
            return nil, nil, _M.EX_DEVICE_FAILURE
        end
        if p.strategy then
            local impl = strategies[p.strategy]
            if not impl or not impl.backward then
                warn("策略不可逆或未注入 backward", "point_id=" .. tostring(p.id),
                     "strategy=" .. tostring(p.strategy))
                return nil, nil, _M.EX_DEVICE_FAILURE
            end
            local ok, res = pcall(impl.backward, value, p.args, { get = store_ref.get })
            if not ok or res == nil then
                warn("策略逆算失败", "point_id=" .. tostring(p.id), tostring(res))
                return nil, nil, _M.EX_ILLEGAL_VALUE
            end
            value = res
        end
        pid = p.from
    end
    warn("逆推链过深（疑似环）", "point_id=" .. tostring(pid))
    return nil, nil, _M.EX_DEVICE_FAILURE
end

-- ============================================================
-- 预校验：点位语义值 -> 下行目标点 + 下行字（不写总线、不碰缓存）
--   返回 target_point, out_words / nil, 异常码
-- ============================================================
local function prepare_semantic(pid, value)
    local point = store_ref.get_point(pid)
    if point and point.constant ~= nil then return nil, nil, _M.EX_ILLEGAL_ADDR end
    -- 脉冲命令先判断触发，再换成目标值。停机触发值为 1，下行值为 0。
    if point and point.trigger_value ~= nil then
        if value == 0 then return point, nil, 0 end
        if value ~= 1 then return nil, nil, _M.EX_ILLEGAL_VALUE end
        value = point.trigger_value
    end
    -- 逆推到目标采集点
    local target_pid, target_val, terr = resolve_target(pid, value)
    if not target_pid then
        return nil, nil, terr or _M.EX_DEVICE_FAILURE
    end

    local tp = store_ref.get_point(target_pid)
    if tp.downlink.rw == "r" then
        warn("目标点只读", "point_id=" .. tostring(target_pid))
        return nil, nil, _M.EX_ILLEGAL_ADDR
    end

    -- 按下行类型编码
    local out_words, overflow = codec.encode(tp.downlink.type, target_val, {
        order = tp.downlink.order,
        round = "round",
    })
    if not out_words then
        warn("下行编码失败", "point_id=" .. tostring(target_pid), "type=" .. tostring(tp.downlink.type))
        return nil, nil, _M.EX_DEVICE_FAILURE
    end
    if overflow then
        warn("写入值越界", "point_id=" .. tostring(target_pid), "type=" .. tostring(tp.downlink.type))
        return nil, nil, _M.EX_ILLEGAL_VALUE
    end
    return tp, out_words, 0
end

-- ============================================================
-- 提交：写总线 + 回填缓存
-- ============================================================
local function commit(tp, out_words)
    if not out_words then return true end -- 命令清零，仅应答
    if not writer then
        warn("未注册下行 writer")
        return nil, _M.EX_DEVICE_FAILURE
    end
    local ok, werr = writer(tp, out_words)
    if not ok then
        local code = _M.EX_DEVICE_FAILURE
        if type(werr) == "number" then code = werr end
        return nil, code
    end

    -- 回填缓存（与采集路径同一入口，保证 raw/value/ts 一致）
    local sok, serr = store_ref.write_down(tp.id, out_words, 0)
    if not sok then
        warn("写入成功但缓存回填失败", "point_id=" .. tostring(tp.id), tostring(serr))
    end
    return true
end

-- ============================================================
-- 点位级写入（MQTT 通道用）：value 为「点语义值」，不经过视图换算
--   返回：true / nil, 异常码
-- ============================================================
local function do_write_semantic(pid, value)
    local tp, out_words, perr = prepare_semantic(pid, value)
    if not tp then
        return nil, perr
    end
    return commit(tp, out_words)
end

-- ============================================================
-- 点位级写入入口：MQTT set 用，value 为点语义值（原始单位）
-- ============================================================
function _M.write_point(pid, value)
    if not store_ref then return nil, _M.EX_DEVICE_FAILURE end
    if type(value) ~= "number" or value ~= value then
        return nil, _M.EX_ILLEGAL_VALUE
    end
    return do_write_semantic(pid, value)
end

-- ============================================================
-- 写入口（Modbus 从站用）
--   words: 上位机写入的字数组（FC05/06 单个，FC0F/10 多个）
--   返回：true / nil, 异常码
-- ============================================================
function _M.write(up_dev, reg_type, addr, words)
    if not idx_ref or not store_ref then
        return nil, _M.EX_DEVICE_FAILURE
    end
    if type(words) ~= "table" or #words == 0 then
        return nil, _M.EX_ILLEGAL_VALUE
    end

    -- 1. 按视图切段：一条请求允许跨多个视图，但每段必须完整覆盖一个视图
    local segments = {}
    local i, qty = 1, #words
    while i <= qty do
        local entry = idx_ref.lookup(up_dev, reg_type, addr + i - 1)
        if not entry then
            warn("写入地址未映射", "up_dev=" .. tostring(up_dev), "reg_type=" .. tostring(reg_type),
                 "addr=" .. tostring(addr + i - 1))
            return nil, _M.EX_ILLEGAL_ADDR
        end
        local view = entry.view
        if not string.find(view.dir, "w") then
            warn("写入命中只读视图", "point_id=" .. tostring(entry.point_id))
            return nil, _M.EX_ILLEGAL_ADDR
        end
        local first = entry.member_index
        if first ~= 0 then
            warn("多寄存器视图未整段写入", "point_id=" .. tostring(entry.point_id),
                 "起始字=" .. tostring(first))
            return nil, _M.EX_ILLEGAL_ADDR
        end

        local seg = { view = view, pid = entry.point_id, words = {} }
        while i <= qty do
            local e = idx_ref.lookup(up_dev, reg_type, addr + i - 1)
            if not e or e.view ~= view then break end
            if e.member_index ~= #seg.words then
                warn("多寄存器视图写入不连续", "point_id=" .. tostring(entry.point_id))
                return nil, _M.EX_ILLEGAL_ADDR
            end
            seg.words[#seg.words + 1] = words[i]
            i = i + 1
        end
        if #seg.words ~= (view.count or 1) then
            warn("多寄存器视图未整段写入", "point_id=" .. tostring(entry.point_id),
                 "写入字数=" .. tostring(#seg.words) .. " 需要=" .. tostring(view.count))
            return nil, _M.EX_ILLEGAL_ADDR
        end
        segments[#segments + 1] = seg
    end

    -- 2. 预校验全部段（解码 + 逆换算 + 下行编码），任意一段非法则整帧不写
    local plans, triggered = {}, {}
    for _, seg in ipairs(segments) do
        local view = seg.view
        local v_up
        if view.type == "bool" then
            -- 线圈 FC05 的 ON=0xFF00 / OFF=0x0000，统一归一成 0/1
            v_up = (seg.words[1] ~= 0) and 1 or 0
        else
            v_up = codec.decode(view.type, seg.words, { order = view.order })
            if v_up == nil then
                warn("写入值解码失败", "point_id=" .. tostring(seg.pid), "type=" .. tostring(view.type))
                return nil, _M.EX_ILLEGAL_VALUE
            end
        end

        local conv = view.conv
        local k = (conv and conv.k) or 1
        local b = (conv and conv.b) or 0
        if k == 0 then
            warn("视图换算 k=0 不可逆", "point_id=" .. tostring(seg.pid))
            return nil, _M.EX_DEVICE_FAILURE
        end
        local v_sem = (v_up - b) / k

        local tp, out_words, perr = prepare_semantic(seg.pid, v_sem)
        if not tp then
            return nil, perr
        end
        if out_words and store_ref.get_point(seg.pid).trigger_value ~= nil then
            -- 同一帧不能同时对同一个寄存器下发启、停命令。
            if triggered[tp.id] then return nil, _M.EX_ILLEGAL_VALUE end
            triggered[tp.id] = true
        end
        plans[#plans + 1] = { tp = tp, words = out_words }
    end

    -- 3. 依次提交
    for _, plan in ipairs(plans) do
        local ok, code = commit(plan.tp, plan.words)
        if not ok then
            return nil, code
        end
    end
    return true
end

return _M
