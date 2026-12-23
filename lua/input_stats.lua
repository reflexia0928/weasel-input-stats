-- input_stats.lua
-- 小狼毫 (Weasel / Rime) 输入统计与速率分析模块
-- 隐私保护：仅记录汇总后的数值统计（字数、上屏次数、有效时长、速率、时段分布），绝不保存任何输入明文。
--
-- 快捷触发词（在中文输入状态下输入）：
--   /tj 或 /stat : 总览（今日 / 本周 / 本月 / 速率 / 历史总计）
--   /tjr         : 今日详细（字数构成、上屏次数、有效时长、速率）
--   /tjz         : 本周汇总与近 7 天明细
--   /tjy         : 本月汇总与最高单日
--   /tjs         : 速率与码长专项
--   /tjall       : 历史总计与打卡纪录

local M = {}

-- 速率与会话判定常量
local IDLE_GAP = 10.0           -- 连续两次上屏间隔 <= 10 秒视为同一连续输入会话
local MAX_SINGLE_COMPOSE = 30.0 -- 单次组词最大计入时长（避免停留在候选框发呆拉低速度）
local MAX_SPEED_CHARS = 50      -- 单次上屏超过 50 字视为粘贴/长模板，计入字数但不计入速率
local WINDOW_SEC = 60.0         -- 实时速率与峰值速率滑动窗口（60 秒）
local PEAK_MIN_CHARS = 10       -- 计入峰值速率的窗口最少字数
local PEAK_MIN_SEC = 5.0        -- 计入峰值速率的窗口最小时长（秒）
local MAX_VALID_CPM = 400.0     -- 峰值速率合理上限（字/分）
local FLUSH_INTERVAL = 2.0      -- 连续高频输入时的最小落盘间隔（秒）

-- 模块级单例状态：WeaselServer 进程内多个窗口会话共享同一份内存统计，避免互相覆盖
local STATE = {
    initialized = false,
    user_dir = nil,
    stats_dir = nil,
    store_path = nil,
    js_path = nil,
    daily = {},           -- ["YYYY-MM-DD"] = { chars, cn, en, punct, commits, keys, active_sec, peak_cpm, hours = { [0..23] = n } }
    updated_at = 0,
    dirty = false,
    last_flush_t = 0,
    last_commit_t = 0,
    clock_offset = nil,
    window = {},          -- 近期滑动窗口 { { t, chars, dt, keys }, ... }
    recent_cpm = 0,
    recent_kpm = 0,
    stats_texts = {},     -- 防止用户选中统计候选词上屏时被二次计入统计
}

-- 数值安全工具
local function safe_num(v)
    if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
        return 0
    end
    return v
end

local function round1(v)
    v = safe_num(v)
    return math.floor(v * 10 + 0.5) / 10
end

local function round2(v)
    v = safe_num(v)
    return math.floor(v * 100 + 0.5) / 100
end

local function format_int(n)
    local s = tostring(math.floor(safe_num(n) + 0.5))
    local left, num, right = s:match("^([^%d]*%d)(%d*)(.-)$")
    if not left then return s end
    return left .. (num:reverse():gsub("(%d%d%d)", "%1,"):reverse()) .. right
end

local function format_duration(sec)
    sec = safe_num(sec)
    if sec < 60 then
        return string.format("%.0f秒", sec)
    elseif sec < 3600 then
        return string.format("%.1f分", sec / 60.0)
    else
        return string.format("%.1f时", sec / 3600.0)
    end
end

-- 高精度壁钟时间（结合 os.clock 毫秒分辨率与 os.time 防休眠漂移校准）
local function get_precise_now()
    local wall = os.time()
    local clk = os.clock()
    if not STATE.clock_offset then
        STATE.clock_offset = wall - clk
    end
    local est = STATE.clock_offset + clk
    if math.abs(est - wall) > 2.0 then
        STATE.clock_offset = wall - clk
        est = wall
    end
    return est, wall
end

-- 获取 Rime 用户目录
local function resolve_user_data_dir()
    if rime_api and type(rime_api.get_user_data_dir) == "function" then
        local ok, dir = pcall(rime_api.get_user_data_dir)
        if ok and type(dir) == "string" and dir ~= "" then
            return dir:gsub("[/\\]+$", "")
        end
    end
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    if src:sub(1, 1) == "@" then
        src = src:sub(2)
        local parent = src:match("^(.*)[/\\]lua[/\\][^/\\]+$")
        if parent and parent ~= "" then
            return parent
        end
    end
    return "."
