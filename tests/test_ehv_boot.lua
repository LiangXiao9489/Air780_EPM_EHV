-- PC 离线：真实 main、点表、硬件参数、MQTT 分发和 OTA；外设、文件、HTTP、FOTA 均用桩。
package.path = "board/?.lua;data/?.lua;device/?.lua;codec/?.lua;modbus/?.lua;local_io/?.lua;"
    .."strategies/?.lua;pt/?.lua;wireless/?.lua;wireless/mqtt/?.lua;wireless/mqtt/protocol/?.lua;"..package.path
local function noop() end
local site, gw = "/site_cfg.json", "/gateway_cfg.json"
local files, blobs, bad_write = {}, {}
json = {
    encode = function(t) blobs[#blobs+1]=t return tostring(#blobs) end,
    decode = function(s) return assert(blobs[tonumber(s)]) end,
}
io.open = function(path,mode)
    if mode=="w" then files[path]="" end
    if not files[path] then return nil end
    local read
    return {read=function()
        if not read then read=true return files[path] end
    end, write=function(_,raw) if path~=bad_write then files[path]=raw end end, close=noop}
end
os.remove=function(path) files[path]=nil return true end
io.fileSize=function(path) return files[path] and #files[path] end
local ports, tasks, ran, replies, rebooted, failure
pm={ioVol=noop}
gpio={setup=noop,set=noop}
uart={NONE=0,EVEN=1,ODD=2,on=noop,setup=function(n,...)
    if failure=="uart" then error("simulated uart.setup error") end
    ports[n]={...}
end}
log={info=noop,warn=noop,debug=noop,error=function(_,msg,...)
    if msg=="数据业务不可用，继续启动 MQTT/OTA" then print(msg,...) end
end}
string.toHex=function() return "ABCD" end
mcu={unique_id=function() return "id" end,ticks=function() return 0 end}
rtos={bsp=function() return "Air780EHV" end,reboot=function() rebooted=true end}
sys={wait=noop,subscribe=noop,publish=noop,run=function() ran=true end,
    taskInitEx=function(fn,name) tasks[name]=fn end}
local original={}
for k,v in pairs(package.loaded) do original[k]=v end
local function boot(fault)
    failure=fault
    for k in pairs(package.loaded) do if not original[k] then package.loaded[k]=nil end end
    for _,k in ipairs({"pt_index","pt_compose","pt12_abb","pt1_ehv_pump","point_schema","runtime_v2"}) do
        package.preload[k]=nil
        if fault==k then package.preload[k]=function() error("simulate missing "..k) end end
    end
    if fault=="schema" then
        package.loaded.pt12_abb={meta={kind="vfd",port_override={u1={baudrate=9600,databits=8,stopbits=1,parity="N"}}},
            points={{id="freq_fb",hz_per_count=1,downlink={dev=1,fc=3,addr=1,type="invalid",rw="r"}}}}
    end
    ports,tasks,ran,replies,rebooted={},{},false,{},false
    sys.taskInit=noop
    package.loaded.sys=sys
    for _,k in ipairs({"net_4g","sntp","ext_wdt","net_led","reset_btn"}) do package.loaded[k]=true end
    dofile("main.lua")
    assert(ran and tasks.mqtt_main and package.loaded.alive and package.loaded.ota)
    sys.taskInit=function(fn) fn() end
    require("sender").publish=function(_,payload) replies[#replies+1]=json.decode(payload) end
    return require("config"),package.loaded.runtime_v2 or {ready=false}
end
local function send(kind,body)
    local packet=json.encode({t=kind,d={ABCD=body}})
    assert(require("down").dispatch("/s2/ABCD",packet,{id="A"}))
end
local function set(body)
    replies={}
    send("set",body)
    assert(replies[1].t=="setack")
    return replies[1].d.ABCD.r
end
local function status()
    send("call",{ts={"point_table_id","vfd_table_id","active_vfd_table_id","sys_need_reboot"}})
    return replies[#replies].d.ABCD
end
local function ota()
    local done=false
    http={request=function(_,_,_,_,opts)
        assert(require("ota").is_busy())
        assert(set({vfd_table_id=0}).fail[1]=="busy")
        assert(set({sys_action="reboot"}).fail[1]=="busy" and not rebooted)
        files[opts.dst]="abc"
        return {wait=function() return 200 end}
    end}
    crypto={crc32=function() return 0xCADBBE3D end} -- abc 的 CRC32，最终取反前
    fota={init=function() return true end,wait=function() return true end,
        file=function(path) assert(files[path]=="abc") end,isDone=function() return true,true end,
        finish=function(ok) done=ok end}
    send("ota",{url="https://example.invalid/test",crc="0x352441C2",size=3,mid=77})
    assert(done and rebooted and not require("ota").is_busy())
    assert(replies[#replies-1].t=="otaDownloadAck" and replies[#replies].t=="otaVerifyAck")
end

local old=json.encode({meter_index=2,up_slave_addr=19})
local custom=json.encode({_cfg_ver=2,u1_baudrate=4800,u1_stopbits=1,u2_baudrate=38400})
files[site],files[gw]=old,custom
local cfg,rt=boot()
assert(rt.ready and #rt.poll_blocks()==2 and ports[1][1]==4800 and ports[1][3]==1)
assert(status().vfd_table_id.v=="7" and status().point_table_id.v=="1")
assert(set({vfd_table_id=7}).success and files[site]==old and files[gw]==custom)
for _,v in ipairs({1,2,6,8,11,13,99,9999,-1,1.5,"bad"}) do
    assert(set({vfd_table_id=v}).fail[1]=="vfd_table_id" and files[site]==old)
end
assert(set({point_table_id=12}).fail and set({active_vfd_table_id=0}).fail)
bad_write=site
assert(set({vfd_table_id=12}).fail and cfg.get("vfd_table_id")==7)
bad_write=nil
cfg,rt=boot()
assert(rt.ready and #rt.poll_blocks()==2 and cfg.get("meter_index")==2)
assert(set({vfd_table_id="12"}).success)
local st=status()
assert(st.sys_need_reboot.v=="1" and st.vfd_table_id.v=="12" and st.active_vfd_table_id.v=="7")
assert(#rt.poll_blocks()==2 and not rebooted)
cfg,rt=boot()
assert(rt.ready and #rt.poll_blocks()==1 and #rt.local_blocks()==4)
assert(ports[1][1]==9600 and ports[1][3]==1 and ports[2][1]==38400)
local block=rt.poll_blocks()[1]
local core=require "core"
local tx=core.encode_request({dev_id=block.dev,fc=block.fc,addr=block.start,qty=block.qty})
assert(tx==string.char(1,3,0,105,0,1,84,22))
local rx=core.decode_response(string.char(1,3,2,78,32,140,60),3)
rt.on_poll(block,rx.values,0)
local words=assert(rt.read(19,4,3300,2))
assert(require("mb_codec").decode("f32",words,{order="ABCD"})==50)
local ds=require "data_src"
assert(ds.slot_of(1,"freq_fb").data==5000 and #ds.point_values()==5)
assert(not ds.has_tag(1,"freq_sp") and not ds.set_by_tag(1,"freq_sp",4500))
assert(select(2,rt.read(19,3,100,2))==2 and select(2,rt.write(19,3,100,words))==2)
assert(set({u1_baudrate=19200}).success and set({vfd_table_id=12}).success)
cfg,rt=boot()
assert(ports[1][1]==19200 and status().active_vfd_table_id.v=="12")
ota()
for _,fault in ipairs({"pt_index","pt1_ehv_pump","pt12_abb","pt_compose","schema","uart","point_schema","runtime_v2"}) do
    cfg,rt=boot(fault)
    assert(not rt.ready and status().active_vfd_table_id.v=="-1")
    assert(not require("data_src").ready())
    assert(set({vfd_table_id=12}).fail or fault=="uart" or fault=="runtime_v2")
    ota()
end
cfg,rt=boot()
assert(set({vfd_table_id=0}).success)
cfg,rt=boot()
assert(rt.ready and #rt.poll_blocks()==0 and #rt.local_blocks()==4)
assert(not ports[1] and ports[2] and not package.loaded.master and package.loaded.slave)
assert(not rt.mqtt_set(1,"freq_sp",1234) and rt.mqtt_set(1,"onoff_cmd",1))
assert(set({vfd_table_id=7,u1_baudrate=115200}).success)
cfg,rt=boot()
assert(ports[1][1]==115200 and ports[1][3]==2 and ports[2][1]==38400)
cfg.factory_reset()
cfg,rt=boot()
assert(cfg.active_vfd_table_id==7 and cfg.get("meter_index")==2 and cfg.get("up_slave_addr")==19)
assert(ports[1][1]==9600 and ports[1][3]==2)
for _,raw in ipairs({"corrupt",json.encode({vfd_table_id=88})}) do
    files[site]=raw
    cfg,rt=boot()
    assert(not rt.ready and not ports[1])
    ota()
    assert(set({vfd_table_id=0}).success)
    cfg,rt=boot()
    assert(rt.ready and cfg.active_vfd_table_id==0)
end
-- EPM 既有设备的保活、换表恢复和正常启动都应保留 A 通道。
rtos.bsp=function() return "Air780EPM" end
for _,id in ipairs({7,12,88,9999,6}) do
    files[site]=json.encode({point_table_id=id})
    cfg,rt=boot()
    assert(rt.ready==(id==6))
    assert(not package.loaded.sampler)
    if id==6 then assert(ports[1] and ports[2] and package.loaded.master) end
    assert(set({vfd_table_id=7}).not_found)
    assert(set({point_table_id=12}).fail)
    assert(set({point_table_id=6}).success)
    ota()
end
print("EHV/EPM boot / VFD / ABB replay / OTA simulation OK")
