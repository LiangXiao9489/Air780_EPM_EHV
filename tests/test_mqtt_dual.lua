-- 本地协程模拟 LuatOS、两台 Broker 和一个设备点位，无网络和硬件访问。
package.path = "wireless/mqtt/?.lua;wireless/mqtt/protocol/?.lua;device/?.lua;" .. package.path
local function noop() end
log = {info=noop, warn=noop, error=noop}
local now = 1800000000
os.time = function() return now end
string.toHex = function() return "ABCD" end
mcu = {ticks=function() return now*1000 end, unique_id=function() return "id" end}
socket = {adapter=function() return true end, dft=noop}
gpio = {setup=noop, set=noop}
local encoded = {}
json = {
    encode=function(obj) encoded[#encoded+1]=obj return tostring(#encoded) end,
    decode=function(key) return encoded[tonumber(key)] end,
}

local tasks, listeners, events, jobs = {}, {}, {}, {}
local function step(co, ...)
    local ok, value = coroutine.resume(co, ...)
    assert(ok, value)
    return value
end
sys = {
    taskInitEx=function(fn, name)
        tasks[name] = coroutine.create(fn)
        step(tasks[name])
    end,
    taskInit=function(fn)
        local co = coroutine.create(fn)
        jobs[#jobs+1] = co
        step(co)
    end,
    wait=coroutine.yield, waitUntil=coroutine.yield, waitMsg=coroutine.yield,
    sendMsg=function(name, ...) events[#events+1]={name, {...}} end,
    cleanMsg=function(name)
        for i=#events,1,-1 do
            if events[i][1] == name then table.remove(events,i) end
        end
    end,
    subscribe=function(name, fn) listeners[name]=fn end,
    publish=function(name, ...) if listeners[name] then listeners[name](...) end end,
}
local function drain()
    while #events>0 do
        local e=table.remove(events,1)
        step(tasks[e[1]], e[2])
    end
end

local clients = {}
mqtt = {create=function(_,host,port)
    local c = {host=host,port=port,out={},keepalive=noop,close=noop}
    function c:auth(id,user,pw,clean)
        self.id=id
        assert(clean and (port==1883 or (user=="mqtt" and #pw>0)))
        return true
    end
    function c:on(fn) self.event=fn end
    function c:connect() self:event("conack") return true end
    function c:subscribe(sub) self.sub=sub return true end
    function c:publish(topic,payload,qos)
        if self.port==39116 then
            assert(topic=="/d/enering-gateway-hefei",topic)
            assert(encoded[tonumber(payload)].d.ABCD and not encoded[tonumber(payload)].d["1"])
        else
            assert(topic=="/d/ABCD" or topic=="/dcr/ABCD",topic)
        end
        self.out[#self.out+1]={topic=topic,data=encoded[tonumber(payload)],raw=payload}
        if not self.block and qos==1 then self:event("sent",#self.out) end
        return #self.out
    end
    clients[port]=c
    return c
end}

local point={dev_id=1,tag="x",values={5},ts=now,errcode=0}
local cfg={report_real_enable=true,report_change_enable=true,mqtt_do_en=true}
package.loaded.config={active_project="enering-gateway-hefei",get=function(k) return cfg[k] end}
package.loaded.board={name="EHV",profile={write_enable_key="mqtt_do_en",led_pin=27}}
package.loaded.cfg={on_call=function() error("B entered gateway config") end}
local upgrades=0
package.loaded.ota={on_ota=function() upgrades=upgrades+1 end}
package.loaded.data_src={
    ready=function() return true end,
    point_values=function() return {point} end,
    has_tag=function() return true end,
    slot_of=function() return {ts=now,data=point.values[1],errcode=0} end,
    set_by_tag=function(id,tag,v)
        assert(id==1 and tag=="x")
        point.values[1]=v
        return true
    end,
}

local no_project = arg[1]=="no_project"
local broken = arg[1]=="broken"
if no_project then package.loaded.config.active_project=nil end
if broken then package.preload.company=function() error("simulate module failure") end end
require "net_led"
require "basic"
local led,report=jobs[1],jobs[2]
local topics, sender = require "topics", require "sender"
local a,b=clients[1883],clients[39116]
drain()
assert(a.id=="YEDtest_EHV_mqtt_ABCD")
if no_project or broken then
    assert(not b and not tasks.mqtt_main_b)
    a:event("suback",true,0)
    drain()
    assert(step(led)==(no_project and 1000 or 50))
    a:event("recv",topics.SUB_CFG,json.encode({t="ota",d={ABCD={}}}))
    drain()
    assert(upgrades==1)
    sender.report("real","now",{["1"]={}})
    drain()
    assert(#a.out==1 and a.out[1].data.d["1"])
    return
end
assert(b.id==a.id.."_B" and b.host=="114.251.165.201")
assert(a.sub["/s/ABCD"] and a.sub["/scr/ABCD"] and a.sub["/s2/ABCD"])
local sub="/s/enering-gateway-hefei"
assert(b.sub[sub] and not b.sub["/s/ABCD"] and not b.sub["/scr/ABCD"] and not b.sub["/s2/ABCD"])
local function ready(c) c:event("suback",true,0) drain() end
local function recv(c,topic,obj) c:event("recv",topic,json.encode(obj)) end
local function last(c) return c.out[#c.out].data end
local function same_report()
    local left, right = last(a), last(b)
    local x, y = left.d["1"].x, right.d.ABCD.x
    assert(type(x.t)=="string" and type(y.t)=="number" and tonumber(x.t)==y.t)
    assert(type(x.q)=="string" and x.q==y.q and type(x.v)=="string" and x.v==y.v)
    return left.t==right.t and type(left.ti)=="string" and left.ti==right.ti
end
local function tick(sec) now=now+sec step(report) drain() end
ready(a)
assert(step(led)==50)
ready(b)
assert(step(led)==1000)
step(report) -- 等采集稳定
tick(0)
assert(#a.out==0 and #b.out==1 and last(b).t=="real")
assert(last(b).d.ABCD.x.t==now)

point.values[1]=6
tick(5)
assert(last(a).t=="change" and same_report())
tick(295)
assert(last(a).t=="real" and same_report())

-- 相同 mid，交错下发，不得串应答。写成功的状态要双发。
local function command(t,v) return {t=t,d={["1"]={mid=42,x=v}}} end
local function company_command(t,v)
    return {t=t,d={ABCD={mid=42,x=v},OTHER={mid=43,x=99}}}
end
recv(b,sub,command("set","99"))
recv(b,sub,{t="set",d={OTHER={x=99}}})
recv(b,sub,{t="ota",d={ABCD={}}})
recv(b,topics.SUB_CFG,{t="ota",d={ABCD={}}})
recv(b,topics.SUB_DATA,company_command("set","99"))
recv(a,"/s/other_ABCD",command("set","99"))
drain()
assert(point.values[1]==6 and #a.out==2 and #b.out==3)
recv(a,topics.SUB_DATA,command("call"))
recv(b,sub,company_command("set","7"))
drain()
assert(#a.out==4 and #b.out==5)
assert(type(a.out[3].data.d["1"].x.t)=="string")
assert(a.out[3].data.t=="callack" and a.out[3].data.d["1"].mid==42)
assert(b.out[4].data.t=="setack" and b.out[4].data.d.ABCD.mid==42)
assert(last(a).t=="real" and same_report() and point.values[1]==7)
cfg.mqtt_do_en=false
recv(b,sub,company_command("set","8"))
drain()
assert(last(b).d.ABCD.r.fail[1]=="disabled" and point.values[1]==7 and #a.out==4)
local fast={t="indexReal",du=1,iv=1,d={["1"]={mid=42}}}
recv(b,topics.SUB_CFG,{t="call",d={ABCD={}}})
recv(b,topics.SUB_CONTROL,fast)
recv(b,topics.SUB_DATA,{t="ota",d={ABCD={}}})
drain()
assert(#a.out==4 and #b.out==6)
recv(a,topics.SUB_CONTROL,fast)
drain()
tick(1)
assert(last(a).t=="realIndex" and #b.out==6)
assert(not sender.company.publish(topics.UP_CFG,"test",1))

-- B ACK 停滞、掉线、离线期间采集、重连，A 始终畅通。
b.block=true
point.values[1]=8
tick(5)
point.values[1]=9
tick(5)
assert(#b.out==7 and last(a).d["1"].x.v=="9")
local old,session=b,sender.company.current_session()
b:event("disconnect")
drain()
assert(step(led)==50)
point.values[1]=10
tick(5)
assert(last(a).d["1"].x.v=="10")
step(tasks.mqtt_main_b)
drain()
b=clients[39116]
ready(b)
old:event("disconnect")
drain()
assert(step(led)==50) -- 完成闪烁周期的灭灯半周期
assert(step(led)==1000 and not sender.reply(session,"stale"))
tick(0)
assert(#b.out==1 and last(b).t=="real" and last(b).d.ABCD.x.v=="10")
a:event("disconnect")
drain()
assert(step(led)==50)
recv(b,sub,company_command("call"))
drain()
assert(last(b).t=="callack" and last(b).d.ABCD.mid==42)
local reply=last(b).d.ABCD.x
assert(reply.t==now and reply.q=="1" and reply.v=="10")
b:event("disconnect")
drain()
assert(step(led)==50)
-- A 断线保留队列。B 订阅被拒绝不能亮灯，也不能触发 A 的上下线事件。
local connected,disconnected=0,0
listeners.MQTT_CONNECTED=function() connected=connected+1 end
listeners.MQTT_DISCONNECTED=function() disconnected=disconnected+1 end
sender.report("change","now",{["1"]={}})
drain()
step(tasks.mqtt_main)
drain()
a=clients[1883]
ready(a)
assert(connected==1 and #a.out==1 and last(a).t=="change")
step(tasks.mqtt_main_b)
drain()
b=clients[39116]
b:event("suback",false,128)
drain()
assert(step(led)==50 and connected==1 and disconnected==0)
step(tasks.mqtt_main_b)
drain()
b=clients[39116]
cfg.report_real_enable=false
ready(b)
tick(0)
assert(#b.out==0 and connected==1 and disconnected==0)
assert(upgrades==0)
-- B 适配器错误不影响 A，B 不可用时 A 仍可接收 OTA。
local adapter=require "company"
adapter.encode=function() error("simulate B encoding failure") end
sender.report("change","now",{["1"]={}})
drain()
assert(#a.out==2 and #b.out==0)
b:event("disconnect")
drain()
recv(a,topics.SUB_CFG,{t="ota",d={ABCD={}}})
drain()
assert(upgrades==1)
print("dual MQTT OK")