end

-- UTF-8 字符分析：不保存文本，只统计汉字/英数/标点符号数量
local function analyze_text(text)
    if type(text) ~= "string" or text == "" then
        return 0, 0, 0, 0
    end
    local cn, en, punct = 0, 0, 0
    local ok = pcall(function()
        for _, cp in utf8.codes(text) do
            if cp > 0x20 and cp ~= 0x7F and cp ~= 0x3000 then
                if (cp >= 0x4E00 and cp <= 0x9FFF)
                    or (cp >= 0x3400 and cp <= 0x4DBF)
                    or (cp >= 0xF900 and cp <= 0xFAFF)
                    or (cp >= 0x20000 and cp <= 0x2FA1F) then
                    cn = cn + 1
                elseif (cp >= 0x30 and cp <= 0x39)
                    or (cp >= 0x41 and cp <= 0x5A)
                    or (cp >= 0x61 and cp <= 0x7A) then
                    en = en + 1
                else
                    punct = punct + 1
                end
            end
        end
    end)
    if not ok then
        -- 兜底：若遇到非标准 UTF-8 字节流，按可见字节估算
        local clean = text:gsub("[%c%s]", "")
        local _, cnt = clean:gsub("[^\128-\193]", "")
        return cnt, 0, 0, cnt
    end
    return cn + en + punct, cn, en, punct
end

-- 获取或创建某天的记录对象
local function get_or_create_day(date_key)
    local d = STATE.daily[date_key]
    if not d then
        d = {
            chars = 0,
            cn = 0,
            en = 0,
            punct = 0,
            commits = 0,
            keys = 0,
            active_sec = 0,
            peak_cpm = 0,
            hours = {},
        }
        STATE.daily[date_key] = d
    elseif type(d.hours) ~= "table" then
        d.hours = {}
    end
    return d
end

