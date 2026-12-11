--[[
@module  mb_codec
@summary 类型编解码器：寄存器字数组 <-> Lua number（纯函数，无任何外部依赖）
@version 1.0
@date    2026.12.10
@usage
命名说明：不能叫 codec —— LuatOS 核心库已有全局 codec（编码转换），
         同名会导致 require "codec" 拿到核心库而非本文件。故前缀 mb_（modbus）。

本模块是协议转换网关「值变换管线」的最底层，只做两件事：
  decode(type, words, opts) -> number          寄存器字数组  -> Lua 数值（语义值的原始形态）
  encode(type, value, opts)  -> words, overflow Lua 数值      -> 寄存器字数组
不关心地址、功能码、字节序之外的协议语义，不持有全局状态。

设计约束：
  * 每个类型占用固定寄存器数（u16/i16=1，u32/i32/f32=2，bool=1 位）
  * 字节序统一用 4 种命名：ABCD / CDAB / BADC / DCBA（4 字节 b1b2b3b4，b1=MSB）
      ABCD = 大端（寄存器序大端 + 寄存器内大端）= 旧代码 big_endian=true
      CDAB = 寄存器序小端                      = 旧代码 big_endian=false
      BADC = 寄存器内字节交换
      DCBA = 完全反转
  * encode 溢出时返回饱和后的 words 且 overflow=true，调用方决定：
      读路径 -> 用饱和值；写路径 -> 拒绝并回 0x03
  * 取整模式 round："round"(远离0四舍五入) / "floor" / "ceil" / "none"
]]

local _M = {}

-- ============================================================
-- 元信息
-- ============================================================
local TYPE_COUNT = {
    u16 = 1, i16 = 1,
    u32 = 2, i32 = 2, f32 = 2,
    bool = 1,
}

-- 首版显式支持的类型；u64/string/blob 不支持（调用方在启动期校验时拒绝）
local SUPPORTED = {
    u16 = true, i16 = true,
    u32 = true, i32 = true, f32 = true,
    bool = true,
}

function _M.is_supported(t)
    return SUPPORTED[t] == true
end

function _M.type_count(t)
    return TYPE_COUNT[t]
end

-- ============================================================
-- 取整
-- ============================================================
local function apply_round(v, mode)
    if mode == nil or mode == "round" then
        -- 远离 0 的四舍五入（与热泵派生点现有行为一致）
        if v >= 0 then return math.floor(v + 0.5) end
        return math.ceil(v - 0.5)
    elseif mode == "floor" then
        return math.floor(v)
    elseif mode == "ceil" then
        return math.ceil(v)
    else -- "none"
        return v
    end
end

-- ============================================================
-- 字节序：words{w1,w2} -> 逻辑字节{b1,b2,b3,b4}（b1=MSB），及反向
-- ============================================================
local function w_hi(w) return (w >> 8) & 0xFF end
local function w_lo(w) return w & 0xFF end

local ORDER_TO_BYTES = {
    ABCD = function(w1, w2) return { w_hi(w1), w_lo(w1), w_hi(w2), w_lo(w2) } end,
    CDAB = function(w1, w2) return { w_hi(w2), w_lo(w2), w_hi(w1), w_lo(w1) } end,
    BADC = function(w1, w2) return { w_lo(w1), w_hi(w1), w_lo(w2), w_hi(w2) } end,
    DCBA = function(w1, w2) return { w_lo(w2), w_hi(w2), w_lo(w1), w_hi(w1) } end,
}

-- b = {b1,b2,b3,b4} -> {w1,w2}
local ORDER_FROM_BYTES = {
    ABCD = function(b) return { (b[1] << 8) | b[2], (b[3] << 8) | b[4] } end,
    CDAB = function(b) return { (b[3] << 8) | b[4], (b[1] << 8) | b[2] } end,
    BADC = function(b) return { (b[2] << 8) | b[1], (b[4] << 8) | b[3] } end,
    DCBA = function(b) return { (b[4] << 8) | b[3], (b[2] << 8) | b[1] } end,
}

