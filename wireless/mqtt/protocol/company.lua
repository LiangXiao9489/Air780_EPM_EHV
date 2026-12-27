-- B 的共享项目主题：只允许操作本机 SN，内部仍用单设备逻辑编号 1。
local topics = require "topics"
local up = require "up"
local project = assert(require("config").active_project)
local company = {
    subscriptions = { ["/s/" .. project] = 0 },
    upload = "/d/" .. project,
}

function company.request(msg)
    if msg.t ~= "call" and msg.t ~= "set" then return nil end
    local body = type(msg.d) == "table" and msg.d[topics.SN]
    if type(body) ~= "table" then return nil end
    if msg.t == "call" and body.ts ~= nil then
        if type(body.ts) ~= "table" then return nil end
        for _, tag in pairs(body.ts) do
            if type(tag) ~= "string" then return nil end
        end
    end
    return { t = msg.t, d = { [topics.SN] = body } }
end

-- 只转换点位 t。独立构造 B 的点位，避免改动 A 共用的上报数据。
function company.numeric_points(points)
    local result = {}
    for tag, point in pairs(points) do
        result[tag] = { q = point.q, t = assert(tonumber(point.t)), v = point.v }
    end
    return result
end

function company.encode(kind, time, data)
    local points = data["1"]
    if not points then return nil end
    return up.with_time(kind, time, { [topics.SN] = company.numeric_points(points) })
end

return company
