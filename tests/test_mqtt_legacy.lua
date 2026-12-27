-- 各模式分别模拟开机，清除 require 缓存和测试桩。
for _,mode in ipairs({"no_project","broken"}) do
    for _,name in ipairs({"basic","net_led","sender","receiver","down","report","topics","company"}) do
        package.loaded[name]=nil
    end
    arg={mode}
    dofile("tests/test_mqtt_dual.lua")
end
print("A survives missing or broken project support")