local function norm_order(o)
    return o or "ABCD"
end

-- ============================================================
-- 4 字节 -> u32 / i32（用乘法避免 32bit 左移溢出，与 core.lua 一致）
-- ============================================================
local function bytes_to_u32(b)
    return b[1] * 0x1000000 + b[2] * 0x10000 + b[3] * 0x100 + b[4]
end

-- 注意：32 位 Lua 不能写 0x80000000 / 0x100000000 这类超范围十六进制字面量，
-- 它们会被折回（0x100000000 -> 0，0x80000000 -> -2147483648），
-- 导致 % 0 崩溃或比较失效。以下一律用十进制字面量（溢出时 Lua 自动转浮点）。
local TWO31 = 2147483648
local TWO32 = 4294967296
local U32_MAX = 4294967295

local function bytes_to_i32(b)
    local u = bytes_to_u32(b)
    if u >= TWO31 then
        return u - TWO32
    end
    return u
end

local function u32_to_bytes(v)
    if v < 0 then v = 0 end
    if v >= U32_MAX then return { 0xFF, 0xFF, 0xFF, 0xFF } end
    return {
        math.floor(v / 0x1000000) % 0x100,
        math.floor(v / 0x10000) % 0x100,
        math.floor(v / 0x100) % 0x100,
        math.floor(v) % 0x100,
    }
end

local function i32_to_bytes(v)
    if v < 0 then v = v + TWO32 end
    return u32_to_bytes(v)
end

-- ============================================================
-- f32 <-> 4 字节（优先 string.pack/unpack；理论上 5.3+ 都有）
-- ============================================================
local function bytes_to_f32(b)
    local s = string.char(b[1], b[2], b[3], b[4])
    if string.unpack then
        local ok, val = pcall(string.unpack, ">f", s)
        if ok then return val end
    end
    -- 纯 Lua 回退（与 core.lua unpack_f32 同算法）
    local sign = (b[1] >> 7) & 0x1
    local exp = (b[1] & 0x7F) * 2 + ((b[2] >> 7) & 0x1)
    local frac = (b[2] & 0x7F) * 0x10000 + b[3] * 0x100 + b[4]
    if exp == 0 then
        if frac == 0 then return sign == 1 and -0.0 or 0.0 end
        local v = (frac / 0x800000) * (2 ^ -126)
        return sign == 1 and -v or v
    elseif exp == 255 then
        if frac == 0 then return sign == 1 and -math.huge or math.huge end
        return 0 / 0
    end
    local v = (1 + frac / 0x800000) * (2 ^ (exp - 127))
    return sign == 1 and -v or v
end

local function f32_to_bytes(v)
    if string.pack then
        local ok, s = pcall(string.pack, ">f", v)
        if ok and type(s) == "string" and #s == 4 then
            return { s:byte(1), s:byte(2), s:byte(3), s:byte(4) }
        end
    end
    -- 纯 Lua 回退（与 core.lua f32_to_bits 同算法）
    if v ~= v then return { 0x7F, 0xC0, 0x00, 0x00 } end
    if v == math.huge then return { 0x7F, 0x80, 0x00, 0x00 } end
    if v == -math.huge then return { 0xFF, 0x80, 0x00, 0x00 } end
    if v == 0 then
        -- 0 / -0：通过 1/v 区分
        if (1 / v) < 0 then return { 0x80, 0x00, 0x00, 0x00 } end
        return { 0x00, 0x00, 0x00, 0x00 }
    end
    local sign = 0
    if v < 0 then sign = 1; v = -v end
    local exp = math.floor(math.log(v) / 0.6931471805599453) + 127
    if exp < 0 then exp = 0 end
    if exp > 255 then exp = 255 end
    local frac
    if exp == 0 then
        frac = math.floor(v / (2 ^ -126) * 0x800000 + 0.5)
    else
        frac = math.floor((v / (2 ^ (exp - 127)) - 1) * 0x800000 + 0.5)
    end
    if frac < 0 then frac = 0 end
    if frac >= 0x800000 then frac = 0x7FFFFF end
    local bits = sign * TWO31 + exp * 0x800000 + frac
    return u32_to_bytes(bits)
