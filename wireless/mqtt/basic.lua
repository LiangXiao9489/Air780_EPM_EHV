-- A 保留原运维链路，B 仅接收设备业务。每个实例独立建链、订阅和重连。
local board = require "board"
local topics = require "topics"
local receiver = require "receiver"
local sender = require "sender"

local client_id = "YEDtest_" .. board.name .. "_mqtt_" .. topics.SN
local brokers = {
    A = {
        host = "broker.emqx.io", port = 1883,
        username = "", password = "", client_id = client_id,
        task = "mqtt_main", tx = sender,
    },
    B = {
        host = "114.251.165.201", port = 39116,
        username = "mqtt", password = "ZHNY@[mqtt]", client_id = client_id .. "_B",
        task = "mqtt_main_b", tx = sender.company,
    },
}

local online = {}
local function set_online(id, value)
    if online[id] == value then return end
    online[id] = value
    -- 原有心跳、抓包和配置模块仅跟随 A。
    if id == "A" then
        sys.publish(value and "MQTT_CONNECTED" or "MQTT_DISCONNECTED")
    end
    sys.publish("MQTT_ALL_ONLINE", online.A == true and online.B == true)
end

local function start(id, broker)
    local task, tx = broker.task, broker.tx
    local tag = "mqtt.main." .. id
    local subscriptions = topics.SUBSCRIPTIONS[id]
    local active

    local function on_event(client, event, data, payload, metas)
        -- 旧连接的迟到回调不能干扰新连接，即使报文 ID 被复用。
        local session = active
        if not session or session.client ~= client then return end
        if event == "conack" then
            sys.sendMsg(task, "MQTT_EVENT", "CONNECT")
        elseif event == "suback" then
            sys.sendMsg(task, "MQTT_EVENT", "SUBSCRIBE", data, payload)
        elseif event == "recv" then
            if subscriptions[data] ~= nil then
                receiver.proc(data, payload, metas, session)
            end
        elseif event == "sent" then
            sys.sendMsg(tx.TASK_NAME, "MQTT_EVENT", "PUBLISH_OK", data, session)
        elseif event == "pong" then
            sys.publish("FEED_NETWORK_WATCHDOG")
        elseif event == "disconnect" or event == "error" then
            session.closed = true
            sys.sendMsg(task, "MQTT_EVENT", event, data, payload)
        end
    end

    local function run(session)
        local client = session.client
        if not client:auth(broker.client_id, broker.username, broker.password, true) then
            return "auth failed"
        end
        client:on(on_event)
        client:keepalive(60)
        if not client:connect() then return "connect failed" end
        local msg = sys.waitMsg(task, "MQTT_EVENT", 5000)
        if not msg then return "CONNACK timeout" end
        if msg[2] ~= "CONNECT" then return msg[2], msg[3], msg[4] end
        if not client:subscribe(subscriptions) then return "subscribe failed" end
        msg = sys.waitMsg(task, "MQTT_EVENT", 5000)
        if not msg then return "SUBACK timeout" end
        if msg[2] ~= "SUBSCRIBE" or not msg[3] or session.closed then
            return msg[2], msg[3], msg[4]
        end

        log.info(tag, "subscribe success", broker.client_id)
        sys.sendMsg(tx.TASK_NAME, "MQTT_EVENT", "CONNECT_OK", client, session)
        set_online(id, true)
        while true do
            msg = sys.waitMsg(task, "MQTT_EVENT")
            if msg[2] == "CLOSE" then
                client:disconnect()
                return "CLOSE"
            elseif msg[2] ~= "SUBSCRIBE" or not msg[3] then
                return msg[2], msg[3], msg[4]
            end
        end
    end

    sys.taskInitEx(function()
        while true do
            while not socket.adapter(socket.dft()) do sys.waitUntil("IP_READY", 1000) end
            sys.cleanMsg(task)
            log.info(tag, "connect", broker.host, broker.port)
            local client = mqtt.create(nil, broker.host, broker.port)
            if client then
                active = {id = id, client = client, company = broker.company}
                local reason, detail, code = run(active)
                active.closed = true
                active = nil
                log.warn(tag, "disconnected", reason, detail, code)
                sys.sendMsg(tx.TASK_NAME, "MQTT_EVENT", "DISCONNECTED")
                client:close()
            else
                log.error(tag, "mqtt.create failed")
            end
            set_online(id, false)
            sys.wait(5000)
        end
    end, task)
end

start("A", brokers.A)
-- A 不依赖项目适配模块，缺字段、错误配置、适配器加载失败都不阻塞 OTA。
if require("config").active_project then
    local ok, err = pcall(function()
        local company = require "company"
        topics.SUBSCRIPTIONS.B = company.subscriptions
        brokers.B.company = company
        start("B", brokers.B)
    end)
    if not ok then log.error("mqtt.main.B", "项目初始化失败", err) end
else
    log.info("mqtt.main.B", "项目未配置，跳过 B")
end
