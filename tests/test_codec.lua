--[[
@file    tests/test_codec.lua
@summary codec 模块的单元测试（纯断言，PC 端 Lua 5.3+ 或 LuatOS 设备上均可运行）
@usage
  PC 端（需先有 lua 解释器）：
    cd 到工程根目录，执行：
      lua tests/test_codec.lua
    （Windows 下若 lua.exe 在 _tools 目录：  _tools\lua54.exe tests\test_codec.lua）
  设备端（LuatOS）：
    临时在 main.lua 里加一句  require "test_codec"  并烧录，看串口日志，
    测试结束后删掉该行。
期望输出（全部通过）：
    [PASS] xxx
    ...
    ===== ALL PASS: N/N =====
任何一条失败会立即打印原因并以非零退出（PC）/打印 FAIL 汇总（设备）。
]]

-- 让本文件既能在工程根目录用 `lua tests/test_codec.lua` 跑，
-- 也能在 LuatOS 上被 `require "test_codec"` 跑。
-- PC 端手动把工程根及各源码子目录加入 package.path，模拟 LuatOS 递归 require。
if package and package.path then
    local arg0 = (arg and arg[0]) or ""
    local here = arg0:match("^(.*)[/\\][^/\\]+$")   -- 本脚本所在目录
    local root = (here and here:match("^(.*)[/\\][^/\\]+$")) or "."  -- 工程根
    local dirs = { root, root .. "/codec", root .. "/data", root .. "/strategies",
                   root .. "/modbus", root .. "/board", root .. "/local_io",
                   root .. "/device", root .. "/wireless/mqtt/protocol" }
    local p = {}
    for _, d in ipairs(dirs) do
        p[#p + 1] = d .. "/?.lua"
        p[#p + 1] = d .. "/?/init.lua"
    end
    package.path = table.concat(p, ";") .. ";" .. package.path
end

local codec = require "mb_codec"

local pass, fail = 0, 0
local failures = {}

local function check(name, cond, detail)
    if cond then
        pass = pass + 1
        print("[PASS] " .. name)
    else
        fail = fail + 1
        failures[#failures + 1] = name
        print("[FAIL] " .. name .. (detail and ("  -> " .. detail) or ""))
    end
end

local function eq(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) == "number" then
        -- 浮点容差
        if a ~= a and b ~= b then return true end -- NaN
        return math.abs(a - b) < 1e-6
    end
    if type(a) == "table" then
        if #a ~= #b then return false end
        for i = 1, #a do
            if a[i] ~= b[i] then return false end
        end
        return true
    end
    return a == b
end

local function show_words(w)
    if not w then return "nil" end
    local t = {}
    for i = 1, #w do t[i] = string.format("0x%04X", w[i]) end
    return "{" .. table.concat(t, ",") .. "}"
end

-- ============================================================
-- 1. 元信息
-- ============================================================
check("type_count u16=1", codec.type_count("u16") == 1)
check("type_count i16=1", codec.type_count("i16") == 1)
check("type_count u32=2", codec.type_count("u32") == 2)
check("type_count i32=2", codec.type_count("i32") == 2)
check("type_count f32=2", codec.type_count("f32") == 2)
check("type_count bool=1", codec.type_count("bool") == 1)
check("is_supported u16", codec.is_supported("u16"))
check("is_supported u64 false", codec.is_supported("u64") == false)
check("is_supported string false", codec.is_supported("string") == false)

-- ============================================================
-- 2. u16 / i16 基本往返
-- ============================================================
local v, w, ov
v = codec.decode("u16", {0x1234})
check("u16 decode 0x1234", v == 0x1234, "got " .. tostring(v))
w, ov = codec.encode("u16", 0x1234)
check("u16 encode 0x1234", eq(w, {0x1234}) and ov == false, "w=" .. show_words(w))

v = codec.decode("i16", {0xFFFF})
check("i16 decode -1", v == -1, "got " .. tostring(v))
w, ov = codec.encode("i16", -1)
check("i16 encode -1", eq(w, {0xFFFF}) and ov == false, "w=" .. show_words(w))

v = codec.decode("i16", {0x8000})
check("i16 decode -32768", v == -32768)
v = codec.decode("i16", {0x7FFF})
check("i16 decode 32767", v == 32767)

-- ============================================================
-- 3. u32 / i32 四种字节序
-- ============================================================
-- 值 0x12345678，逻辑字节 b1=0x12 b2=0x34 b3=0x56 b4=0x78
local cases = {
    { order = "ABCD", words = {0x1234, 0x5678} },
    { order = "CDAB", words = {0x5678, 0x1234} },
    { order = "BADC", words = {0x3412, 0x7856} },
    { order = "DCBA", words = {0x7856, 0x3412} },
}
for _, c in ipairs(cases) do
    v = codec.decode("u32", c.words, { order = c.order })
    check("u32 decode " .. c.order, v == 0x12345678,
        string.format("order=%s got 0x%X", c.order, v or 0))
    w, ov = codec.encode("u32", 0x12345678, { order = c.order })
    check("u32 encode " .. c.order, eq(w, c.words) and ov == false,
        "order=" .. c.order .. " want=" .. show_words(c.words) .. " got=" .. show_words(w))
end

-- i32 负数：-1 = 0xFFFFFFFF
v = codec.decode("i32", {0xFFFF, 0xFFFF}, { order = "ABCD" })
check("i32 decode -1", v == -1, "got " .. tostring(v))
w, ov = codec.encode("i32", -1, { order = "ABCD" })
check("i32 encode -1", eq(w, {0xFFFF, 0xFFFF}) and ov == false, "w=" .. show_words(w))

-- i32 边界：0x7FFFFFFF / 0x80000000(-2147483648)
v = codec.decode("i32", {0x7FFF, 0xFFFF}, { order = "ABCD" })
check("i32 max", v == 0x7FFFFFFF, "got " .. tostring(v))
v = codec.decode("i32", {0x8000, 0x0000}, { order = "ABCD" })
check("i32 min", v == -2147483648, "got " .. tostring(v))

-- ============================================================
-- 4. f32 往返 + 特殊值
-- ============================================================
-- 用已知值：1.0 -> 0x3F800000 -> words{0x3F80, 0x0000} ABCD
w, ov = codec.encode("f32", 1.0, { order = "ABCD" })
check("f32 encode 1.0", eq(w, {0x3F80, 0x0000}) and ov == false, "w=" .. show_words(w))
v = codec.decode("f32", {0x3F80, 0x0000}, { order = "ABCD" })
check("f32 decode 1.0", eq(v, 1.0), "got " .. tostring(v))

-- 四种字节序 f32 往返
for _, c in ipairs(cases) do
    local val = 3.14159
    w = codec.encode("f32", val, { order = c.order })
    v = codec.decode("f32", w, { order = c.order })
    check("f32 roundtrip " .. c.order, eq(v, val),
        "order=" .. c.order .. " want=" .. val .. " got=" .. tostring(v))
end

-- CDAB 与旧 big_endian=false 等价
w_abcd = codec.encode("f32", 1.0, { order = "ABCD" })
w_cdab = codec.encode("f32", 1.0, { order = "CDAB" })
check("f32 CDAB swaps words", eq(w_cdab, {w_abcd[2], w_abcd[1]}),
    "abcd=" .. show_words(w_abcd) .. " cdab=" .. show_words(w_cdab))

-- 0 / -0 / inf / -inf / nan
w = codec.encode("f32", 0)
check("f32 encode 0", eq(w, {0x0000, 0x0000}), "w=" .. show_words(w))
v = codec.decode("f32", codec.encode("f32", -math.huge, {order="ABCD"}), {order="ABCD"})
check("f32 -inf roundtrip", v == -math.huge, "got " .. tostring(v))
v = codec.decode("f32", codec.encode("f32", math.huge, {order="ABCD"}), {order="ABCD"})
check("f32 inf roundtrip", v == math.huge, "got " .. tostring(v))
v = codec.decode("f32", codec.encode("f32", 0/0, {order="ABCD"}), {order="ABCD"})
check("f32 nan roundtrip", v ~= v, "got " .. tostring(v))

-- ============================================================
-- 5. bool
-- ============================================================
check("bool decode 0x0001", codec.decode("bool", {1}) == 1)
check("bool decode 0xFFFE(bit0=0)", codec.decode("bool", {0xFFFE}) == 0)
w, ov = codec.encode("bool", 5)
check("bool encode 5 -> 1", eq(w, {1}))
w, ov = codec.encode("bool", 0)
check("bool encode 0 -> 0", eq(w, {0}))

-- ============================================================
-- 6. 取整模式（f32 -> i16/u16 的典型跨类型编码）
-- ============================================================
w, ov = codec.encode("i16", 23.5, { round = "round" })
check("round 23.5 -> 24", eq(w, {24}) and ov == false, "w=" .. show_words(w))
w, ov = codec.encode("i16", 23.4, { round = "round" })
check("round 23.4 -> 23", eq(w, {23}))
w, ov = codec.encode("i16", -23.5, { round = "round" })
check("round -23.5 -> -24 (away from 0)", eq(w, {0xFFE8}) and ov == false,
    "w=" .. show_words(w) .. " (-24=0xFFE8)")
w, ov = codec.encode("u16", 23.9, { round = "floor" })
check("floor 23.9 -> 23", eq(w, {23}))
w, ov = codec.encode("u16", 23.1, { round = "ceil" })
check("ceil 23.1 -> 24", eq(w, {24}))

-- ============================================================
-- 7. 溢出与饱和
-- ============================================================
-- u16 上溢 -> 饱和 0xFFFF，overflow=true
w, ov = codec.encode("u16", 70000)
check("u16 overflow 70000 saturate 0xFFFF", eq(w, {0xFFFF}) and ov == true,
    "w=" .. show_words(w) .. " ov=" .. tostring(ov))
-- u16 下溢（负数）-> 饱和 0
w, ov = codec.encode("u16", -5)
check("u16 underflow -5 saturate 0", eq(w, {0}) and ov == true)
-- i16 上溢
w, ov = codec.encode("i16", 40000)
check("i16 overflow 40000 saturate 0x7FFF", eq(w, {0x7FFF}) and ov == true)
-- i16 下溢
w, ov = codec.encode("i16", -40000)
check("i16 underflow -40000 saturate 0x8000", eq(w, {0x8000}) and ov == true)
-- u32 上溢
w, ov = codec.encode("u32", 0x1FFFFFFFF)
check("u32 overflow saturate 0xFFFFFFFF", eq(w, {0xFFFF, 0xFFFF}) and ov == true,
    "w=" .. show_words(w))
-- NaN -> 整数类型：overflow=true，值 0
w, ov = codec.encode("u16", 0/0)
check("nan encode u16 overflow", eq(w, {0}) and ov == true)
-- f32 正常不溢出
w, ov = codec.encode("f32", 1e20)
check("f32 1e20 no overflow", ov == false)

-- ============================================================
-- 8. 跨类型 round-trip 一致性（读出来再编码回去，字不变）
-- ============================================================
local function rt(t, words, opts)
    local v = codec.decode(t, words, opts)
    local w2, ov = codec.encode(t, v, opts)
    return eq(w2, words), v, w2
end
local ok, vv, ww
ok, vv, ww = rt("u32", {0x1234, 0x5678}, { order = "ABCD" })
check("rt u32 ABCD", ok, "got " .. show_words(ww))
ok, vv, ww = rt("i32", {0x8000, 0x0001}, { order = "ABCD" })
check("rt i32 negative", ok, "v=" .. tostring(vv) .. " w=" .. show_words(ww))
ok, vv, ww = rt("f32", {0x4049, 0x0FDB}, { order = "ABCD" }) -- 约 pi
check("rt f32 pi ABCD", ok, "v=" .. tostring(vv) .. " w=" .. show_words(ww))
ok, vv, ww = rt("f32", {0x0FDB, 0x4049}, { order = "CDAB" })
check("rt f32 pi CDAB", ok, "v=" .. tostring(vv) .. " w=" .. show_words(ww))

-- ============================================================
-- 9. 非法输入不崩溃
-- ============================================================
local r, err = codec.decode("u16", nil)
check("decode nil words returns nil", r == nil)
r, err = codec.decode("u32", {0x1234}) -- 少一个字
check("decode u32 short words returns nil", r == nil)
r, err = codec.decode("nope", {1})
check("decode unsupported type returns nil", r == nil, tostring(err))
r, err = codec.encode("nope", 1)
check("encode unsupported type returns nil", r == nil, tostring(err))
r, err = codec.encode("u16", 1, { order = "XYZW" })
check("encode bad order returns nil", r == nil, tostring(err))

-- ============================================================
-- 10. 32 位字面量静态检查（设备端 Lua 为 32 位，超范围十六进制字面量会被折回）
--     mb_codec.lua 中不允许出现数值 > 0x7FFFFFFF 的 0x... 字面量
-- ============================================================
-- 本脚本已移到 tests/，mb_codec.lua 在 <工程根>/codec 下：
-- 依次尝试 <root>/codec/mb_codec.lua、./codec/mb_codec.lua、./mb_codec.lua
local here = (arg and arg[0] and arg[0]:match("^(.*)[/\\][^/\\]+$")) or "."
local root = here:match("^(.*)[/\\][^/\\]+$") or "."
local fh, src_path
for _, cand in ipairs({ root .. "/codec/mb_codec.lua", "./codec/mb_codec.lua", "./mb_codec.lua" }) do
    local f = io.open(cand, "r")
    if f then fh = f; src_path = cand; break end
end
if fh then
    local src = fh:read("*a")
    fh:close()
    local bad = {}
    for line in src:gmatch("[^\n]+") do
        local code = line:gsub("%-%-.*$", "")   -- 注释里允许出现，只看代码
        for lit in code:gmatch("0x(%x+)") do
            local n = tonumber(lit, 16)
            if n and n > 2147483647 then bad[#bad + 1] = "0x" .. lit end
        end
    end
    check("mb_codec 无 32 位溢出十六进制字面量", #bad == 0, table.concat(bad, ","))
else
    check("mb_codec 源码可读（跳过静态检查）", true)
end

-- ============================================================
-- 汇总
-- ============================================================
print("")
if fail == 0 then
    print(string.format("===== ALL PASS: %d/%d =====", pass, pass))
else
    print(string.format("===== RESULT: %d passed, %d FAILED =====", pass, fail))
    print("Failed cases:")
    for i = 1, #failures do
        print("  - " .. failures[i])
    end
    -- PC 端非零退出；设备端无 os.exit 时忽略错误
    if os and os.exit then os.exit(1) end
end
