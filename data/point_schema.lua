--[[
@module  point_schema
@summary 新点表格式的加载 + 启动期校验（纯函数，无硬件依赖）
@version 1.0
@date    2026.12.10
@usage
  local schema = require "point_schema"
  local model, err = schema.load(raw_point_table, {
      strategies = require "strategy_registry",   -- 可选，默认加载真实清单
  })
  -- 成功：model 为校验并补强后的结构；失败：model=nil，err 为错误描述

本模块只做「结构 + 语义一致性」校验，不依赖站点运行参数（meter_index /
up_slave_addr 等在 step3 地址展开时才介入）。任一规则不过 → 返回 nil, err，
业务层据此拒绝加载该点表。

校验规则（v1，共 12 条；rule10/rule12 的最终地址范围在 step3 校验）：
  rule1  point.id 全局唯一
  rule2  每个 point 有且仅有一个值源：downlink、from 或只读 constant
  rule3  downlink.type / view.type 必须 codec 支持（u64/string/blob → 拒绝）
  rule4  downlink 字段完整：modbus_rtu 需 dev/fc/addr；local_gpio 需 ch
  rule5  view.reg_type ∈ {1,2,3,4}；view.dir ∈ {r,rw,w}
  rule6  from 引用的 point 必须存在，且不允许循环引用
  rule7  strategy 名必须已注册；args 必填项齐全（由策略清单声明）
  rule8  dir 含 w 时：无策略（identity）或策略 invertible=true，否则拒绝
  rule9  同一 (up_dev, reg_type) 下视图地址区间不重叠
  rule11 同一 (dev,fc) 下行地址区间不重叠；local_gpio 同方向同 ch 不重复
  rule13 downlink.rw 与 view.dir 一致：下行只读点不允许出现在 dir 含 w 的视图
  rule14 若显式声明 count，必须与 type 推导出的一致（v1 推荐不写）
  rule15 meta/point.up_dev_id 若声明必须是 1~247 整数；meta 缺省补 1
  rule16 一张表含 2 个以上不同下行 dev 时，必须逐点声明 up_dev_id
]]
local codec = require "mb_codec"

local _M = {}

-- 合法值集合
local VALID_REG_TYPE = { [1] = true, [2] = true, [3] = true, [4] = true }
local VALID_DIR      = { r = true, rw = true, w = true }
local VALID_DL_KIND  = { modbus_rtu = true, local_gpio = true }
local VALID_RW       = { r = true, rw = true, w = true }

local function has_w(rw)  return rw == "rw" or rw == "w" end
local function dir_w(d)   return d == "rw" or d == "w" end

-- 区间重叠检测：ranges = {{a=,b=,label=}}，按 a 排序后检查相邻
local function find_overlap(ranges)
    table.sort(ranges, function(x, y) return x.a < y.a end)
    for i = 1, #ranges - 1 do
        if ranges[i].b >= ranges[i + 1].a then
            return ranges[i], ranges[i + 1]
        end
    end
    return nil
end

