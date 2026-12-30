-- EHV 固定 PT1。下行只定义本机 IO，频率视图由 pt_compose 按变频器能力挂接。
-- 同一 MQTT 设备 1，同一 U2 从站（默认 240），台号只影响 U2 地址。
return {
    meta = {
        protocol_version = "EHV_circulating_pump_3.0.0",
        protocol_name = "EHV 循环泵",
        slave_dev = { 240 },
        up_dev_id = 1,
        up_slave_addr = 1, -- 延续原模板回退值，main 始终传入站点配置（EHV 默认 240）
        up_base = { di = 0, ["do"] = 0, ai = 3200, ao = 0 },
        stride = 100,
        vfd_views = {
            freq_fb = { reg_type = 4, addr = 0, type = "f32" }, -- 33201 Hz
            freq_sp = { reg_type = 3, addr = 0, type = "f32" }, -- 40001 Hz
        },
    },

    points = {
        { id = "run_state_fb",     -- 运行反馈 | 10001+(N-1)*100
          up_dev_id = 1,
          downlink = { kind = "local_gpio", dev = 240, ch = 1, type = "bool", rw = "r" },
          views    = { { reg_type = 2, addr = 0, type = "bool", dir = "r" } } },

        { id = "fault_alarm",      -- 故障反馈 | 10002+(N-1)*100
          up_dev_id = 1,
          downlink = { kind = "local_gpio", dev = 240, ch = 2, type = "bool", rw = "r" },
          views    = { { reg_type = 2, addr = 1, type = "bool", dir = "r" } } },

        { id = "onoff_src_stat",   -- 就地/远控状态 | 10003+(N-1)*100
          up_dev_id = 1,
          downlink = { kind = "local_gpio", dev = 240, ch = 3, type = "bool", rw = "r" },
          views    = { { reg_type = 2, addr = 2, type = "bool", dir = "r" } } },

        -- ===== DO：线圈（本机 GPIO，可读写） =====
        { id = "onoff_cmd",        -- 启停长指令（1=启动/0=停止）| 00001+(N-1)*100
          up_dev_id = 1,
          downlink = { kind = "local_gpio", dev = 240, ch = 1, type = "bool", rw = "rw" },
          views    = { { reg_type = 1, addr = 0, type = "bool", dir = "rw" } } },
    },
}
