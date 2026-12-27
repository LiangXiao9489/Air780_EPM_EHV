-- 使用内存文件系统模拟老站点升级、写入故障、重启和恢复出厂。
package.path="data/?.lua;wireless/mqtt/protocol/?.lua;"..package.path
local function noop() end
log={info=noop,warn=noop,error=noop}
sys={subscribe=noop,taskInit=noop,publish=noop}
local rebooted
rtos={reboot=function() rebooted=true end}
local path="/site_cfg.json"
local files, blobs, fail, writes
local function copy(t)
    local obj={}
    for k,v in pairs(t) do obj[k]=v end
    return obj
end
json={
    encode=function(obj)
        blobs[#blobs+1]=copy(obj)
        return tostring(#blobs)
    end,
    decode=function(raw)
        assert(blobs[tonumber(raw)])
        return copy(blobs[tonumber(raw)])
    end
}
io.open=function(name,mode)
    if mode=="r" and not files[name] then return nil end
    if mode=="w" then files[name]="" end
    return {read=function() return files[name] end,close=noop,
        write=function(_,raw)
            writes[name]=(writes[name] or 0)+1
            if fail~=name then files[name]=raw end
        end}
end
os.remove=function(name) files[name]=nil end
local function boot()
    package.loaded.config=nil
    package.loaded.cfg=nil
    return require "config"
end
local packets={}
package.loaded.sender={publish=function(_,body) packets[#packets+1]=json.decode(body) end}
package.loaded.pt_index={}
package.loaded.modbus_trace={get=noop}
package.loaded.topics={SN="ABCD",UP_CFG="/d2/ABCD"}
for _,epm in ipairs({true,false}) do
    package.loaded.board={name=epm and "EPM" or "EHV",is_epm=epm,is_ehv=not epm,
        profile={ports={},write_enable_key=epm and "write_through_en" or "mqtt_do_en"}}
    files,blobs,writes={},{},{}
    rebooted=false
    local old={up_slave_addr=12,meter_index=3,point_table_id=epm and 5 or nil}
    files[path]=json.encode(old)
    files["/gateway_cfg.json"]=json.encode({_cfg_ver=2,u1_baudrate=4800})
    local config=boot()
    assert(config.get("project_id")=="needSetProjectId" and not config.active_project)
    assert(not writes[path] and not writes["/gateway_cfg.json"])
    assert(config.get("u1_baudrate")==4800 and config.get("up_slave_addr")==12)
    local cfg=require "cfg"
    local function set(v)
        packets={}
        cfg.on_set("ABCD",{mid=10,project_id=v})
        return packets[1].d.ABCD.r
    end
    for _,v in ipairs({false,123,"","bad/seg","a#","a+","a b",string.rep("x",65)}) do
        assert(set(v).fail[1]=="project_id")
    end
    assert(not writes[path])
    local project="enering-gateway-hefei"
    assert(set(project).success=="all")
    assert(packets[2].d.ABCD.sys_need_reboot.v=="1")
    assert(not config.active_project and config.get("project_id")==project)
    cfg.on_call("ABCD",{ts={"project_id"},mid=11})
    assert(packets[3].d.ABCD.project_id.v==project)
    config=boot()
    assert(config.active_project==project and config.get("meter_index")==3)
    if epm then assert(config.get("point_table_id")==5) end
    cfg=require "cfg"
    fail=path
    assert(set("other").fail[1]=="project_id" and config.get("project_id")==project)
    fail=nil
    config=boot()
    assert(config.active_project==project and config.get("up_slave_addr")==12)
    config.factory_reset()
    assert(rebooted)
    config=boot()
    assert(config.get("project_id")=="needSetProjectId" and not config.active_project)
    assert(config.get("up_slave_addr")==12 and config.get("meter_index")==3)
    if epm then assert(config.get("point_table_id")==9999) end
    for _,v in ipairs({false,123,"bad/project","", "needSetProjectId"}) do
        old.project_id=v
        files[path]=json.encode(old)
        config=boot()
        assert(not config.active_project and config.get("project_id")=="needSetProjectId")
    end
    files[path]=nil
    config=boot()
    assert(not config.active_project and config.get("project_id")=="needSetProjectId")
end
print("project configuration OK")