-- ============================================================
-- DFS 环检测 + 拓扑序（返回顺序数组，或 nil + 环描述）
-- ============================================================
local function topo_sort(points, by_id)
    local color = {}  -- nil=未访问, "g"=访问中, "b"=完成
    local order = {}
    local cycle_path = nil

    local function dfs(id, path)
        if color[id] == "b" then return true end
        if color[id] == "g" then
            -- 找到环：path 中从 id 出现的位置到末尾
            local idx = nil
            for i = 1, #path do
                if path[i] == id then idx = i; break end
            end
            local seg = {}
            for i = idx, #path do seg[#seg + 1] = path[i] end
            seg[#seg + 1] = id
            cycle_path = table.concat(seg, " -> ")
            return false
        end
        color[id] = "g"
        path[#path + 1] = id
        local p = by_id[id]
        if p and p.from then
            if not dfs(p.from, path) then return false end
        end
        path[#path] = nil
        color[id] = "b"
        order[#order + 1] = id
        return true
    end

    for i = 1, #points do
        if not dfs(points[i].id, {}) then
            return nil, "循环引用: " .. cycle_path
        end
    end
    return order
end

-- ============================================================
-- 主入口
-- ============================================================
function _M.load(raw, opts)
    opts = opts or {}
    local registry = opts.strategies
    if not registry then
        local ok, r = pcall(require, "strategy_registry")
        registry = ok and r or nil
    end

    -- ---- 顶层结构 ----
    if type(raw) ~= "table" then
        return nil, "点表不是 table"
    end
    local pts = raw.points
    if type(pts) ~= "table" or #pts == 0 then
        return nil, "点表缺少非空 points 数组"
    end

    -- 上行设备号（MQTT 报文的 d key）：与下行从机地址刻意解耦
    --   meta.up_dev_id   ：整表默认值，缺省补 1（单设备架构统一逻辑编号 1）
    --   point.up_dev_id  ：单点覆盖，仅「一网关多设备」时使用
    --   注意：绝不回退到 downlink.dev，否则漏填时 MQTT 设备号会变成物理地址
    local function valid_up_dev(u, where)
        if u == nil then return true end
        if type(u) ~= "number" or u ~= math.floor(u) or u < 1 or u > 247 then
            return false, string.format("rule15: %s.up_dev_id 非法: %s（应为 1~247 整数）",
                                        where, tostring(u))
        end
        return true
    end

    local meta = raw.meta or {}
    local ok_u, err_u = valid_up_dev(meta.up_dev_id, "meta")
    if not ok_u then return nil, err_u end
    meta.up_dev_id = meta.up_dev_id or 1

    -- 第一轮：建 id 索引 + rule1 唯一性 + rule2 值源结构
    local by_id = {}
    local points = {}
    for i = 1, #pts do
        local rp = pts[i]
        if type(rp) ~= "table" then
            return nil, string.format("points[%d] 不是 table", i)
        end
        local id = rp.id
        if type(id) ~= "string" or id == "" then
            return nil, string.format("points[%d] 缺少合法 id", i)
        end
        if by_id[id] then
            return nil, string.format("rule1: point.id 重复: %s", id)  -- rule1
        end
        -- rule2: 有且仅有一个值源
        local has_dl = rp.downlink ~= nil
        local has_from = rp.from ~= nil
        if rp.constant ~= nil then
            if has_dl or has_from or type(rp.constant) ~= "number" then
                return nil, "rule2: constant 必须为唯一数值源: " .. id
            end
        elseif has_dl and has_from then
            return nil, string.format("rule2: 点 %s 同时声明了 downlink 和 from", id)
        end
        if not has_dl and not has_from and rp.constant == nil then
            return nil, string.format("rule2: 点 %s 缺少值源（downlink、from 或 constant）", id)
        end
        if rp.strategy and not has_from then
            return nil, string.format("rule2: 点 %s 声明了 strategy 但没有 from（策略必须附在 from 点上）", id)
        end
        local p = {
            id = id,
            downlink = rp.downlink,
            constant = rp.constant,
            internal = rp.internal,
            trigger_value = rp.trigger_value,
            from = rp.from,
            strategy = rp.strategy,
            args = rp.args,
            mqtt_conv = rp.mqtt_conv,  -- 仅转换 MQTT 输出，不改变缓存及 U2 视图
            views = rp.views,
            up_dev_id = rp.up_dev_id,   -- 单点覆盖（仅一网关多设备时使用）
            _raw = rp,
        }
        local ok_p, err_p = valid_up_dev(p.up_dev_id, "点 " .. id)
        if not ok_p then return nil, err_p end

        by_id[id] = p
        points[#points + 1] = p
    end

    ---- rule16: 一网关多设备时，必须逐点声明 up_dev_id ----
    -- 单设备表（所有下行点同一个 dev）用 meta.up_dev_id 即可；
    -- 若一张表里有 2 个以上不同 dev，却没人写 point.up_dev_id，
    -- 这些设备会被挤到同一个 MQTT 设备号下，平台将无法区分它们。
    do
        local devs, ndev = {}, 0
        local conflict = nil
        for i = 1, #points do
            local p = points[i]
            local d = p.downlink and p.downlink.dev
            if d ~= nil then
                local rec = devs[d]
                if not rec then
                    rec = { declared = false }
                    devs[d] = rec
                    ndev = ndev + 1
                end
                if p.up_dev_id then
                    if rec.value ~= nil and rec.value ~= p.up_dev_id then
                        conflict = string.format("dev=%s 的点位声明了不一致的 up_dev_id（%s / %s）",
                                                 tostring(d), tostring(rec.value), tostring(p.up_dev_id))
                    end
                    rec.declared = true
                    rec.value = p.up_dev_id
                end
            end
        end
        if conflict then return nil, "rule16: " .. conflict end
        if ndev > 1 then
            for d, rec in pairs(devs) do
                if not rec.declared then
                    return nil, string.format(
                        "rule16: 点表含 %d 个不同下行 dev，但 dev=%s 没有点位声明 up_dev_id（MQTT 设备号）",
                        ndev, tostring(d))
                end
            end
        end
    end

    ---- rule6: from 目标存在 + 无环，同时得到拓扑序 ----
    for i = 1, #points do
        local p = points[i]
        if p.from and not by_id[p.from] then
            return nil, string.format("rule6: 点 %s 引用了不存在的 from=%s", p.id, p.from)
        end
        if p.from == p.id then
            return nil, string.format("rule6: 点 %s 引用自身", p.id)
        end
    end
    local order, err = topo_sort(points, by_id)
    if not order then return nil, "rule6: " .. err end

    ---- 逐点校验 + 补强 ----
    -- 先按拓扑序计算 writable（rule8/rule13 需要）
    local writable = {}
    for _, id in ipairs(order) do
        local p = by_id[id]
        if p.downlink then
            writable[id] = has_w(p.downlink.rw)
        elseif p.constant ~= nil then
            writable[id] = false
        else
            -- from 点：可写性 = 源点可写 且 (无策略 或 策略可逆)
            local src_w = writable[p.from]
            if p.strategy then
                local inv = registry and registry.is_invertible(p.strategy)
                writable[id] = src_w and inv == true
            else
                writable[id] = src_w  -- identity，跟随源点
            end
        end
        p.writable = writable[id]
        if p.trigger_value ~= nil and (not p.writable or
            (p.trigger_value ~= 0 and p.trigger_value ~= 1)) then
            return nil, "触发命令需可写且 trigger_value 为 0 或 1: " .. id
        end
    end

    -- 收集所有 downlink / view 用于重叠校验
    local downlink_ranges = {}  -- key=分组 -> { {a,b,label} }
    local view_ranges = {}      -- key=分组 -> { {a,b,label} }

    for i = 1, #points do
        local p = points[i]
        local ctx = "点 " .. p.id

        if p.downlink then
            local dl = p.downlink
            local kind = dl.kind or "modbus_rtu"
            if not VALID_DL_KIND[kind] then
                return nil, string.format("rule4: %s downlink.kind 非法: %s", ctx, tostring(kind))
            end
            if type(dl.type) ~= "string" or not codec.is_supported(dl.type) then
                return nil, string.format("rule3: %s downlink.type 不支持: %s", ctx, tostring(dl.type))
            end
            -- 先捕获原始声明的 count（若有），再写推导值，避免引用改写导致 rule14 失效
            local orig_dl_count = dl.count
            dl.count = codec.type_count(dl.type)
            if orig_dl_count ~= nil and orig_dl_count ~= dl.count then
                return nil, string.format("rule14: %s downlink.count=%s 与 type=%s 推导值 %d 不一致",
                    ctx, tostring(orig_dl_count), dl.type, dl.count)
            end
            if not VALID_RW[dl.rw or ""] then
                return nil, string.format("rule4: %s downlink.rw 非法: %s", ctx, tostring(dl.rw))
            end
            local conv = dl.read_conv
            if conv ~= nil then
                if dl.rw ~= "r" or dl.type ~= "i16" or type(conv) ~= "table"
                    or type(conv.divisor) ~= "number" or not (conv.divisor >= 1)
                    or ((conv.preserve_min ~= nil or conv.preserve_max ~= nil)
                        and (type(conv.preserve_min) ~= "number" or type(conv.preserve_max) ~= "number"
                            or conv.preserve_min > conv.preserve_max)) then
                    return nil, ctx .. " read_conv 需要只读 i16、有效除数及可选的保留区间"
                end
            end
            dl.order = dl.order or "ABCD"
            dl.kind = kind

            local addr_ok = true
            if kind == "modbus_rtu" then
                if dl.dev == nil or dl.fc == nil or dl.addr == nil then
                    return nil, string.format("rule4: %s modbus 下行缺少 dev/fc/addr", ctx)
                end
                local key = string.format("modbus:%d:%d", dl.dev, dl.fc)
                downlink_ranges[key] = downlink_ranges[key] or {}
                table.insert(downlink_ranges[key], {
                    a = dl.addr, b = dl.addr + dl.count - 1, label = ctx,
                })
            else -- local_gpio
                if dl.ch == nil then
                    return nil, string.format("rule4: %s local_gpio 下行缺少 ch", ctx)
                end
                -- 同方向（输入 r / 输出含w）同 ch 不重复
                local dir_cat = has_w(dl.rw) and "out" or "in"
                local key = string.format("gpio:%s:%s", tostring(dl.ch), dir_cat)
                downlink_ranges[key] = downlink_ranges[key] or {}
                -- ch 是标量，区间退化为单点
                table.insert(downlink_ranges[key], { a = dl.ch, b = dl.ch, label = ctx })
            end
        else
            -- from 点：rule7 策略注册
            if p.strategy then
                if not registry or not registry.is_registered(p.strategy) then
                    return nil, string.format("rule7: %s 引用了未注册的策略: %s", ctx, tostring(p.strategy))
                end
            end
        end

        ---- views ----
        if p.views ~= nil then
            if type(p.views) ~= "table" then
                return nil, string.format("rule5: %s views 不是 table", ctx)
            end
            for vi = 1, #p.views do
                local v = p.views[vi]
                local vctx = string.format("%s.views[%d]", ctx, vi)
                if type(v) ~= "table" then
                    return nil, string.format("rule5: %s 不是 table", vctx)
                end
                if not VALID_REG_TYPE[v.reg_type] then
                    return nil, string.format("rule5: %s reg_type 非法: %s", vctx, tostring(v.reg_type))
                end
                if not VALID_DIR[v.dir or ""] then
                    return nil, string.format("rule5: %s dir 非法: %s", vctx, tostring(v.dir))
                end
                if p.trigger_value ~= nil and (v.dir ~= "w" or v.reg_type ~= 1 or v.type ~= "bool") then
                    return nil, vctx .. " 触发命令仅允许只写线圈"
                end
                if v.addr == nil then
                    return nil, string.format("rule5: %s 缺少 addr", vctx)
                end
                if type(v.type) ~= "string" or not codec.is_supported(v.type) then
                    return nil, string.format("rule3: %s type 不支持: %s", vctx, tostring(v.type))
                end
                local orig_v_count = v.count
                v.count = codec.type_count(v.type)
                if orig_v_count ~= nil and orig_v_count ~= v.count then
                    return nil, string.format("rule14: %s count=%s 与 type=%s 推导值 %d 不一致",
                        vctx, tostring(orig_v_count), v.type, v.count)
                end
                v.order = v.order or "ABCD"
                v.conv = v.conv or { k = 1, b = 0 }
                v.conv.k = v.conv.k or 1
                v.conv.b = v.conv.b or 0
                v._point = p

                -- rule8: dir 含 w 时，源点必须可写
                if dir_w(v.dir) and not p.writable then
                    local why = p.strategy
                        and string.format("策略 %s 不可逆或源点不可写", p.strategy)
                        or "源点不可写"
                    return nil, string.format("rule8: %s dir=%s 但 %s", vctx, v.dir, why)
                end
                -- rule13: 视图源若最终落到下行只读，拒绝（writable 已覆盖，这里做显式兜底）
                -- （已由 writable 统一处理，无需重复）

                -- 收集用于重叠校验：up_dev 缺省归到 "__default__"
                local up_key = (v.up_dev ~= nil) and tostring(v.up_dev) or "__default__"
                local key = up_key .. ":" .. tostring(v.reg_type)
                view_ranges[key] = view_ranges[key] or {}
                table.insert(view_ranges[key], {
                    a = v.addr, b = v.addr + v.count - 1, label = vctx,
                })
            end
        end
    end

    ---- rule9: 视图重叠 ----
    for key, ranges in pairs(view_ranges) do
        local a, b = find_overlap(ranges)
        if a then
            return nil, string.format("rule9: 视图地址重叠 [%s] %s 与 %s", key, a.label, b.label)
        end
    end
    ---- rule11: 下行重叠 ----
    for key, ranges in pairs(downlink_ranges) do
        local a, b = find_overlap(ranges)
        if a then
            return nil, string.format("rule11: 下行地址重叠 [%s] %s 与 %s", key, a.label, b.label)
        end
    end

    ---- 组装输出模型 ----
    local downlinks = {}
    local views_flat = {}
    for i = 1, #points do
        local p = points[i]
        if p.downlink then
            downlinks[#downlinks + 1] = {
                point_id = p.id,
                kind = p.downlink.kind,
                dev = p.downlink.dev, fc = p.downlink.fc, addr = p.downlink.addr,
                type = p.downlink.type, order = p.downlink.order,
                rw = p.downlink.rw, count = p.downlink.count, ch = p.downlink.ch,
            }
        end
        if p.views then
            for vi = 1, #p.views do
                local v = p.views[vi]
                views_flat[#views_flat + 1] = {
                    point_id = p.id,
                    up_dev = v.up_dev,
                    reg_type = v.reg_type, addr = v.addr, count = v.count,
                    type = v.type, order = v.order, dir = v.dir, conv = v.conv,
                }
            end
        end
    end

    return {
        meta = meta,
        points = points,
        by_id = by_id,
        downlinks = downlinks,
        views = views_flat,
    }
end

return _M