-- 按日期升序返回所有日期键
local function sorted_date_keys()
    local keys = {}
    for k, _ in pairs(STATE.daily) do
        if type(k) == "string" and k:match("^%d%d%d%d%-%d%d%-%d%d$") then
            keys[#keys + 1] = k
        end
    end
    table.sort(keys)
    return keys
end

-- 生成指定时间点对应的 YYYY-MM-DD
local function date_key_from_time(ts)
    return os.date("%Y-%m-%d", ts)
end

-- 将某个 YYYY-MM-DD 解析为当天中午 12:00 的时间戳，避免跨时区/夏令时偏移
local function noon_time_for_today(wall_now)
    local t = os.date("*t", wall_now)
    return os.time({ year = t.year, month = t.month, day = t.day, hour = 12, min = 0, sec = 0 })
end

-- 从磁盘加载已有统计数据
local function load_store()
    local chunk = loadfile(STATE.store_path, "t", {})
    if not chunk then
        return
    end
    local ok, data = pcall(chunk)
    if not ok or type(data) ~= "table" then
        return
    end
    STATE.updated_at = safe_num(data.updated_at)
    if type(data.daily) == "table" then
        for date_key, rec in pairs(data.daily) do
            if type(date_key) == "string" and type(rec) == "table" then
                local hours = {}
                if type(rec.hours) == "table" then
                    for h, cnt in pairs(rec.hours) do
                        local hn = tonumber(h)
                        local cn = safe_num(cnt)
                        if hn and hn >= 0 and hn <= 23 and cn > 0 then
                            hours[hn] = math.floor(cn)
                        end
                    end
                end
                STATE.daily[date_key] = {
                    chars = math.floor(safe_num(rec.chars)),
                    cn = math.floor(safe_num(rec.cn)),
                    en = math.floor(safe_num(rec.en)),
                    punct = math.floor(safe_num(rec.punct)),
                    commits = math.floor(safe_num(rec.commits)),
                    keys = math.floor(safe_num(rec.keys)),
                    active_sec = round2(safe_num(rec.active_sec)),
                    peak_cpm = round1(safe_num(rec.peak_cpm)),
                    hours = hours,
                }
            end
        end
    end
end

-- 序列化为 Lua 表文件（供 Lua 启动秒级读取）
local function build_lua_payload(keys)
    local buf = {}
    buf[#buf + 1] = "return {"
    buf[#buf + 1] = "  version = 1,"
    buf[#buf + 1] = string.format("  updated_at = %d,", math.floor(safe_num(STATE.updated_at)))
    buf[#buf + 1] = "  daily = {"
    for _, k in ipairs(keys) do
        local d = STATE.daily[k]
        local hbuf = {}
        for h = 0, 23 do
            local hv = d.hours and d.hours[h]
            if hv and hv > 0 then
                hbuf[#hbuf + 1] = string.format("[%d]=%d", h, math.floor(hv))
            end
        end
        buf[#buf + 1] = string.format(
            '    ["%s"] = { chars=%d, cn=%d, en=%d, punct=%d, commits=%d, keys=%d, active_sec=%.2f, peak_cpm=%.1f, hours={%s} },',
            k,
            math.floor(safe_num(d.chars)),
            math.floor(safe_num(d.cn)),
            math.floor(safe_num(d.en)),
            math.floor(safe_num(d.punct)),
            math.floor(safe_num(d.commits)),
            math.floor(safe_num(d.keys)),
            safe_num(d.active_sec),
            safe_num(d.peak_cpm),
            table.concat(hbuf, ",")
        )
    end
    buf[#buf + 1] = "  },"
    buf[#buf + 1] = "}"
    return table.concat(buf, "\n") .. "\n"
end

-- 序列化为 JS 数据文件（供本地 HTML 看板免服务端直接加载）
local function build_js_payload(keys)
    local buf = {}
    buf[#buf + 1] = "// Auto-generated by Rime input_stats.lua (privacy-safe: numeric stats only)"
    buf[#buf + 1] = "window.RIME_STATS_DATA = {"
    buf[#buf + 1] = '  "version": 1,'
    buf[#buf + 1] = string.format('  "updated_at": %d,', math.floor(safe_num(STATE.updated_at)))
    buf[#buf + 1] = string.format('  "updated_at_str": "%s",', os.date("%Y-%m-%d %H:%M:%S", math.floor(safe_num(STATE.updated_at))))
    buf[#buf + 1] = '  "daily": {'
    for idx, k in ipairs(keys) do
        local d = STATE.daily[k]
        local hbuf = {}
        for h = 0, 23 do
            local hv = d.hours and d.hours[h]
            if hv and hv > 0 then
                hbuf[#hbuf + 1] = string.format('"%d":%d', h, math.floor(hv))
            end
        end
        local comma = (idx < #keys) and "," or ""
        buf[#buf + 1] = string.format(
            '    "%s": {"chars":%d,"cn":%d,"en":%d,"punct":%d,"commits":%d,"keys":%d,"active_sec":%.2f,"peak_cpm":%.1f,"hours":{%s}}%s',
            k,
            math.floor(safe_num(d.chars)),
            math.floor(safe_num(d.cn)),
            math.floor(safe_num(d.en)),
            math.floor(safe_num(d.punct)),
            math.floor(safe_num(d.commits)),
            math.floor(safe_num(d.keys)),
            safe_num(d.active_sec),
            safe_num(d.peak_cpm),
            table.concat(hbuf, ","),
            comma
        )
    end
    buf[#buf + 1] = "  }"
    buf[#buf + 1] = "};"
    return table.concat(buf, "\n") .. "\n"
end

local function write_file_safe(path, content)
    local f = io.open(path, "wb")
    if not f then
        return false
    end
    f:write(content)
    f:close()
    return true
end

-- 持久化到磁盘
local function flush_store(force)
    if not STATE.initialized then
        return
    end
    if not force and not STATE.dirty then
        return
    end
    local now_t = get_precise_now()
    if not force and (now_t - STATE.last_flush_t) < FLUSH_INTERVAL then
        return
    end
    local keys = sorted_date_keys()
    local ok1 = write_file_safe(STATE.store_path, build_lua_payload(keys))
    local ok2 = write_file_safe(STATE.js_path, build_js_payload(keys))
    if ok1 or ok2 then
        STATE.dirty = false
        STATE.last_flush_t = now_t
    end
end

-- 初始化单例状态（仅首次加载磁盘）
local function ensure_initialized()
    if STATE.initialized then
        return
    end
    STATE.user_dir = resolve_user_data_dir()
    STATE.stats_dir = STATE.user_dir .. "/stats"
    STATE.store_path = STATE.stats_dir .. "/stats_store.lua"
    STATE.js_path = STATE.stats_dir .. "/stats_data.js"
    STATE.updated_at = os.time()
    load_store()
    STATE.initialized = true
    -- 首次初始化若尚无 JS 文件则输出一份初始数据，确保看板开箱可用
    local test_f = io.open(STATE.js_path, "rb")
    if test_f then
        test_f:close()
    else
        flush_store(true)
    end
end

-- 聚合统计辅助函数
local function empty_agg()
    return {
        chars = 0,
        cn = 0,
        en = 0,
        punct = 0,
        commits = 0,
        keys = 0,
        active_sec = 0,
        peak_cpm = 0,
        active_days = 0,
        best_day_chars = 0,
        best_day_date = "-",
    }
end

local function add_day_to_agg(agg, date_key, d)
    if not d then return end
    agg.chars = agg.chars + safe_num(d.chars)
    agg.cn = agg.cn + safe_num(d.cn)
    agg.en = agg.en + safe_num(d.en)
    agg.punct = agg.punct + safe_num(d.punct)
    agg.commits = agg.commits + safe_num(d.commits)
    agg.keys = agg.keys + safe_num(d.keys)
    agg.active_sec = agg.active_sec + safe_num(d.active_sec)
    if safe_num(d.peak_cpm) > agg.peak_cpm then
        agg.peak_cpm = safe_num(d.peak_cpm)
    end
    if safe_num(d.chars) > 0 then
        agg.active_days = agg.active_days + 1
        if safe_num(d.chars) > agg.best_day_chars then
            agg.best_day_chars = safe_num(d.chars)
            agg.best_day_date = date_key
        end
    end
end

local function calc_cpm(chars, active_sec)
    if active_sec < 1.0 or chars <= 0 then
        return 0
    end
    return chars / (active_sec / 60.0)
end

local function calc_kpm(keys, active_sec)
    if active_sec < 1.0 or keys <= 0 then
        return 0
    end
    return keys / (active_sec / 60.0)
end

local function calc_code_len(keys, chars)
    if chars <= 0 or keys <= 0 then
        return 0
    end
    return keys / chars
end

local function compute_summaries(wall_now)
    local today_key = date_key_from_time(wall_now)
    local month_prefix = os.date("%Y-%m-", wall_now)
    local noon = noon_time_for_today(wall_now)
    local t_now = os.date("*t", wall_now)
    local days_since_monday = (t_now.wday + 5) % 7 -- 周一=0 .. 周日=6

    local today = empty_agg()
    add_day_to_agg(today, today_key, STATE.daily[today_key])

    local week = empty_agg()
    for i = 0, days_since_monday do
        local dk = date_key_from_time(noon - i * 86400)
        add_day_to_agg(week, dk, STATE.daily[dk])
    end

    local month = empty_agg()
    local all = empty_agg()
    for dk, rec in pairs(STATE.daily) do
        add_day_to_agg(all, dk, rec)
        if dk:sub(1, 8) == month_prefix then
            add_day_to_agg(month, dk, rec)
        end
    end

    -- 计算连续打卡天数（若今日尚未打字，从昨日起算）
    local streak = 0
    local start_offset = (today.chars > 0) and 0 or 1
    for i = start_offset, 3650 do
        local dk = date_key_from_time(noon - i * 86400)
        local rec = STATE.daily[dk]
        if rec and safe_num(rec.chars) > 0 then
            streak = streak + 1
        else
            break
        end
    end

    -- 获取当前实时速率（超过 60 秒无输入则归零）
    local now_t = get_precise_now()
    local recent_cpm = 0
    local recent_kpm = 0
    if STATE.last_commit_t > 0 and (now_t - STATE.last_commit_t) <= WINDOW_SEC then
        recent_cpm = STATE.recent_cpm
        recent_kpm = STATE.recent_kpm
    end

    return {
        today_key = today_key,
        noon = noon,
        today = today,
        week = week,
        month = month,
        all = all,
        streak = streak,
        recent_cpm = recent_cpm,
        recent_kpm = recent_kpm,
    }
end

-- 记录一次上屏事件
local function record_commit(commit_text, session)
    if not commit_text or commit_text == "" then
        return
    end
    -- 跳过用户选中统计候选词自身的上屏
    if STATE.stats_texts[commit_text] then
        STATE.stats_texts[commit_text] = nil
        return
    end

    local total, cn, en, punct = analyze_text(commit_text)
    if total <= 0 then
        return
    end

    local t_now, wall_now = get_precise_now()
    local date_key = date_key_from_time(wall_now)
    local hour = tonumber(os.date("%H", wall_now)) or 0
    local day = get_or_create_day(date_key)

    -- 估算本次上屏对应的按键数（编码长度 + 1次确认键；直接标点上屏按字数计）
    local code_len = session.last_input_len or 0
    local keystrokes = (code_len > 0) and (code_len + 1) or total

    -- 累加输入量
    day.chars = day.chars + total
    day.cn = day.cn + cn
    day.en = day.en + en
    day.punct = day.punct + punct
    day.commits = day.commits + 1
    day.keys = day.keys + keystrokes
    day.hours[hour] = (day.hours[hour] or 0) + total

    -- 计算本次有效输入耗时与速率（排除超长单次粘贴）
    local start_t = (session.compose_start_t > 0) and session.compose_start_t or (session.last_compose_start_t or 0)
    local was_idle = (STATE.last_commit_t <= 0) or ((t_now - STATE.last_commit_t) > IDLE_GAP)
    if total <= MAX_SPEED_CHARS then
        local dt
        if not was_idle and (t_now - STATE.last_commit_t) > 0 then
            dt = t_now - STATE.last_commit_t
        elseif start_t > 0
            and (t_now - start_t) > 0.05
            and (t_now - start_t) <= MAX_SINGLE_COMPOSE then
            dt = t_now - start_t
        else
            dt = math.min(2.0, math.max(0.35, total * 0.25))
        end

        day.active_sec = round2(day.active_sec + dt)

        -- 更新 60 秒滑动窗口
        local win = STATE.window
        win[#win + 1] = { t = t_now, chars = total, dt = dt, keys = keystrokes }
        local kept = {}
        local w_chars, w_dt, w_keys = 0, 0, 0
        for i = 1, #win do
            local item = win[i]
            if (t_now - item.t) <= WINDOW_SEC then
                kept[#kept + 1] = item
                w_chars = w_chars + item.chars
                w_dt = w_dt + item.dt
                w_keys = w_keys + item.keys
            end
        end
        STATE.window = kept

        if w_dt >= 1.5 and w_chars >= 2 then
            local cpm = math.min(MAX_VALID_CPM, w_chars / (w_dt / 60.0))
            STATE.recent_cpm = round1(cpm)
            STATE.recent_kpm = round1(w_keys / (w_dt / 60.0))

            -- 仅在窗口达到足够样本（>=10字且>=5秒）时刷新峰值速率，避免单词虚高
            if w_chars >= PEAK_MIN_CHARS and w_dt >= PEAK_MIN_SEC then
                if STATE.recent_cpm > day.peak_cpm then
                    day.peak_cpm = STATE.recent_cpm
                end
            end
        end
    end

    STATE.last_commit_t = t_now
    STATE.updated_at = wall_now
    STATE.dirty = true

    -- 重置本会话组词起点
    session.compose_start_t = 0
    session.last_compose_start_t = 0
    session.last_input_len = 0

    -- 空闲后的首次输入立即落盘（方便测试后马上在看板看到），连续输入时按间隔节流落盘
    flush_store(was_idle)
end

-- 输出单个统计候选词
local function yield_stat(seg, text, comment, quality)
    STATE.stats_texts[text] = true
    local cand = Candidate("input_stats", seg.start, seg._end, text, comment or "")
    cand.quality = quality or 1000
    yield(cand)
end

function M.init(env)
    ensure_initialized()

    local context = env.engine.context
    local session = {
        compose_start_t = 0,
        last_compose_start_t = 0,
        last_input_len = 0,
    }
    env._stats_session = session

    -- 监听输入状态变化：捕获开始打字的时间点与编码长度
    env._stats_update_conn = context.update_notifier:connect(function(ctx)
        local inp = ctx.input or ""
        local len = #inp
        if len > 0 then
            if session.compose_start_t == 0 then
                local now_t = get_precise_now()
                session.compose_start_t = now_t
                session.last_compose_start_t = now_t
            end
            session.last_input_len = len
        else
            session.compose_start_t = 0
        end
    end)

    -- 监听上屏事件：记录统计
    env._stats_commit_conn = context.commit_notifier:connect(function(ctx)
        local commit_text = ctx:get_commit_text()
        record_commit(commit_text, session)
    end)
end

function M.fini(env)
    if env._stats_commit_conn then
        env._stats_commit_conn:disconnect()
        env._stats_commit_conn = nil
    end
    if env._stats_update_conn then
        env._stats_update_conn:disconnect()
        env._stats_update_conn = nil
    end
    flush_store(true)
end

function M.func(input, seg, env)
    if type(input) ~= "string" or input:sub(1, 1) ~= "/" then
        return
    end

    local cmd = input:lower()
    if cmd ~= "/tj" and cmd ~= "/stat" and cmd ~= "/stats"
        and cmd ~= "/tjr" and cmd ~= "/tjz" and cmd ~= "/tjy"
        and cmd ~= "/tjs" and cmd ~= "/tjall" then
        return
    end

    -- 查看统计前强制落盘一次，确保看板与候选框数据完全同步
    flush_store(true)
    STATE.stats_texts = {}

    local s = compute_summaries(os.time())
    local today_cpm = calc_cpm(s.today.chars, s.today.active_sec)
    local week_cpm = calc_cpm(s.week.chars, s.week.active_sec)
    local month_cpm = calc_cpm(s.month.chars, s.month.active_sec)
    local all_cpm = calc_cpm(s.all.chars, s.all.active_sec)
    local all_code_len = calc_code_len(s.all.keys, s.all.chars)
    local today_code_len = calc_code_len(s.today.keys, s.today.chars)

    if cmd == "/tj" or cmd == "/stat" or cmd == "/stats" then
        yield_stat(
            seg,
            string.format("今日：%s字｜均速 %.1f字/分｜峰值 %.1f字/分",
                format_int(s.today.chars), today_cpm, s.today.peak_cpm),
            string.format("上屏%s次 · 时长%s", format_int(s.today.commits), format_duration(s.today.active_sec)),
            1000
        )
        local week_avg_day = (s.week.active_days > 0) and (s.week.chars / s.week.active_days) or 0
        yield_stat(
            seg,
            string.format("本周：%s字｜日均 %s字｜均速 %.1f字/分",
                format_int(s.week.chars), format_int(week_avg_day), week_cpm),
            string.format("活跃%d天 · 上屏%s次", s.week.active_days, format_int(s.week.commits)),
            999
        )
        local month_avg_day = (s.month.active_days > 0) and (s.month.chars / s.month.active_days) or 0
        yield_stat(
            seg,
            string.format("本月：%s字｜日均 %s字｜均速 %.1f字/分",
                format_int(s.month.chars), format_int(month_avg_day), month_cpm),
            string.format("活跃%d天 · 上屏%s次", s.month.active_days, format_int(s.month.commits)),
            998
        )
        yield_stat(
            seg,
            string.format("速率：实时 %.1f｜今日均 %.1f｜历史峰 %.1f字/分",
                s.recent_cpm, today_cpm, s.all.peak_cpm),
            string.format("今日码长 %.2f · 历史码长 %.2f键/字", today_code_len, all_code_len),
            997
        )
        yield_stat(
            seg,
            string.format("总计：%s字｜累计 %d天｜连续 %d天",
                format_int(s.all.chars), s.all.active_days, s.streak),
            "更多指令: /tjr /tjz /tjy /tjs /tjall",
            996
        )

    elseif cmd == "/tjr" then
        yield_stat(
            seg,
            string.format("今日(%s)：%s字（汉字%s / 英数%s / 标点%s）",
                s.today_key, format_int(s.today.chars), format_int(s.today.cn), format_int(s.today.en), format_int(s.today.punct)),
            "今日输入量构成",
            1000
        )
        yield_stat(
            seg,
            string.format("今日速率：平均 %.1f字/分｜峰值 %.1f字/分｜实时 %.1f字/分",
                today_cpm, s.today.peak_cpm, s.recent_cpm),
            string.format("击键 %.1f键/分", calc_kpm(s.today.keys, s.today.active_sec)),
            999
        )
        yield_stat(
            seg,
            string.format("今日效率：上屏 %s次｜有效时长 %s｜平均码长 %.2f键/字",
                format_int(s.today.commits), format_duration(s.today.active_sec), today_code_len),
            string.format("单次平均 %.1f字", s.today.commits > 0 and (s.today.chars / s.today.commits) or 0),
            998
        )

    elseif cmd == "/tjz" then
        local week_avg_day = (s.week.active_days > 0) and (s.week.chars / s.week.active_days) or 0
        yield_stat(
            seg,
            string.format("本周汇总：%s字｜上屏%s次｜均速 %.1f字/分｜峰值 %.1f字/分",
                format_int(s.week.chars), format_int(s.week.commits), week_cpm, s.week.peak_cpm),
            string.format("活跃%d天 · 日均%s字", s.week.active_days, format_int(week_avg_day)),
            1000
        )
        local week_names = { "日", "一", "二", "三", "四", "五", "六" }
        for i = 0, 6 do
            local ts = s.noon - i * 86400
            local dk = date_key_from_time(ts)
            local rec = STATE.daily[dk]
            local wname = week_names[os.date("*t", ts).wday]
            local c = rec and safe_num(rec.chars) or 0
            local cm = rec and safe_num(rec.commits) or 0
            local sp = rec and calc_cpm(safe_num(rec.chars), safe_num(rec.active_sec)) or 0
            yield_stat(
                seg,
                string.format("%s(周%s)：%s字｜均速 %.1f字/分", dk, wname, format_int(c), sp),
                string.format("上屏%s次", format_int(cm)),
                999 - i
            )
        end

    elseif cmd == "/tjy" then
        local month_avg_day = (s.month.active_days > 0) and (s.month.chars / s.month.active_days) or 0
        yield_stat(
            seg,
            string.format("本月汇总：%s字｜上屏%s次｜有效时长 %s",
                format_int(s.month.chars), format_int(s.month.commits), format_duration(s.month.active_sec)),
            string.format("活跃%d天 · 日均%s字", s.month.active_days, format_int(month_avg_day)),
            1000
        )
        yield_stat(
            seg,
            string.format("本月速率：平均 %.1f字/分｜峰值 %.1f字/分｜码长 %.2f键/字",
                month_cpm, s.month.peak_cpm, calc_code_len(s.month.keys, s.month.chars)),
            string.format("汉字%s / 英数%s", format_int(s.month.cn), format_int(s.month.en)),
            999
        )
        yield_stat(
            seg,
            string.format("本月单日最高：%s字（%s）", format_int(s.month.best_day_chars), s.month.best_day_date),
            "本月纪录",
            998
        )

    elseif cmd == "/tjs" then
        yield_stat(
            seg,
            string.format("实时速率：%.1f字/分｜%.1f键/分", s.recent_cpm, s.recent_kpm),
            "近60秒滑动窗口",
            1000
        )
        yield_stat(
            seg,
            string.format("今日速率：平均 %.1f字/分｜峰值 %.1f字/分", today_cpm, s.today.peak_cpm),
            string.format("有效输入 %s", format_duration(s.today.active_sec)),
            999
        )
        yield_stat(
            seg,
            string.format("本周均速：%.1f字/分｜本月均速：%.1f字/分", week_cpm, month_cpm),
            string.format("本周峰值 %.1f字/分", s.week.peak_cpm),
            998
        )
        yield_stat(
            seg,
            string.format("历史速率：平均 %.1f字/分｜历史峰值 %.1f字/分", all_cpm, s.all.peak_cpm),
            string.format("历史平均码长 %.2f键/字", all_code_len),
            997
        )

    elseif cmd == "/tjall" then
        local all_avg_day = (s.all.active_days > 0) and (s.all.chars / s.all.active_days) or 0
        yield_stat(
            seg,
            string.format("历史总输入：%s字（汉字%s / 英数%s / 标点%s）",
                format_int(s.all.chars), format_int(s.all.cn), format_int(s.all.en), format_int(s.all.punct)),
            string.format("累计上屏 %s次", format_int(s.all.commits)),
            1000
        )
        yield_stat(
            seg,
            string.format("打卡纪录：累计活跃 %d天｜当前连续 %d天｜日均 %s字",
                s.all.active_days, s.streak, format_int(all_avg_day)),
            string.format("累计有效时长 %s", format_duration(s.all.active_sec)),
            999
        )
        yield_stat(
            seg,
            string.format("历史之最：单日最高 %s字（%s）｜历史峰值 %.1f字/分",
                format_int(s.all.best_day_chars), s.all.best_day_date, s.all.peak_cpm),
            string.format("历史均速 %.1f字/分", all_cpm),
            998
        )
    end
end

return M