end

-- ============================================================
-- 公共 decode
-- ============================================================
function _M.decode(t, words, opts)
    if not SUPPORTED[t] then
        return nil, "unsupported type: " .. tostring(t)
    end
    opts = opts or {}
    local need = TYPE_COUNT[t]
    if type(words) ~= "table" or #words < need then
        return nil, "words too short for type " .. t
    end

    if t == "u16" then
        return words[1] & 0xFFFF
    elseif t == "i16" then
        local v = words[1] & 0xFFFF
        if v >= 0x8000 then v = v - 0x10000 end
        return v
    elseif t == "bool" then
        return (words[1] & 0x1) ~= 0 and 1 or 0
    else
        local order = norm_order(opts.order)
        local to_bytes = ORDER_TO_BYTES[order]
        if not to_bytes then return nil, "bad order: " .. order end
        local b = to_bytes(words[1] & 0xFFFF, words[2] & 0xFFFF)
        if t == "u32" then
            return bytes_to_u32(b)
        elseif t == "i32" then
            return bytes_to_i32(b)
        elseif t == "f32" then
            return bytes_to_f32(b)
        end
    end
    return nil, "unreachable"
end

-- ============================================================
-- 公共 encode：返回 words(table), overflow(bool)
-- 溢出时 words 为饱和截断后的值
-- ============================================================
function _M.encode(t, value, opts)
    if not SUPPORTED[t] then
        return nil, false, "unsupported type: " .. tostring(t)
    end
    opts = opts or {}
    local order = norm_order(opts.order)
    local from_bytes = ORDER_FROM_BYTES[order]
    if not from_bytes then return nil, false, "bad order: " .. order end

    -- 非有限值（NaN/inf）编码到整数类型：按 0 处理并标记溢出
    local finite = (value == value) and value ~= math.huge and value ~= -math.huge

    if t == "u16" then
        local v = apply_round(value, opts.round)
        local overflow = (not finite) or v < 0 or v > 0xFFFF
        if not finite then v = 0
        elseif v < 0 then v = 0
        elseif v > 0xFFFF then v = 0xFFFF end
        return { v & 0xFFFF }, overflow
    elseif t == "i16" then
        local v = apply_round(value, opts.round)
        local overflow = (not finite) or v < -0x8000 or v > 0x7FFF
        if not finite then v = 0
        elseif v < -0x8000 then v = -0x8000
        elseif v > 0x7FFF then v = 0x7FFF end
        return { v & 0xFFFF }, overflow
    elseif t == "bool" then
        return { (value ~= 0) and 1 or 0 }, false
    else
        -- 4 字节类型
        local b
        local overflow = false
        if t == "f32" then
            b = f32_to_bytes(value)   -- f32 自身可表达 inf/nan，不兜底
            overflow = not finite
        elseif t == "u32" then
            local v = apply_round(value, opts.round)
            overflow = (not finite) or v < 0 or v > U32_MAX
            if not finite then v = 0
            elseif v < 0 then v = 0
            elseif v > U32_MAX then v = U32_MAX end
            b = u32_to_bytes(v)
        elseif t == "i32" then
            local v = apply_round(value, opts.round)
            overflow = (not finite) or v < -TWO31 or v > 2147483647
            if not finite then v = 0
            elseif v < -TWO31 then v = -TWO31
            elseif v > 2147483647 then v = 2147483647 end
            b = i32_to_bytes(v)
        end
        return from_bytes(b), overflow
    end
end

-- ============================================================
-- 便捷：两个方向都常用的 round-trip 自检（仅测试用，不进业务路径）
-- ============================================================
function _M.roundtrip(t, words, opts)
    local v = _M.decode(t, words, opts)
    if v == nil then return nil end
    local w2, ov = _M.encode(t, v, opts)
    return w2, ov
end

return _M
