--[[
@module  addr_index
@summary 上行地址索引：把 point_schema 的 views 展开成 (up_dev, reg_type, addr) -> 视图入口
@version 1.0
@date    2026.12.11
@usage
  local addr_index = require "addr_index"
  local idx, err = addr_index.build(model, {
      meter_index    = 1,    -- 站点身份 /site_cfg.json，1~32
      default_up_dev = 1,    -- 站点身份 up_slave_addr（EPM=1 / EHV=240），1~247
      stride         = 100,  -- 可选，默认 meta.stride 或 100
  })

  -- 单地址查表（slave 收到请求时用）
  local e = idx.lookup(up_dev, reg_type, addr)
  -- e = { point_id, view, member_index, actual_addr, count, type, order, conv, dir }
  -- 未映射 -> nil

  -- 区间解析（一次读/写跨多个地址时用）
  local list, err = idx.resolve(up_dev, reg_type, addr, qty, "r")

地址展开公式（与现有 store.lua 完全一致，行为不变）：
  实际地址 = 区基址 + (meter_index - 1) * stride + view.addr
  zone 由 reg_type 推导： 1=do(线圈) 2=di(离散输入) 3=ao(保持寄存器) 4=ai(输入寄存器)
  meta.up_base 为数字 -> 所有区共用；为按区表 -> 按 zone 取

本模块只做「地址 -> 视图」的映射，不涉及任何值转换；值转换在 step5/6 的管线里。
]]
local _M = {}

-- reg_type -> zone（与 point_table 现有点表的 zone 语义一致）
local ZONE_OF = { [1] = "do", [2] = "di", [3] = "ao", [4] = "ai" }

local MAX_ADDR = 65535

local function is_int(v)
    return type(v) == "number" and v % 1 == 0
end

