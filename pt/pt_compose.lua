-- 启动时合成一张点表。schema 会补充默认字段，不修改 require 缓存中的模板。
local M = {}
local function copy(t)
    if type(t) ~= "table" then return t end
    local out = {}
    for k, v in pairs(t) do out[k] = copy(v) end
    return out
end

function M.pump(base, drive)
    local pt = copy(base)
    local views = pt.meta.vfd_views
    pt.meta.vfd_views = nil
    if not drive then return pt end
    assert(drive.meta.kind == "vfd", "不是变频器点表")
    local u1 = drive.meta.port_override.u1
    assert(u1.baudrate and u1.databits and u1.stopbits and u1.parity, "缺少 U1 参数")
    pt.meta.port_override = { u1 = copy(u1) }
    local seen, dev = {}, nil
    for _, src in ipairs(drive.points) do
        local p = copy(src)
        local id, dl, k = p.id, p.downlink, p.hz_per_count
        local view = views[id]
        assert(view and not seen[id], "未知或重复的变频器点位")
        assert((dl.kind or "modbus_rtu") == "modbus_rtu" and dl.dev, "无效的下行设备")
        assert(type(k) == "number" and k > 0, "无效频率系数")
        if id == "freq_fb" then
            assert(dl.rw == "r", "反馈必须只读")
            if k ~= 0.01 then p.mqtt_conv = { k = k * 100 } end
        else
            -- mqtt_conv 只负责上报。非 0.01 Hz 的可写型号须先实现反向换算。
            assert(k == 0.01 and (dl.rw == "rw" or dl.rw == "w"), "不支持的给定单位或权限")
        end
        if not dev then
            dev = dl.dev
            table.insert(pt.meta.slave_dev, 1, dev)
        end
        assert(dl.dev == dev, "变频器站号不一致")
        seen[id] = true
        view.dir, view.conv = dl.rw, { k = k }
        p.views, p.up_dev_id = { view }, pt.meta.up_dev_id
        pt.points[#pt.points+1] = p
    end
    assert(seen.freq_fb, "缺少频率反馈")
    return pt
end

return M