-- ============================================================
-- 构建索引
-- ============================================================
function _M.build(model, opts)
    opts = opts or {}
    if type(model) ~= "table" or type(model.views) ~= "table" then
        return nil, "addr_index: model 无效或缺少 views"
    end
    local meta = model.meta or {}

    -- ---- 站点运行参数 ----
    local meter_index = opts.meter_index
    if meter_index == nil then meter_index = 1 end
    if not is_int(meter_index) or meter_index < 1 or meter_index > 32 then
        return nil, string.format("rule10: meter_index 非法: %s（应为 1~32 整数）", tostring(meter_index))
    end

    local default_up_dev = opts.default_up_dev
    if default_up_dev == nil then
        default_up_dev = tonumber(meta.up_slave_addr) or 1
    end
    if not is_int(default_up_dev) or default_up_dev < 1 or default_up_dev > 247 then
        return nil, string.format("rule10: default_up_dev 非法: %s（应为 1~247 整数）", tostring(default_up_dev))
    end

    local stride = opts.stride or tonumber(meta.stride) or 100
    if not is_int(stride) or stride < 1 then
        return nil, string.format("addr_index: stride 非法: %s", tostring(stride))
    end

    local up_base = meta.up_base
    local shift = (meter_index - 1) * stride

    -- ---- 展开 ----
    local index = {}   -- index[up_dev][reg_type][addr] = entry
    local dev_set = {} -- 实际用到的上行从站地址集合
    local count_total = 0

    for vi = 1, #model.views do
        local v = model.views[vi]
        local ctx = string.format("视图[%d] point=%s", vi, tostring(v.point_id))

        local reg_type = v.reg_type
        local zone = ZONE_OF[reg_type]
        if not zone then
            return nil, string.format("rule5: %s reg_type 非法: %s", ctx, tostring(reg_type))
        end
        if not is_int(v.addr) or v.addr < 0 then
            return nil, string.format("rule12: %s addr 非法: %s", ctx, tostring(v.addr))
        end
        local vcount = v.count
        if not is_int(vcount) or vcount < 1 then
            return nil, string.format("rule12: %s count 非法: %s", ctx, tostring(vcount))
        end

        -- 区基址
        local base
        if type(up_base) == "table" then
            base = tonumber(up_base[zone])
            if base == nil then
                return nil, string.format(
                    "rule12: %s reg_type=%d(zone=%s) 但 meta.up_base 未配置该区",
                    ctx, reg_type, zone)
            end
        else
            base = tonumber(up_base) or 0
        end

        local up_dev = v.up_dev
        if up_dev == nil then up_dev = default_up_dev end
        if not is_int(up_dev) or up_dev < 1 or up_dev > 247 then
            return nil, string.format("rule10: %s up_dev 非法: %s", ctx, tostring(up_dev))
        end
        dev_set[up_dev] = true

        -- 实际地址 = 区基址 + (meter_index-1)*stride + 台内偏移
        local actual = base + shift + v.addr
        if actual < 0 or actual + vcount - 1 > MAX_ADDR then
            return nil, string.format(
                "rule12: %s 展开地址越界 [%d..%d]（base=%d shift=%d offset=%d count=%d）",
                ctx, actual, actual + vcount - 1, base, shift, v.addr, vcount)
        end

        -- 建立 entry（一个视图占 count 个地址，逐地址登记 member_index）
        index[up_dev] = index[up_dev] or {}
        local rt_map = index[up_dev][reg_type]
        if not rt_map then
            rt_map = {}
            index[up_dev][reg_type] = rt_map
        end
        for i = 0, vcount - 1 do
            local a = actual + i
            if rt_map[a] then
                -- 展开后重叠（step2 按 up_dev 分组建校验，显式 up_dev 与默认值可能在此合并后重叠）
                return nil, string.format(
                    "rule9: 展开后地址重叠 (up_dev=%d reg_type=%d addr=%d) %s 与 %s",
                    up_dev, reg_type, a, ctx, tostring(rt_map[a].point_id))
            end
            rt_map[a] = {
                point_id = v.point_id,
                view = v,
                up_dev = up_dev,
                reg_type = reg_type,
                actual_addr = actual,
                member_index = i,
                count = vcount,
                type = v.type,
                order = v.order,
                conv = v.conv,
                dir = v.dir,
            }
            count_total = count_total + 1
        end
    end

    -- ---- 查询接口 ----
    local up_devs = {}
    for d in pairs(dev_set) do up_devs[#up_devs + 1] = d end
    table.sort(up_devs)

    local idx = {
        index = index,
        up_devs = up_devs,
        meter_index = meter_index,
        default_up_dev = default_up_dev,
        stride = stride,
        entry_count = count_total,
    }

    function idx.lookup(up_dev, reg_type, addr)
        local d = index[up_dev]
        if not d then return nil end
        local r = d[reg_type]
        if not r then return nil end
        return r[addr]
    end

    --[[
      区间解析：
        up_dev, reg_type, addr, qty, mode("r"|"w")
      返回 成功：entries 数组（逐个地址的 entry）
            失败：nil, reason, detail
        reason 取值：
          "unmapped"     有地址未映射
          "split"        跨了不同视图（不允许一次跨视图读写）
          "bad_range"    member_index 不连续
          "readonly"     写操作命中只读视图
          "writeonly"    读操作命中只写视图
          "partial_write" 写操作未覆盖完整视图（多寄存器点必须整段写）
    ]]
    function idx.resolve(up_dev, reg_type, addr, qty, mode)
        mode = mode or "r"
        qty = qty or 1
        if not is_int(qty) or qty < 1 then
            return nil, "bad_range", "qty 非法"
        end
        local first = idx.lookup(up_dev, reg_type, addr)
        if not first then
            return nil, "unmapped", string.format("addr=%d 未映射", addr)
        end
        local list = { first }
        for i = 1, qty - 1 do
            local e = idx.lookup(up_dev, reg_type, addr + i)
            if not e then
                return nil, "unmapped", string.format("addr=%d 未映射", addr + i)
            end
            if e.view ~= first.view then
                return nil, "split", string.format(
                    "addr=%d 跨视图（%s -> %s）", addr + i, tostring(first.point_id), tostring(e.point_id))
            end
            list[#list + 1] = e
        end
        -- member_index 必须从 first 连续递增
        for i = 2, #list do
            if list[i].member_index ~= list[i - 1].member_index + 1 then
                return nil, "bad_range", "member_index 不连续"
            end
        end

        local dir = first.dir or "r"
        local can_r = (dir == "r" or dir == "rw")
        local can_w = (dir == "w" or dir == "rw")

        if mode == "r" then
            if not can_r then
                return nil, "writeonly", string.format("point=%s 为只写视图", tostring(first.point_id))
            end
        else -- "w"
            if not can_w then
                return nil, "readonly", string.format("point=%s 为只读视图", tostring(first.point_id))
            end
            -- 写必须整段覆盖：起始 member_index=0 且 qty == view.count
            if first.member_index ~= 0 or qty ~= first.count then
                return nil, "partial_write", string.format(
                    "point=%s 写必须覆盖完整视图（addr=0,total=%d，实际 member_index=%d qty=%d）",
                    tostring(first.point_id), first.count, first.member_index, qty)
            end
        end

        return list
    end

    return idx
end

return _M
