-- =====================================================================
--  Conky Studio runtime framework (generated, do not hand-edit this
--  section -- re-running Build & Run overwrites it). Node-specific draw
--  functions and refresh_sources() below this block are what changed
--  when you edited the graph.
-- =====================================================================

require 'cairo'
local RSVG_OK = pcall(require, 'rsvg')
-- Guarded with pcall because not every Conky build ships the RSVG Lua
-- binding; a missing `require` at load time would otherwise hard-crash
-- the whole script before any per-frame pcall could catch it. Image/Icon
-- nodes pointed at an .svg just get skipped (with one printed warning)
-- on a build without it, the same graceful-degrade behavior load_image()
-- already uses for a missing PNG.

math.randomseed(os.time())

local IMAGE_CACHE = {}
local CACHE_KV = {}   -- path -> last-parsed key/value table, refreshed by refresh_sources()
local SRC = {}          -- node_id -> resolved current value, refreshed by refresh_sources()
local HIST = {}          -- node_id -> ring buffer of past values, for History Graph nodes
local STATE = {}          -- node_id -> arbitrary persisted per-node state (eased values, phase)

-- ---------------------------------------------------------------------
--  Wall-clock timing.
--  os.clock() measures CPU time *consumed by this process*, not elapsed
--  real time -- it barely advances while Conky sleeps between draws, so
--  anything timed off it (rotation speed, pulse rate) runs at the wrong,
--  system-load-dependent speed. /proc/uptime gives true monotonic wall
--  time instead, so "rotate 360 degrees every 20 seconds" actually means
--  20 real seconds regardless of how busy the machine is.
-- ---------------------------------------------------------------------
local function wall_clock()
    local f = io.open('/proc/uptime', 'r')
    if f then
        local line = f:read('*l')
        f:close()
        if line then
            local secs = tonumber(line:match('^(%S+)'))
            if secs then return secs end
        end
    end
    return os.time()   -- whole-second fallback; still real time, unlike os.clock()
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function lerp(a, b, t)
    return a + (b - a) * clamp(t, 0, 1)
end

-- Safe wrappers around conky_parse for native ${...} variables (CPU%,
-- RAM%, net speed, uptime, ...). Verbatim pattern from batcomputer.lua's
-- safe_parse/safe_number: a bad or momentarily-unavailable expression
-- returns the previous value instead of crashing the draw call.
local function safe_parse(expr, fallback)
    local ok, result = pcall(conky_parse, expr)
    if ok and result ~= nil then return result end
    return fallback
end

local function safe_number(expr, fallback)
    local s = safe_parse(expr, nil)
    local n = tonumber(s)
    if n ~= nil then return n end
    return fallback
end

-- Reads a flat `key=value` cache file written by a daemon-mode polling
-- script (sensors.sh / weather.sh's atomic tmp-file-then-mv pattern).
-- Missing file (script hasn't run yet, or daemon mode not in use for
-- this project) just yields an empty table rather than an error.
local function read_kv_cache(path)
    local t = {}
    local f = io.open(path, 'r')
    if not f then return t end
    for line in f:lines() do
        local k, v = line:match('^([%w_]+)=(.*)$')
        if k then t[k] = v end
    end
    f:close()
    return t
end

-- Runtime network-interface auto-detection -- the first "up" interface
-- found under /sys/class/net, falling back to the first non-loopback
-- one if none report "up" yet. Same approach as batcomputer.lua's
-- resolve_net_iface(), run once and cached for the life of the process
-- so switching Wi-Fi/Ethernet later doesn't require a rebuild.
local _resolved_iface = nil
local function resolve_net_iface()
    if _resolved_iface then return _resolved_iface end
    local up_iface, any_iface = nil, nil
    local p = io.popen('ls /sys/class/net 2>/dev/null')
    if p then
        for name in p:lines() do
            if name ~= 'lo' then
                any_iface = any_iface or name
                local f = io.open('/sys/class/net/' .. name .. '/operstate', 'r')
                if f then
                    local st = f:read('*l')
                    f:close()
                    if st == 'up' and not up_iface then up_iface = name end
                end
            end
        end
        p:close()
    end
    _resolved_iface = up_iface or any_iface or 'eth0'
    return _resolved_iface
end

-- ---------------------------------------------------------------------
--  Drawing surface. conky_surface() is the current, backend-agnostic
--  accessor (works on both X11 and Wayland-with-layer-shell builds) and
--  is a surface Conky owns -- it must NOT be destroyed here. Older Conky
--  builds don't have conky_surface() yet and only expose the deprecated
--  conky_window.display/drawable/visual triplet, which this falls back
--  to; that surface WAS created by us, so it must be destroyed. Getting
--  the ownership direction wrong in either branch is exactly what caused
--  a segfault in an earlier version of this pattern.
-- ---------------------------------------------------------------------
local function get_draw_surface()
    if conky_window == nil then return nil end
    local ww, wh = conky_window.width, conky_window.height
    if ww == nil or wh == nil or ww == 0 or wh == 0 then return nil end

    if conky_surface ~= nil then
        local cs = conky_surface()
        if cs == nil then return nil end
        return cs, ww, wh, false  -- false = conky owns this surface, don't destroy it
    end

    if conky_window.display == nil then return nil end
    local cs = cairo_xlib_surface_create(conky_window.display, conky_window.drawable, conky_window.visual, ww, wh)
    return cs, ww, wh, true  -- true = we created it, we must destroy it
end

local function rounded_rect(cr, x, y, w, h, r)
    r = math.min(r, w / 2, h / 2)
    cairo_new_sub_path(cr)
    cairo_arc(cr, x + w - r, y + r,     r, -math.pi / 2, 0)
    cairo_arc(cr, x + w - r, y + h - r, r, 0, math.pi / 2)
    cairo_arc(cr, x + r,     y + h - r, r, math.pi / 2, math.pi)
    cairo_arc(cr, x + r,     y + r,     r, math.pi, 3 * math.pi / 2)
    cairo_close_path(cr)
end

-- ---------------------------------------------------------------------
--  Image loading -- PNG via Cairo directly, SVG via the RSVG binding
--  (see BunsenLabs/conky-wiki draw_svg_file pattern), unified behind one
--  cached loader so Image/Icon draw code doesn't care which it got.
--  Cache uses `false` as an explicit "known missing, don't retry" marker
--  (batcomputer.lua's load_image_cached pattern) so a bad path only
--  prints its warning once instead of every frame.
-- ---------------------------------------------------------------------
local function load_image_cached(path)
    if path == nil or path == '' then return nil end
    local cached = IMAGE_CACHE[path]
    if cached ~= nil then
        if cached == false then return nil end
        return cached
    end

    local is_svg = path:match('%.svg$') ~= nil
    if is_svg then
        if not RSVG_OK then
            print('[conky-studio] WARNING: ' .. path .. ' is an SVG but this Conky build has no RSVG Lua binding -- skipping')
            IMAGE_CACHE[path] = false
            return nil
        end
        local ok, rh = pcall(rsvg_create_handle_from_file, path)
        if not ok or rh == nil then
            print('[conky-studio] WARNING: failed to load ' .. path .. ' -- that element will be skipped')
            IMAGE_CACHE[path] = false
            return nil
        end
        local rd = RsvgDimensionData:create()
        rsvg_handle_get_dimensions(rh, rd)
        local iw, ih = rd:get()
        local entry = { kind = 'svg', handle = rh, w = iw, h = ih }
        IMAGE_CACHE[path] = entry
        return entry
    end

    local ok, surface = pcall(cairo_image_surface_create_from_png, path)
    if not ok or surface == nil then
        print('[conky-studio] WARNING: failed to load ' .. path .. ' -- that element will be skipped')
        IMAGE_CACHE[path] = false
        return nil
    end
    local iw = cairo_image_surface_get_width(surface)
    local ih = cairo_image_surface_get_height(surface)
    local entry = { kind = 'png', surface = surface, w = iw, h = ih }
    IMAGE_CACHE[path] = entry
    return entry
end

-- Draws an already-loaded image (see load_image_cached) fit inside a
-- size x size box, aspect-correct, centered, with optional rotation
-- (degrees, clockwise) and opacity.
local function draw_image_fit(cr, img, x, y, size, rotation_deg, opacity)
    if img == nil then return end
    local scale = math.min(size / img.w, size / img.h)
    local dw, dh = img.w * scale, img.h * scale
    cairo_save(cr)
    cairo_translate(cr, x + size / 2, y + size / 2)
    if rotation_deg and rotation_deg ~= 0 then
        cairo_rotate(cr, rotation_deg * math.pi / 180)
    end
    cairo_translate(cr, -dw / 2, -dh / 2)

    if img.kind == 'svg' then
        cairo_scale(cr, scale, scale)
        cairo_push_group(cr)
        rsvg_handle_render_cairo(img.handle, cr)
        cairo_pop_group_to_source(cr)
        cairo_paint_with_alpha(cr, opacity or 1)
    else
        cairo_scale(cr, scale, scale)
        cairo_set_source_surface(cr, img.surface, 0, 0)
        cairo_paint_with_alpha(cr, opacity or 1)
    end
    cairo_restore(cr)
end

-- The slanted-trapezoid bar skin, geometry lifted directly from the
-- Skyrim theme's bar_shape_path() (measured from Tiny_Bar_2.png: full
-- width at the top edge, tapering inward toward the bottom).
local BAR_SLANT = 650 / 379
local function bar_trapezoid_path(cr, x, y, w, h)
    local inset = math.min(h * BAR_SLANT, w / 2)
    cairo_new_sub_path(cr)
    cairo_move_to(cr, x, y)
    cairo_line_to(cr, x + w, y)
    cairo_line_to(cr, x + w - inset, y + h)
    cairo_line_to(cr, x + inset, y + h)
    cairo_close_path(cr)
end

-- ---------------------------------------------------------------------
--  Battery presence check -- swept under one helper so a source node
--  bound to a desktop with no battery just reads as "unavailable"
--  rather than a fake 0%/100%.
-- ---------------------------------------------------------------------
local function battery_exists(device)
    local f = io.open('/sys/class/power_supply/' .. (device or 'BAT0') .. '/capacity', 'r')
    if f then f:close(); return true end
    return false
end

-- Hour-of-day greeting, computed natively instead of a bash lookup table
-- like greeting.sh's -- same four buckets, no external process per frame.
local function greeting_for_hour(h)
    if h == nil then return 'Hello' end
    if h >= 5 and h < 12 then return 'Good Morning' end
    if h >= 12 and h < 17 then return 'Good Afternoon' end
    if h >= 17 and h < 22 then return 'Good Evening' end
    return 'Good Night'
end

-- Conky's bundled Lua is 5.1, which has no utf8 library (that's a 5.3+
-- addition) -- this is a minimal, standard UTF-8 encoder for turning an
-- icon font's codepoint (e.g. 0xE922) into the actual character bytes.
local function utf8_encode(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + (cp % 0x40))
    elseif cp < 0x10000 then
        return string.char(
            0xE0 + math.floor(cp / 0x1000),
            0x80 + (math.floor(cp / 0x40) % 0x40),
            0x80 + (cp % 0x40))
    else
        return string.char(
            0xF0 + math.floor(cp / 0x40000),
            0x80 + (math.floor(cp / 0x1000) % 0x40),
            0x80 + (math.floor(cp / 0x40) % 0x40),
            0x80 + (cp % 0x40))
    end
end

-- Album Art (and anything else backed by a background-fetched file at a
-- FIXED path whose CONTENT changes) needs different caching than
-- load_image_cached: that one caches forever by path, which is correct
-- for a static build-time asset but wrong here, since the same path gets
-- new bytes every track change. This reloads at most once per call, and
-- callers gate calls to the stats-refresh cadence rather than every
-- frame -- see the generated draw_node_* for visual.album_art.
local _PERIODIC_IMAGE_STATE = {}
local function load_image_periodic(path, state_key)
    local prev = _PERIODIC_IMAGE_STATE[state_key]
    local mtime = nil
    local f = io.open(path, 'rb')
    if f then f:close() end
    -- Reuse the cached surface unless the file's mtime moved on --
    -- cheaper than decoding the PNG again every refresh tick when the
    -- track (and therefore the art) hasn't actually changed.
    local stat = io.popen and io.popen("stat -c %Y '" .. path .. "' 2>/dev/null")
    if stat then
        mtime = stat:read('*l')
        stat:close()
    end
    if prev and prev.mtime == mtime and prev.entry then
        return prev.entry
    end
    if IMAGE_CACHE[path] ~= nil then
        IMAGE_CACHE[path] = nil  -- force load_image_cached to actually re-read this time
    end
    local entry = load_image_cached(path)
    _PERIODIC_IMAGE_STATE[state_key] = { mtime = mtime, entry = entry }
    return entry
end


-- CorePulse -- generated by Conky Studio, do not hand-edit
local THEME_DIR = (function()
    local src = debug.getinfo(1, 'S').source:gsub('^@', '')
    return (src:match('(.*/)') or './'):gsub('/$', '')
end)()
local SCRIPTS_DIR = THEME_DIR .. '/scripts'
local IMAGES_DIR = THEME_DIR .. '/images'
local CACHE_DIR = THEME_DIR .. '/.runtime-cache'
os.execute("mkdir -p '" .. CACHE_DIR .. "'")

local CANVAS_FPS = 30
local STATS_HZ = 2.0
local STATS_EVERY = math.max(1, math.floor(CANVAS_FPS / STATS_HZ))

local frame = 0

-- ---------------------------------------------------------------------
--  Languages. Every on-screen string goes through T('English text').
--  Translations live in locale/<lang>.lua, one file per language (see
--  locale/ru.lua); the language follows the system locale (LC_ALL,
--  LC_MESSAGES, LANG) and stays English without a file. Set LANGUAGE to
--  e.g. 'en' to force one.
-- ---------------------------------------------------------------------
local LANGUAGE = 'auto'

local function detect_language()
    if LANGUAGE ~= 'auto' then return LANGUAGE end
    -- POSIX precedence: the first of these that is set decides
    for _, var in ipairs({ 'LC_ALL', 'LC_MESSAGES', 'LANG' }) do
        local v = os.getenv(var)
        if v and v ~= '' then
            return (v:match('^(%a+)') or ''):lower()
        end
    end
    return 'en'
end

local function load_language(code)
    local path = THEME_DIR .. '/locale/' .. code .. '.lua'
    local f = io.open(path, 'r')
    if not f then return {} end
    f:close()
    local ok, t = pcall(dofile, path)
    if ok and type(t) == 'table' then return t end
    print('[CorePulse] could not load ' .. path .. ': ' .. tostring(t))
    return {}
end

local LANG_STRINGS = load_language(detect_language())

local function T(s)
    return LANG_STRINGS[s] or s
end

-- Sets the font size, shrinking it if `text` would be wider than max_w.
-- Translations run longer than English, so the few labels that sit in
-- tight spots use this instead of cairo_set_font_size().
local function fit_font_size(cr, text, size, max_w)
    cairo_set_font_size(cr, size)
    local ext = cairo_text_extents_t:create()
    cairo_text_extents(cr, text, ext)
    if ext.x_advance > max_w then
        cairo_set_font_size(cr, size * max_w / ext.x_advance)
    end
end

local function refresh_sources()
    CACHE_KV['weather'] = nil
    SRC['n_2e20697b'] = safe_number('${cpu}', SRC['n_2e20697b'] or 0)
    if CACHE_KV['weather'] == nil then CACHE_KV['weather'] = read_kv_cache(CACHE_DIR .. '/weather.cache') end
    SRC['n_610afd31'] = (tonumber(CACHE_KV['weather'].temp_f) or SRC['n_610afd31'] or 0)
    SRC['n_81cabaad'] = safe_number('${execi 2 ' .. SCRIPTS_DIR .. '/gpu_stats.sh --key gpu_temp}', SRC['n_81cabaad'] or 0)
    SRC['n_9135f8b9'] = safe_number('${memperc}', SRC['n_9135f8b9'] or 0)
    SRC['n_95961b1f'] = safe_number('${execi 2 ' .. SCRIPTS_DIR .. '/gpu_stats.sh --key gpu_util}', SRC['n_95961b1f'] or 0)
    if CACHE_KV['weather'] == nil then CACHE_KV['weather'] = read_kv_cache(CACHE_DIR .. '/weather.cache') end
    SRC['n_b94ea765'] = (CACHE_KV['weather'].condition or '')
    SRC['n_b9c2b39d'] = safe_number('${fs_used_perc /}', SRC['n_b9c2b39d'] or 0)
    SRC['n_c15a32f3'] = safe_number('${execi 3 ' .. SCRIPTS_DIR .. '/fan_sensors.sh --key fan_rpm}', SRC['n_c15a32f3'] or 0)
end


local function draw_node_n_c9fcb902(cr, W, H)
    local raw = 10000.0
    local pct = clamp((raw - (0.0)) / ((100.0) - (0.0)), 0, 1)
    local alpha_mul = 1

    local gap = 2
    local seg_w, seg_h
    if 'vertical' == 'horizontal' then
        seg_w = (2163 - gap * (680 - 1)) / 680
        seg_h = 1236
    else
        seg_w = 2163
        seg_h = (1236 - gap * (680 - 1)) / 680
    end
    local lit = math.floor(pct * 680 + 0.5)
    for i = 0, 680 - 1 do
        local sx, sy
        if 'vertical' == 'horizontal' then
            sx, sy = -53 + i * (seg_w + gap), 0
        else
            sx, sy = -53, 0 + 1236 - seg_h - i * (seg_h + gap)
        end
        if i < lit then
    cairo_set_source_rgba(cr, 0.3098, 0.8196, 0.7725, alpha_mul)
        else
            cairo_set_source_rgba(cr, 0.2, 0.1922, 0.2275, 0.6)
        end
        cairo_rectangle(cr, sx, sy, seg_w, seg_h)
        cairo_fill(cr)
        if i < lit then

        end
    end
end

local function draw_node_n_c9db7538(cr, W, H)
    local raw = (SRC['n_9135f8b9'] or 50.0)
    local pct = clamp((raw - (0.0)) / ((100.0) - (0.0)), 0, 1)
    local alpha_mul = 1

    local gap = 2
    local seg_w, seg_h
    if 'horizontal' == 'horizontal' then
        seg_w = (220 - gap * (22 - 1)) / 22
        seg_h = 18
    else
        seg_w = 220
        seg_h = (18 - gap * (22 - 1)) / 22
    end
    local lit = math.floor(pct * 22 + 0.5)
    for i = 0, 22 - 1 do
        local sx, sy
        if 'horizontal' == 'horizontal' then
            sx, sy = 20 + i * (seg_w + gap), 230
        else
            sx, sy = 20, 230 + 18 - seg_h - i * (seg_h + gap)
        end
        if i < lit then
    local _gx = (20) + (220) / 2
    local _gy = (230) + (18) / 2
    local _glen = math.max((220), (18)) / 2
    local _ga = math.rad(68.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, alpha_mul)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.1412, 0.2392, 0.2902, alpha_mul)
    cairo_set_source(cr, _grad)
        else
            cairo_set_source_rgba(cr, 0.2, 0.1922, 0.2275, 0.6)
        end
        cairo_rectangle(cr, sx, sy, seg_w, seg_h)
        cairo_fill(cr)
        if i < lit then
    if _grad then cairo_pattern_destroy(_grad) end
        end
    end
end

local function draw_node_n_c300d5e1(cr, W, H)
    local raw = (SRC['n_b9c2b39d'] or 50.0)
    local pct = clamp((raw - (0.0)) / ((100.0) - (0.0)), 0, 1)
    local alpha_mul = 1

    local gap = 2
    local seg_w, seg_h
    if 'horizontal' == 'horizontal' then
        seg_w = (220 - gap * (22 - 1)) / 22
        seg_h = 18
    else
        seg_w = 220
        seg_h = (18 - gap * (22 - 1)) / 22
    end
    local lit = math.floor(pct * 22 + 0.5)
    for i = 0, 22 - 1 do
        local sx, sy
        if 'horizontal' == 'horizontal' then
            sx, sy = 20 + i * (seg_w + gap), 260
        else
            sx, sy = 20, 260 + 18 - seg_h - i * (seg_h + gap)
        end
        if i < lit then
    local _gx = (20) + (220) / 2
    local _gy = (260) + (18) / 2
    local _glen = math.max((220), (18)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, alpha_mul)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, alpha_mul)
    cairo_set_source(cr, _grad)
        else
            cairo_set_source_rgba(cr, 0.2, 0.1922, 0.2275, 0.6)
        end
        cairo_rectangle(cr, sx, sy, seg_w, seg_h)
        cairo_fill(cr)
        if i < lit then
    if _grad then cairo_pattern_destroy(_grad) end
        end
    end
end

local function draw_node_n_a7ff31bd(cr, W, H)
    local raw = (SRC['n_95961b1f'] or 50.0)
    local pct = clamp((raw - (0.0)) / ((100.0) - (0.0)), 0, 1)
    local alpha_mul = 1

    local gap = 2
    local seg_w, seg_h
    if 'horizontal' == 'horizontal' then
        seg_w = (220 - gap * (22 - 1)) / 22
        seg_h = 18
    else
        seg_w = 220
        seg_h = (18 - gap * (22 - 1)) / 22
    end
    local lit = math.floor(pct * 22 + 0.5)
    for i = 0, 22 - 1 do
        local sx, sy
        if 'horizontal' == 'horizontal' then
            sx, sy = 20 + i * (seg_w + gap), 200
        else
            sx, sy = 20, 200 + 18 - seg_h - i * (seg_h + gap)
        end
        if i < lit then
    local _gx = (20) + (220) / 2
    local _gy = (200) + (18) / 2
    local _glen = math.max((220), (18)) / 2
    local _ga = math.rad(253.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, alpha_mul)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, alpha_mul)
    cairo_set_source(cr, _grad)
        else
            cairo_set_source_rgba(cr, 0.2, 0.1922, 0.2275, 0.6)
        end
        cairo_rectangle(cr, sx, sy, seg_w, seg_h)
        cairo_fill(cr)
        if i < lit then
    if _grad then cairo_pattern_destroy(_grad) end
        end
    end
end

local function draw_node_n_c1c3210b(cr, W, H)
    local cx, cy, r = 960, 540, 96
    local vmin, vmax = 0.0, 2700.0
    local raw = (SRC['n_c15a32f3'] or 42.0)
    if type(raw) ~= 'number' then raw = tonumber(raw) or 0 end
    local load = 0
    if vmax > vmin then
        load = math.max(0, math.min(100, (raw - vmin) / (vmax - vmin) * 100))
    end
    local critical = load >= 90.0
    local pulse_on = true
    local t = wall_clock()
    local angle_slow = (t * 12.0) % 360
    local angle_fast = (t * -27.0) % 360
    local pulse = (math.sin(t * 2) + 1) / 2

    -- outer dashed ring
    do
        local n_dashes, dash_deg, thickness = 40, 4, 2
        local step = 360 / n_dashes
        for i = 0, n_dashes - 1 do
            local s = i * step + angle_slow
            cairo_new_path(cr)
            cairo_arc(cr, cx, cy, r + 26, math.rad(s - 90), math.rad(s + dash_deg - 90))
            cairo_set_line_width(cr, thickness)
            cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
            cairo_set_source_rgba(cr, 0.0588, 0.7176, 0.6784, 0.5)
            cairo_stroke(cr)
        end
    end

    -- inner dashed ring (counter-rotating)
    do
        local n_dashes, dash_deg, thickness = 60, 2, 1.5
        local step = 360 / n_dashes
        for i = 0, n_dashes - 1 do
            local s = i * step + angle_fast
            cairo_new_path(cr)
            cairo_arc(cr, cx, cy, r + 14, math.rad(s - 90), math.rad(s + dash_deg - 90))
            cairo_set_line_width(cr, thickness)
            cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
            cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 0.35)
            cairo_stroke(cr)
        end
    end

    -- solid track
    cairo_new_path(cr)
    cairo_arc(cr, cx, cy, r, 0, 2 * math.pi)
    cairo_set_line_width(cr, 2)
    cairo_set_source_rgba(cr, 0.0588, 0.7176, 0.6784, 0.6)
    cairo_stroke(cr)

    -- tick marks
    do
        local n_ticks, long_every = 60, 5
        for i = 0, n_ticks - 1 do
            local deg = i * (360 / n_ticks)
            local rad = math.rad(deg - 90)
            local is_long = (i % long_every == 0)
            local len = is_long and 14 or 6
            local x1 = cx + math.cos(rad) * r
            local y1 = cy + math.sin(rad) * r
            local x2 = cx + math.cos(rad) * (r - len)
            local y2 = cy + math.sin(rad) * (r - len)
            cairo_new_path(cr)
            cairo_move_to(cr, x1, y1)
            cairo_line_to(cr, x2, y2)
            cairo_set_line_width(cr, is_long and 2 or 1)
            cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, is_long and 0.85 or 0.35)
            cairo_stroke(cr)
        end
    end

    -- value arc
    do
        local alpha = (critical and pulse_on) and (0.6 + pulse * 0.4) or 0.95
        cairo_new_path(cr)
        cairo_arc(cr, cx, cy, r - 20, math.rad(-90), math.rad((load / 100) * 360 - 90))
        cairo_set_line_width(cr, 6)
        cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
        if critical then
            cairo_set_source_rgba(cr, 1.0, 0.2314, 0.2314, alpha)
            cairo_stroke(cr)
        else
    local _gx = (864) + (192) / 2
    local _gy = (444) + (192) / 2
    local _glen = math.max((192), (192)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.149, 0.9922, 0.9451, alpha)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, alpha)
    cairo_set_source(cr, _grad)
            cairo_stroke(cr)
    if _grad then cairo_pattern_destroy(_grad) end
        end
    end

    -- three orbiting accent dots
    for i = 0, 2 do
        local a = math.rad(angle_slow + i * 120)
        local ox = cx + math.cos(a) * (r + 26)
        local oy = cy + math.sin(a) * (r + 26)
        cairo_set_source_rgba(cr, 1.0, 0.8118, 0.3608, 0.9)
        cairo_new_path(cr)
        cairo_arc(cr, ox, oy, 3, 0, 2 * math.pi)
        cairo_fill(cr)
    end

    do
        local num = string.format(T('%.0fRPM'), raw)
        local cr_, cg_, cb_ = 0.149, 0.9922, 0.9451
        if critical then cr_, cg_, cb_ = 1.0, 0.2314, 0.2314 end
        cairo_select_font_face(cr, 'Arial Black', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD)
        fit_font_size(cr, num, 28, 160)
        cairo_set_source_rgba(cr, cr_, cg_, cb_, 1)
        local ext = cairo_text_extents_t:create()
        cairo_text_extents(cr, num, ext)
        cairo_move_to(cr, 960 - ext.width / 2 - ext.x_bearing, 540 - 4)
        cairo_show_text(cr, num)
        cairo_select_font_face(cr, 'Arial Black', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
        local lab = T('COOLANT')
        fit_font_size(cr, lab, 22, 140)
        cairo_set_source_rgba(cr, 0.0588, 0.7176, 0.6784, 0.85)
        cairo_text_extents(cr, lab, ext)
        cairo_move_to(cr, 960 - ext.width / 2 - ext.x_bearing, 540 + 26)
        cairo_show_text(cr, lab)
    end

end

local function draw_node_n_30c39865(cr, W, H)
    local blen = math.min(20, 1885 / 2, 1050 / 2)
        cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 0.6)
    cairo_set_line_width(cr, 2.0)
    cairo_new_path(cr)
    cairo_move_to(cr, 20, 20 + blen); cairo_line_to(cr, 20, 20); cairo_line_to(cr, 20 + blen, 20)
    cairo_move_to(cr, 20 + 1885 - blen, 20); cairo_line_to(cr, 20 + 1885, 20); cairo_line_to(cr, 20 + 1885, 20 + blen)
    cairo_move_to(cr, 20, 20 + 1050 - blen); cairo_line_to(cr, 20, 20 + 1050); cairo_line_to(cr, 20 + blen, 20 + 1050)
    cairo_move_to(cr, 20 + 1885 - blen, 20 + 1050); cairo_line_to(cr, 20 + 1885, 20 + 1050); cairo_line_to(cr, 20 + 1885, 20 + 1050 - blen)
    cairo_stroke(cr)

end

local function draw_node_n_8ae4f7f0(cr, W, H)
    local cx, cy, r = 960, 820, 68
    local rings = math.max(1, 3)
    local trail = math.max(4, 24)
    local speed = 90.0
    local n_blips = math.max(0, 3)
    local seed = 1

    for i = 1, rings do
        local rr = r * i / rings
        cairo_new_path(cr)
        cairo_arc(cr, cx, cy, rr, 0, 2 * math.pi)
        cairo_set_line_width(cr, 1)
        cairo_set_source_rgba(cr, 0.6902, 1.0, 1.0, 0.25)
        cairo_stroke(cr)
    end

    cairo_set_source_rgba(cr, 0.6902, 1.0, 1.0, 0.25)
    cairo_set_line_width(cr, 1)
    cairo_new_path(cr); cairo_move_to(cr, 960 - 68, 820); cairo_line_to(cr, 960 + 68, 820); cairo_stroke(cr)
    cairo_new_path(cr); cairo_move_to(cr, 960, 820 - 68); cairo_line_to(cr, 960, 820 + 68); cairo_stroke(cr)

    local sweep = (wall_clock() * speed) % 360
    for i = 0, trail - 1 do
        local a = math.rad(sweep - i * 2 - 90)
        local alpha = (1 - i / trail) * 0.5
        cairo_set_source_rgba(cr, 0.6902, 1.0, 1.0, alpha)
        cairo_set_line_width(cr, 2)
        cairo_new_path(cr)
        cairo_move_to(cr, cx, cy)
        cairo_line_to(cr, cx + math.cos(a) * r, cy + math.sin(a) * r)
        cairo_stroke(cr)
    end

    for b = 1, n_blips do
        local deg = ((seed * 37 + b * 97) % 360)
        local rr = 0.25 + ((seed * 13 + b * 41) % 70) / 100
        local diff = math.abs(((sweep - deg + 180) % 360) - 180)
        local flare = math.max(0, 1 - diff / 30)
        local a = math.rad(deg - 90)
        local bx = cx + math.cos(a) * r * rr
        local by = cy + math.sin(a) * r * rr
        cairo_set_source_rgba(cr, 1.0, 0.8118, 0.3608, 0.4 + flare * 0.6)
        cairo_new_path(cr)
        cairo_arc(cr, bx, by, 2.5 + flare * 3, 0, 2 * math.pi)
        cairo_fill(cr)
    end
end
local function draw_node_n_b790ec43(cr, W, H)
    cairo_rectangle(cr, 1550, 45, 320, 180)
    local _gx = (1550) + (320) / 2
    local _gy = (45) + (180) / 2
    local _glen = math.max((320), (180)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.102, 0.1333, 0.1725, 1.0)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.2392, 0.4353, 0.3804, 1.0)
    cairo_set_source(cr, _grad)
    cairo_fill_preserve(cr)
    if _grad then cairo_pattern_destroy(_grad) end
    cairo_set_line_width(cr, 1.5)
    cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 1.0)
    cairo_stroke(cr)
end

local function draw_node_n_3a3c0b8a(cr, W, H)
    local raw = (SRC['n_610afd31'] or 'Label')
    local text
    if type(raw) == 'number' then
        text = string.format('%.0f', raw)
    else
        text = tostring(raw)
    end
    text = '' .. text .. T('°F')
    cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, 41)
    local tx = 1580
    if 'left' ~= 'left' then
        local ext = cairo_text_extents_t:create()
        cairo_text_extents(cr, text, ext)
        if 'left' == 'center' then tx = 1580 - ext.width / 2 end
        if 'left' == 'right' then tx = 1580 - ext.width end
    end
        cairo_set_source_rgba(cr, 0.149, 0.9608, 0.9137, 1)
        cairo_move_to(cr, tx, 200)
        cairo_show_text(cr, text)
end

local function draw_node_n_80d0fa23(cr, W, H)
    local raw = (SRC['n_b94ea765'] or 'Label')
    local text
    if type(raw) == 'number' then
        text = string.format('%.0f', raw)
    else
        text = tostring(raw)
    end
    text = '' .. text .. ''
    cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    fit_font_size(cr, text, 28, 110)   -- the analog clock starts ~120 px to the right
    local tx = 1585
    if 'left' ~= 'left' then
        local ext = cairo_text_extents_t:create()
        cairo_text_extents(cr, text, ext)
        if 'left' == 'center' then tx = 1585 - ext.width / 2 end
        if 'left' == 'right' then tx = 1585 - ext.width end
    end
        cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 1)
        cairo_move_to(cr, tx, 90)
        cairo_show_text(cr, text)
end

local function draw_node_n_5f3353c4(cr, W, H)

    local od = os.date('*t')
    local hour = od.hour % 12
    local minute = od.min
    local sec = od.sec
    local sec_f = sec
    if true then
        local st = STATE['analog_clock_n_5f3353c4']
        local w = wall_clock()
        if st == nil or st.sec ~= sec then
            st = { sec = sec, t0 = w }
            STATE['analog_clock_n_5f3353c4'] = st
        end
        sec_f = sec + math.min(0.999, math.max(0, w - st.t0))
    end

    -- face fill
    cairo_new_path(cr)
    cairo_arc(cr, 1770, 135, 80, 0, 2 * math.pi)
        local _gx = (1690) + (160) / 2
    local _gy = (55) + (160) / 2
    local _glen = math.max((160), (160)) / 2
    local _ga = math.rad(175.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.2392, 0.4353, 0.3804, 1)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, 1)
    cairo_set_source(cr, _grad)
    cairo_fill(cr)
        if _grad then cairo_pattern_destroy(_grad) end

    -- rim
    cairo_new_path(cr)
    cairo_arc(cr, 1770, 135, 80, 0, 2 * math.pi)
    cairo_set_line_width(cr, 2.0)
    cairo_set_source_rgba(cr, 0.0588, 0.7176, 0.6784, 0.9)
    cairo_stroke(cr)

    -- hour ticks
    for i = 0, 11 do
        local a = math.rad(i * 30 - 90)
        local x1 = 1770 + math.cos(a) * (80 - 4)
        local y1 = 135 + math.sin(a) * (80 - 4)
        local x2 = 1770 + math.cos(a) * (80 - 16)
        local y2 = 135 + math.sin(a) * (80 - 16)
        cairo_new_path(cr)
        cairo_move_to(cr, x1, y1)
        cairo_line_to(cr, x2, y2)
        cairo_set_line_width(cr, 2.5)
        cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 0.9)
        cairo_stroke(cr)
    end

    for i = 0, 59 do
        if i % 5 ~= 0 then
            local a = math.rad(i * 6 - 90)
            local x1 = 1770 + math.cos(a) * (80 - 4)
            local y1 = 135 + math.sin(a) * (80 - 4)
            local x2 = 1770 + math.cos(a) * (80 - 10)
            local y2 = 135 + math.sin(a) * (80 - 10)
            cairo_new_path(cr)
            cairo_move_to(cr, x1, y1)
            cairo_line_to(cr, x2, y2)
            cairo_set_line_width(cr, 1)
            cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 0.35)
            cairo_stroke(cr)
        end
    end


    cairo_select_font_face(cr, 'Share Tech Mono', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, 14)
    cairo_set_source_rgba(cr, 0.3725, 0.8471, 0.8078, 0.95)
    for h = 1, 12 do
        local a = math.rad(h * 30 - 90)
        local tx = 1770 + math.cos(a) * (80 * 0.72)
        local ty = 135 + math.sin(a) * (80 * 0.72)
        local label = tostring(h)
        local ext = cairo_text_extents_t:create()
        cairo_text_extents(cr, label, ext)
        cairo_move_to(cr, tx - ext.width / 2 - ext.x_bearing, ty + ext.height / 2)
        cairo_show_text(cr, label)
    end


    -- hour hand
    do
        local a = math.rad((hour + minute / 60 + sec_f / 3600) * 30 - 90)
        local len = 80 * 0.5
        cairo_new_path(cr)
        cairo_move_to(cr, 1770, 135)
        cairo_line_to(cr, 1770 + math.cos(a) * len, 135 + math.sin(a) * len)
        cairo_set_line_width(cr, 4)
        cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
        cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 0.95)
        cairo_stroke(cr)
    end

    -- minute hand
    do
        local a = math.rad((minute + sec_f / 60) * 6 - 90)
        local len = 80 * 0.72
        cairo_new_path(cr)
        cairo_move_to(cr, 1770, 135)
        cairo_line_to(cr, 1770 + math.cos(a) * len, 135 + math.sin(a) * len)
        cairo_set_line_width(cr, 2.5)
        cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
        cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 0.95)
        cairo_stroke(cr)
    end

    do
        local a = math.rad((sec_f * 6) - 90)
        local len = 80 * 0.82
        cairo_new_path(cr)
        cairo_move_to(cr, 1770 - math.cos(a) * (80 * 0.12), 135 - math.sin(a) * (80 * 0.12))
        cairo_line_to(cr, 1770 + math.cos(a) * len, 135 + math.sin(a) * len)
        cairo_set_line_width(cr, 1.5)
        cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND)
        cairo_set_source_rgba(cr, 1.0, 0.1922, 0.1922, 0.95)
        cairo_stroke(cr)
    end


    -- centre hub
    cairo_new_path(cr)
    cairo_arc(cr, 1770, 135, 4, 0, 2 * math.pi)
    cairo_set_source_rgba(cr, 0.1529, 0.8078, 0.7725, 1)
    cairo_fill(cr)

end
local function draw_node_n_1ce02db7(cr, W, H)
    cairo_rectangle(cr, 1550, 285, 320, 130)
    local _gx = (1550) + (320) / 2
    local _gy = (285) + (130) / 2
    local _glen = math.max((320), (130)) / 2
    local _ga = math.rad(-15.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.102, 0.1333, 0.1725, 1.0)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.2392, 0.4353, 0.3804, 1.0)
    cairo_set_source(cr, _grad)
    cairo_fill_preserve(cr)
    if _grad then cairo_pattern_destroy(_grad) end
    cairo_set_line_width(cr, 1.5)
    cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 1.0)
    cairo_stroke(cr)
end
local function draw_node_n_8a68bc8d(cr, W, H)
    cairo_rectangle(cr, 1550, 450, 320, 145)
    local _gx = (1550) + (320) / 2
    local _gy = (450) + (145) / 2
    local _glen = math.max((320), (145)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.102, 0.1333, 0.1725, 1.0)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.2392, 0.4353, 0.3804, 1.0)
    cairo_set_source(cr, _grad)
    cairo_fill_preserve(cr)
    if _grad then cairo_pattern_destroy(_grad) end
    cairo_set_line_width(cr, 1.5)
    cairo_set_source_rgba(cr, 0.302, 0.9922, 0.9686, 1.0)
    cairo_stroke(cr)
end

local function draw_node_n_ccc83a35(cr, W, H)
    local SYNODIC = 29.530588853
    local KNOWN_NEW = 2451549.5
    local NAMES = {'New Moon','Waxing Crescent','First Quarter','Waxing Gibbous',
                   'Full Moon','Waning Gibbous','Last Quarter','Waning Crescent'}
    local jd = os.time() / 86400 + 2440587.5
    local phase = ((jd - KNOWN_NEW) / SYNODIC) % 1
    if phase < 0 then phase = phase + 1 end
    local name = T(NAMES[(math.floor(phase * 8 + 0.5) % 8) + 1])
    local illum = (1 - math.cos(phase * 2 * math.pi)) / 2 * 100
    local days_to_full = ((0.5 - phase) % 1) * SYNODIC
    local days_to_new  = ((1.0 - phase) % 1) * SYNODIC
    local next_event, next_days
    if days_to_full <= days_to_new then
        next_event, next_days = 'FULL IN %dD', days_to_full
    else
        next_event, next_days = 'NEW IN %dD', days_to_new
    end

    do
        local content_w = 36 * 2 + (26 + 160)
        local content_h = math.max(36 * 2, 56)
        local bx = 1620 - 36 - 12
        local by = 350 - content_h / 2 - 12
        local bw = content_w + 12 * 2
        local bh = content_h + 12 * 2
        local blen = math.min(18, bw / 2, bh / 2)
        cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 0.6)
        cairo_set_line_width(cr, 2.0)
        cairo_new_path(cr)
        cairo_move_to(cr, bx, by + blen); cairo_line_to(cr, bx, by); cairo_line_to(cr, bx + blen, by)
        cairo_move_to(cr, bx + bw - blen, by); cairo_line_to(cr, bx + bw, by); cairo_line_to(cr, bx + bw, by + blen)
        cairo_move_to(cr, bx, by + bh - blen); cairo_line_to(cr, bx, by + bh); cairo_line_to(cr, bx + blen, by + bh)
        cairo_move_to(cr, bx + bw - blen, by + bh); cairo_line_to(cr, bx + bw, by + bh); cairo_line_to(cr, bx + bw, by + bh - blen)
        cairo_stroke(cr)
    end

    cairo_new_path(cr)
    cairo_arc(cr, 1620, 350, 36, 0, 2 * math.pi)
    cairo_set_source_rgba(cr, 0.0392, 0.1333, 0.149, 1)
    cairo_fill(cr)
    local gamma = -math.cos(phase * 2 * math.pi)
    local waxing = phase < 0.5
    if false then waxing = not waxing end
    cairo_save(cr)
    cairo_new_path(cr)
    if waxing then
        cairo_arc(cr, 1620, 350, 36, -math.pi / 2, math.pi / 2)
    else
        cairo_arc(cr, 1620, 350, 36, math.pi / 2, 3 * math.pi / 2)
    end
    cairo_translate(cr, 1620, 350)
    cairo_scale(cr, gamma, 1)
    cairo_translate(cr, -1620, -350)
    if waxing then
        cairo_arc(cr, 1620, 350, 36, math.pi / 2, 3 * math.pi / 2)
    else
        cairo_arc(cr, 1620, 350, 36, -math.pi / 2, math.pi / 2)
    end
    cairo_close_path(cr)
    local _gx = (1584) + (72) / 2
    local _gy = (314) + (72) / 2
    local _glen = math.max((72), (72)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.149, 0.9922, 0.9451, 1)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, 1)
    cairo_set_source(cr, _grad)
    cairo_fill(cr)
    if _grad then cairo_pattern_destroy(_grad) end
    cairo_restore(cr)
    cairo_new_path(cr)
    cairo_arc(cr, 1620, 350, 36, 0, 2 * math.pi)
    cairo_set_source_rgba(cr, 0.0588, 0.7176, 0.6784, 0.6)
    cairo_set_line_width(cr, 1)
    cairo_stroke(cr)

    local text_x = 1620 + 36 + 26
    cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD)
    cairo_set_font_size(cr, 15)
    cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 1)
    cairo_move_to(cr, text_x, 350 - 14)
    cairo_show_text(cr, name)
    cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, 12)
    cairo_set_source_rgba(cr, 0.3725, 0.8471, 0.8078, 0.9)
    cairo_move_to(cr, text_x, 350 + 6)
    cairo_show_text(cr, string.format(T('%d%% ILLUMINATED'), math.floor(illum + 0.5)))
    cairo_move_to(cr, text_x, 350 + 24)
    cairo_show_text(cr, string.format(T(next_event), math.floor(next_days + 0.5)))

end

local function draw_node_n_5721b3ad(cr, W, H)
    local category = tostring('clear')
    local r = (28) / 2
    cairo_save(cr)
    cairo_translate(cr, 1620, 115)

    if category == 'clear' or category == 'hot' then
        if category == 'hot' then cairo_set_source_rgba(cr, 0.75, 0.30, 0.10, 1)
        else cairo_set_source_rgba(cr, 0.7882, 0.6353, 0.1529, 1) end
        for i = 0, 7 do
            local a = i * math.pi / 4
            cairo_move_to(cr, math.cos(a) * r * 0.55, math.sin(a) * r * 0.55)
            cairo_line_to(cr, math.cos(a) * r, math.sin(a) * r)
            cairo_set_line_width(cr, 1.6)
            cairo_stroke(cr)
        end
        cairo_new_sub_path(cr)
        cairo_arc(cr, 0, 0, r * 0.5, 0, 2 * math.pi)
        cairo_fill(cr)
    elseif category == 'cloud' or category == 'overcast' then
    local _gx = (-r) + (r*2) / 2
    local _gy = (-r) + (r*2) / 2
    local _glen = math.max((r*2), (r*2)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.7216, 0.6588, 0.5333, 1)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, 1)
    cairo_set_source(cr, _grad)
        cairo_new_sub_path(cr); cairo_arc(cr, -r*0.35, r*0.15, r*0.42, 0, 2*math.pi)
        cairo_new_sub_path(cr); cairo_arc(cr,  r*0.15, -r*0.05, r*0.5, 0, 2*math.pi)
        cairo_new_sub_path(cr); cairo_arc(cr,  r*0.5,  r*0.2, r*0.32, 0, 2*math.pi)
        cairo_fill(cr)
    if _grad then cairo_pattern_destroy(_grad) end
    elseif category == 'rain' or category == 'storm' then
    local _gx = (-r) + (r*2) / 2
    local _gy = (-r) + (r*2) / 2
    local _glen = math.max((r*2), (r*2)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.7216, 0.6588, 0.5333, 1)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, 1)
    cairo_set_source(cr, _grad)
        cairo_new_sub_path(cr); cairo_arc(cr, -r*0.2, -r*0.1, r*0.5, 0, 2*math.pi)
        cairo_new_sub_path(cr); cairo_arc(cr,  r*0.3, -r*0.15, r*0.35, 0, 2*math.pi)
        cairo_fill(cr)
    if _grad then cairo_pattern_destroy(_grad) end
        cairo_set_source_rgba(cr, 0.20, 0.30, 0.45, 1)
        cairo_set_line_width(cr, 1.6)
        for _, dx in ipairs({-r*0.3, 0, r*0.35}) do
            cairo_move_to(cr, dx, r*0.35)
            cairo_line_to(cr, dx - r*0.12, r*0.85)
            cairo_stroke(cr)
        end
        if category == 'storm' then
            cairo_set_source_rgba(cr, 0.55, 0.42, 0.10, 1)
            cairo_move_to(cr, r*0.05, r*0.3)
            cairo_line_to(cr, -r*0.15, r*0.7)
            cairo_line_to(cr, r*0.05, r*0.7)
            cairo_line_to(cr, -r*0.1, r*1.05)
            cairo_stroke(cr)
        end
    elseif category == 'snow' or category == 'cold' then
        cairo_set_source_rgba(cr, 0.30, 0.42, 0.55, 1)
        cairo_set_line_width(cr, 1.6)
        for i = 0, 2 do
            local a = i * math.pi / 3
            cairo_move_to(cr, -math.cos(a)*r*0.8, -math.sin(a)*r*0.8)
            cairo_line_to(cr,  math.cos(a)*r*0.8,  math.sin(a)*r*0.8)
            cairo_stroke(cr)
        end
    elseif category == 'fog' then
    local _gx = (-r) + (r*2) / 2
    local _gy = (-r) + (r*2) / 2
    local _glen = math.max((r*2), (r*2)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.7216, 0.6588, 0.5333, 0.9)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, 0.9)
    cairo_set_source(cr, _grad)
        cairo_set_line_width(cr, 2)
        for i, dy in ipairs({-r*0.4, 0, r*0.4}) do
            cairo_move_to(cr, -r*0.75, dy)
            cairo_line_to(cr,  r*0.75, dy)
            cairo_stroke(cr)
        end
    if _grad then cairo_pattern_destroy(_grad) end
    elseif category == 'wind' then
    local _gx = (-r) + (r*2) / 2
    local _gy = (-r) + (r*2) / 2
    local _glen = math.max((r*2), (r*2)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.7216, 0.6588, 0.5333, 1)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, 1)
    cairo_set_source(cr, _grad)
        cairo_set_line_width(cr, 1.8)
        for i, dy in ipairs({-r*0.35, r*0, r*0.35}) do
            cairo_move_to(cr, -r*0.8, dy)
            cairo_line_to(cr, r*0.5 - (i%2)*r*0.2, dy)
            cairo_line_to(cr, r*0.7 - (i%2)*r*0.2, dy - r*0.18)
            cairo_stroke(cr)
        end
    if _grad then cairo_pattern_destroy(_grad) end
    elseif category == 'dust' then
        cairo_set_source_rgba(cr, 0.55, 0.42, 0.20, 1)
        for _, pt in ipairs({{-r*0.4,-r*0.2},{r*0.1,-r*0.4},{r*0.4,r*0.1},{-r*0.1,r*0.4}}) do
            cairo_new_sub_path(cr)
            cairo_arc(cr, pt[1], pt[2], r*0.14, 0, 2*math.pi)
            cairo_fill(cr)
        end
    else
        cairo_set_source_rgba(cr, 0.7882, 0.6353, 0.1529, 1)
        cairo_move_to(cr, 0, -r); cairo_line_to(cr, r, 0)
        cairo_line_to(cr, 0, r); cairo_line_to(cr, -r, 0)
        cairo_close_path(cr)
        cairo_set_line_width(cr, 1.6)
        cairo_stroke(cr)
    end

    cairo_restore(cr)
end

local function draw_node_n_b6a48680(cr, W, H)
    local hist = HIST['n_b6a48680']
    if hist == nil or #hist < 2 then return end
    cairo_set_source_rgba(cr, 0.2, 0.1922, 0.2275, 0.6)
    cairo_rectangle(cr, 20, 290, 200, 60)
    cairo_stroke(cr)
    cairo_new_path(cr)
    local n = #hist
    for i = 1, n do
        local v = clamp((hist[i] - (0.0)) / ((100.0) - (0.0)), 0, 1)
        local px = 20 + (i - 1) / (n - 1) * 200
        local py = 290 + 60 - v * 60
        if i == 1 then cairo_move_to(cr, px, py) else cairo_line_to(cr, px, py) end
    end

    cairo_line_to(cr, 20 + 200, 290 + 60)
    cairo_line_to(cr, 20, 290 + 60)
    cairo_close_path(cr)
    local _gx = (20) + (200) / 2
    local _gy = (290) + (60) / 2
    local _glen = math.max((200), (60)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, 0.25)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, 0.25)
    cairo_set_source(cr, _grad)
    cairo_fill_preserve(cr)
    if _grad then cairo_pattern_destroy(_grad) end
    local _gx = (20) + (200) / 2
    local _gy = (290) + (60) / 2
    local _glen = math.max((200), (60)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, 1)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, 1)
    cairo_set_source(cr, _grad)
    cairo_set_line_width(cr, 2)
    cairo_stroke(cr)
    if _grad then cairo_pattern_destroy(_grad) end
end

local function draw_node_n_5e36614f(cr, W, H)
    local layers = math.max(1, 4)
    local spread = 0.35
    local pulse = (math.sin(wall_clock() * 0.5 * 2 * math.pi) + 1) / 2
    local a_min, a_max = 0.15, 0.55
    local trig = 0.0
    if type(trig) ~= 'number' then trig = tonumber(trig) or 0 end
    local active = 1
    -- Unwired trigger defaults to 0; treat "no real trigger use" as always on when threshold unused.
    -- Gate only when trigger is bound or user raised default meaningfully—always-on if below gate unused:
    if 'above' == 'above' then
        if trig > 0 or 80.0 < 1000 then
            active = (trig >= 80.0) and 1 or 0
        end
    else
        active = (trig <= 80.0) and 1 or 0
    end
    -- Simpler reliable gate: if trigger edge exists, apply threshold; codegen always has a number.
    -- Prefer: always pulse unless trigger is wired and fails test.
    do
        local edge_gated = false
        -- resolved constant 0.0 means typical unwired default → always on
        if math.abs(trig - 0.0) > 1e-6 or 80.0 ~= 80.0 then
            edge_gated = true
        end
        if edge_gated then
            if 'above' == 'above' then active = (trig >= 80.0) and 1 or 0
            else active = (trig <= 80.0) and 1 or 0 end
        else
            active = 1
        end
    end

    if active < 1 then return end

    local mode = 'image'

    if mode == 'image' then

    local img = load_image_cached(IMAGES_DIR .. '/map.png')
    if img ~= nil then
        local base = 118 * 2
        for i = layers, 1, -1 do
            local t = i / layers
            local scale = 1 + spread * t
            local a = (a_min + (a_max - a_min) * pulse) * (1 - t * 0.75) * active
            if a > 0.01 then
                cairo_save(cr)
                -- Tint: multiply source by glow colour via operator
                local side = base * scale
                local ix = 1720 - side / 2
                local iy = 520 - side / 2
    local _gx = (1602) + (236) / 2
    local _gy = (402) + (236) / 2
    local _glen = math.max((236), (236)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, a)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, a)
    cairo_set_source(cr, _grad)
    if _grad then cairo_pattern_destroy(_grad) end
                -- Mask-style: paint coloured rect, then use image alpha
                cairo_push_group(cr)
                draw_image_fit(cr, img, ix, iy, side, 0, 1)
                local pattern = cairo_pop_group(cr)
    local _gx = (1602) + (236) / 2
    local _gy = (402) + (236) / 2
    local _glen = math.max((236), (236)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, a)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, a)
    cairo_set_source(cr, _grad)
                cairo_mask(cr, pattern)
                cairo_pattern_destroy(pattern)
    if _grad then cairo_pattern_destroy(_grad) end
                cairo_restore(cr)
            end
        end
        return
    end

        -- missing image → fall through to circle
    end

    if mode == 'star' or mode == 'triangle' then
        for i = layers, 1, -1 do
            local t = i / layers
            local rad = 118 * (1 + spread * t)
            local a = (a_min + (a_max - a_min) * pulse) * (1 - t * 0.7)
            if a > 0.01 then
                if mode == 'star' then

        local n, R, r_in = 5, rad, rad * 0.4
        cairo_new_path(cr)
        for k = 0, n * 2 do
            local ang = -math.pi / 2 + k * math.pi / n
            local rr = (k % 2 == 0) and R or r_in
            local px = 1720 + math.cos(ang) * rr
            local py = 520 + math.sin(ang) * rr
            if k == 0 then cairo_move_to(cr, px, py) else cairo_line_to(cr, px, py) end
        end
        cairo_close_path(cr)

                else

        cairo_new_path(cr)
        for k = 0, 3 do
            local ang = -math.pi / 2 + k * (2 * math.pi / 3)
            local px = 1720 + math.cos(ang) * rad
            local py = 520 + math.sin(ang) * rad
            if k == 0 then cairo_move_to(cr, px, py) else cairo_line_to(cr, px, py) end
        end
        cairo_close_path(cr)

                end
                cairo_set_line_width(cr, 2 + t * 6)
    local _gx = (1602) + (236) / 2
    local _gy = (402) + (236) / 2
    local _glen = math.max((236), (236)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, a)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, a)
    cairo_set_source(cr, _grad)
                cairo_stroke(cr)
    if _grad then cairo_pattern_destroy(_grad) end
            end
        end
        return
    end

    -- circle (default)
    for i = layers, 1, -1 do
        local t = i / layers
        local rad = 118 * (1 + spread * t)
        local a = (a_min + (a_max - a_min) * pulse) * (1 - t * 0.7)
        if a > 0.01 then
            cairo_new_path(cr)
            cairo_arc(cr, 1720, 520, rad, 0, 2 * math.pi)
            cairo_set_line_width(cr, 2 + t * 5)
    local _gx = (1602) + (236) / 2
    local _gy = (402) + (236) / 2
    local _glen = math.max((236), (236)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, a)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, a)
    cairo_set_source(cr, _grad)
            cairo_stroke(cr)
    if _grad then cairo_pattern_destroy(_grad) end
        end
    end
end

local function draw_node_n_31f185e3(cr, W, H)
    local raw = T('GPU')
    local text
    if type(raw) == 'number' then
        text = string.format('%.0f', raw)
    else
        text = tostring(raw)
    end
    text = '' .. text .. ''
    cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, 16)
    local tx = 245
    if 'left' ~= 'left' then
        local ext = cairo_text_extents_t:create()
        cairo_text_extents(cr, text, ext)
        if 'left' == 'center' then tx = 245 - ext.width / 2 end
        if 'left' == 'right' then tx = 245 - ext.width end
    end
        cairo_set_source_rgba(cr, 0.3098, 0.8196, 0.7725, 1)
        cairo_move_to(cr, tx, 215)
        cairo_show_text(cr, text)
end

local function draw_node_n_5e6d502e(cr, W, H)
    local raw = T('DISK')
    local text
    if type(raw) == 'number' then
        text = string.format('%.0f', raw)
    else
        text = tostring(raw)
    end
    text = '' .. text .. ''
    cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, 16)
    local tx = 245
    if 'left' ~= 'left' then
        local ext = cairo_text_extents_t:create()
        cairo_text_extents(cr, text, ext)
        if 'left' == 'center' then tx = 245 - ext.width / 2 end
        if 'left' == 'right' then tx = 245 - ext.width end
    end
        cairo_set_source_rgba(cr, 0.3098, 0.8196, 0.7725, 1)
        cairo_move_to(cr, tx, 275)
        cairo_show_text(cr, text)
end

local function draw_node_n_14d6e95e(cr, W, H)
    local raw = T('RAM')
    local text
    if type(raw) == 'number' then
        text = string.format('%.0f', raw)
    else
        text = tostring(raw)
    end
    text = '' .. text .. ''
    cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, 16)
    local tx = 245
    if 'left' ~= 'left' then
        local ext = cairo_text_extents_t:create()
        cairo_text_extents(cr, text, ext)
        if 'left' == 'center' then tx = 245 - ext.width / 2 end
        if 'left' == 'right' then tx = 245 - ext.width end
    end
        cairo_set_source_rgba(cr, 0.3098, 0.8196, 0.7725, 1)
        cairo_move_to(cr, tx, 245)
        cairo_show_text(cr, text)
end

local function draw_node_n_9248d173(cr, W, H)
    local raw = (SRC['n_2e20697b'] or 50.0)
    local pct = clamp((raw - (0.0)) / ((100.0) - (0.0)), 0, 1)
    local alpha_mul = 1

    local gap = 2
    local seg_w, seg_h
    if 'horizontal' == 'horizontal' then
        seg_w = (220 - gap * (22 - 1)) / 22
        seg_h = 18
    else
        seg_w = 220
        seg_h = (18 - gap * (22 - 1)) / 22
    end
    local lit = math.floor(pct * 22 + 0.5)
    for i = 0, 22 - 1 do
        local sx, sy
        if 'horizontal' == 'horizontal' then
            sx, sy = 20 + i * (seg_w + gap), 170
        else
            sx, sy = 20, 170 + 18 - seg_h - i * (seg_h + gap)
        end
        if i < lit then
    local _gx = (20) + (220) / 2
    local _gy = (170) + (18) / 2
    local _glen = math.max((220), (18)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, alpha_mul)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.102, 0.2275, 0.2902, alpha_mul)
    cairo_set_source(cr, _grad)
        else
            cairo_set_source_rgba(cr, 0.2, 0.1922, 0.2275, 0.6)
        end
        cairo_rectangle(cr, sx, sy, seg_w, seg_h)
        cairo_fill(cr)
        if i < lit then
    if _grad then cairo_pattern_destroy(_grad) end
        end
    end
end

local function draw_node_n_588da2af(cr, W, H)
    local raw = T('CPU')
    local text
    if type(raw) == 'number' then
        text = string.format('%.0f', raw)
    else
        text = tostring(raw)
    end
    text = '' .. text .. ''
    cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, 16)
    local tx = 245
    if 'left' ~= 'left' then
        local ext = cairo_text_extents_t:create()
        cairo_text_extents(cr, text, ext)
        if 'left' == 'center' then tx = 245 - ext.width / 2 end
        if 'left' == 'right' then tx = 245 - ext.width end
    end
        cairo_set_source_rgba(cr, 0.3098, 0.8196, 0.7725, 1)
        cairo_move_to(cr, tx, 185)
        cairo_show_text(cr, text)
end
local function draw_node_n_91fda104(cr, W, H)
    cairo_rectangle(cr, 30, 370, 275, 200)
    local _gx = (30) + (275) / 2
    local _gy = (370) + (200) / 2
    local _glen = math.max((275), (200)) / 2
    local _ga = math.rad(0.0)
    local _grad = cairo_pattern_create_linear(
      _gx - math.cos(_ga) * _glen, _gy - math.sin(_ga) * _glen,
      _gx + math.cos(_ga) * _glen, _gy + math.sin(_ga) * _glen)
    cairo_pattern_add_color_stop_rgba(_grad, 0, 0.102, 0.1333, 0.1725, 1.0)
    cairo_pattern_add_color_stop_rgba(_grad, 1, 0.2392, 0.4353, 0.3804, 1.0)
    cairo_set_source(cr, _grad)
    cairo_fill_preserve(cr)
    if _grad then cairo_pattern_destroy(_grad) end
    cairo_set_line_width(cr, 1.5)
    cairo_set_source_rgba(cr, 0.149, 0.9922, 0.9451, 1.0)
    cairo_stroke(cr)
end

local function draw_node_n_637a71ab(cr, W, H)
    local opacity = 1.0
    local cell_w, cell_h = 36, 28
    local origin_x, origin_y = 35, 350
    local od = os.date('*t')
    local year, month, today = od.year, od.month, od.day

    local MONTHS = {'January','February','March','April','May','June',
                    'July','August','September','October','November','December'}
    local WDAYS_MON = {'Mo','Tu','We','Th','Fr','Sa','Su'}
    local WDAYS_SUN = {'Su','Mo','Tu','We','Th','Fr','Sa'}
    local wdays = (true) and WDAYS_MON or WDAYS_SUN

    -- First day of this month (wday: 1=Sun .. 7=Sat)
    local first = os.date('*t', os.time({year=year, month=month, day=1}))
    local first_wday = first.wday
    -- Column index 0..6 for day 1
    local col0
    if true then
        col0 = (first_wday == 1) and 6 or (first_wday - 2)
    else
        col0 = first_wday - 1
    end

    -- Days in this month
    local next_m = month + 1
    local next_y = year
    if next_m > 12 then next_m = 1; next_y = year + 1 end
    local dim = os.date('*t', os.time({year=next_y, month=next_m, day=1}) - 86400).day

    -- Days in previous month (for outside days)
    local prev_dim = os.date('*t', os.time({year=year, month=month, day=1}) - 86400).day

    local grid_top = origin_y
    if true then
        local title = T(MONTHS[month]) .. ' ' .. tostring(year)
        cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD)
        cairo_set_font_size(cr, 16)
        cairo_set_source_rgba(cr, 0.3098, 0.8196, 0.7725, opacity)
        local ext = cairo_text_extents_t:create()
        cairo_text_extents(cr, title, ext)
        local title_x = origin_x + (7 * cell_w - ext.width) / 2 - ext.x_bearing
        cairo_move_to(cr, title_x, origin_y + 16)
        cairo_show_text(cr, title)
        grid_top = origin_y + 16 + 10
    end

    if true then
        cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
        cairo_set_font_size(cr, 11)
        cairo_set_source_rgba(cr, 1.0, 1.0, 1.0, opacity)
        for c = 0, 6 do
            local label = T(wdays[c + 1])
            local ext = cairo_text_extents_t:create()
            cairo_text_extents(cr, label, ext)
            local tx = origin_x + c * cell_w + (cell_w - ext.width) / 2 - ext.x_bearing
            local ty = grid_top + 11
            cairo_move_to(cr, tx, ty)
            cairo_show_text(cr, label)
        end
        grid_top = grid_top + 11 + 8
    end

    -- 6 rows × 7 cols
    local rows = 6
    if true then
        cairo_set_line_width(cr, 1)
        cairo_set_source_rgba(cr, 0.502, 0.6745, 0.6784, opacity * 0.7)
        for r = 0, rows do
            local gy = grid_top + r * cell_h
            cairo_new_path(cr)
            cairo_move_to(cr, origin_x, gy)
            cairo_line_to(cr, origin_x + 7 * cell_w, gy)
            cairo_stroke(cr)
        end
        for c = 0, 7 do
            local gx = origin_x + c * cell_w
            cairo_new_path(cr)
            cairo_move_to(cr, gx, grid_top)
            cairo_line_to(cr, gx, grid_top + rows * cell_h)
            cairo_stroke(cr)
        end
    end

    cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, 13)

    for i = 0, rows * 7 - 1 do
        local day_num = i - col0 + 1
        local is_outside = (day_num < 1) or (day_num > dim)
        local draw_num = day_num
        if day_num < 1 then
            draw_num = prev_dim + day_num
        elseif day_num > dim then
            draw_num = day_num - dim
        end
        if is_outside and not false then
            -- skip
        else
            local c = i % 7
            local r = math.floor(i / 7)
            local cx = origin_x + c * cell_w
            local cy = grid_top + r * cell_h
            local is_today = (not is_outside) and (day_num == today)

            if is_today and 'fill' == 'fill' then
                local _grad = cairo_pattern_create_radial(cx + cell_w / 2, cy + cell_h / 2, 0, cx + cell_w / 2, cy + cell_h / 2, (math.min(cell_w, cell_h) / 2) * (1.0))
                cairo_pattern_add_color_stop_rgba(_grad, 0, 0.3098, 0.8196, 0.7725, opacity * 0.35)
                cairo_pattern_add_color_stop_rgba(_grad, 1, 0.2902, 0.1176, 0.0745, opacity * 0.35)
                cairo_set_source(cr, _grad)
                cairo_rectangle(cr, cx + 1, cy + 1, cell_w - 2, cell_h - 2)
                cairo_fill(cr)
                if _grad then cairo_pattern_destroy(_grad) end
            elseif is_today and 'fill' == 'ring' then
                cairo_set_source_rgba(cr, 0.3765, 1.0, 0.9373, opacity)
                cairo_set_line_width(cr, 1.5)
                cairo_rectangle(cr, cx + 2, cy + 2, cell_w - 4, cell_h - 4)
                cairo_stroke(cr)
            end

            local label = tostring(draw_num)
            if is_today and 'fill' == 'bold' then
                cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD)
                cairo_set_font_size(cr, 13 + 1)
            else
                cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
                cairo_set_font_size(cr, 13)
            end

            if is_outside then
                cairo_set_source_rgba(cr, 1.0, 1.0, 1.0, opacity * 0.7)
            elseif is_today then
                cairo_set_source_rgba(cr, 0.3765, 1.0, 0.9373, opacity)
            else
                cairo_set_source_rgba(cr, 0.9804, 0.9882, 1.0, opacity)
            end

            local ext = cairo_text_extents_t:create()
            cairo_text_extents(cr, label, ext)
            local tx = cx + (cell_w - ext.width) / 2 - ext.x_bearing
            local ty = cy + (cell_h + ext.height) / 2
            cairo_move_to(cr, tx, ty)
            cairo_show_text(cr, label)
        end
    end
end

local function draw_node_n_ef21663f(cr, W, H)
    local raw = 'Label'
    local text
    if type(raw) == 'number' then
        text = string.format('%.0f', raw)
    else
        text = tostring(raw)
    end
    text = '' .. text .. ''
    cairo_select_font_face(cr, 'Sans', CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL)
    cairo_set_font_size(cr, 16)
    local tx = 245
    if 'left' ~= 'left' then
        local ext = cairo_text_extents_t:create()
        cairo_text_extents(cr, text, ext)
        if 'left' == 'center' then tx = 245 - ext.width / 2 end
        if 'left' == 'right' then tx = 245 - ext.width end
    end
        cairo_set_source_rgba(cr, 0.3098, 0.8196, 0.7725, 1)
        cairo_move_to(cr, tx, 325)
        cairo_show_text(cr, text)
end

-- Every visual node's draw function is collected into ONE table rather
-- than called by name directly from main_draw_impl: a nested function
-- referencing more than 60 distinct outer locals hits a hard Lua 5.1
-- limit (max 60 upvalues per function), which a large real-world HUD
-- (a legacy-theme import, easily) can and does exceed. Looping over one
-- table is a single upvalue regardless of how many nodes exist.
local DRAW_ORDER = {
    draw_node_n_c9fcb902,
    draw_node_n_c9db7538,
    draw_node_n_c300d5e1,
    draw_node_n_a7ff31bd,
    draw_node_n_c1c3210b,
    draw_node_n_30c39865,
    draw_node_n_8ae4f7f0,
    draw_node_n_b790ec43,
    draw_node_n_3a3c0b8a,
    draw_node_n_80d0fa23,
    draw_node_n_5f3353c4,
    draw_node_n_1ce02db7,
    draw_node_n_8a68bc8d,
    draw_node_n_ccc83a35,
    draw_node_n_5721b3ad,
    draw_node_n_b6a48680,
    draw_node_n_5e36614f,
    draw_node_n_31f185e3,
    draw_node_n_5e6d502e,
    draw_node_n_14d6e95e,
    draw_node_n_9248d173,
    draw_node_n_588da2af,
    draw_node_n_91fda104,
    draw_node_n_637a71ab,
    draw_node_n_ef21663f
}

local function main_draw_impl()
    local cs, W, H, owns_surface = get_draw_surface()
    if cs == nil then return end
    local cr = cairo_create(cs)

    cairo_save(cr)
    cairo_set_operator(cr, CAIRO_OPERATOR_CLEAR)
    cairo_paint(cr)
    cairo_restore(cr)

    local updates = tonumber(safe_parse('${updates}', '0')) or 0
    if updates >= 5 then
        frame = frame + 1
        if frame % STATS_EVERY == 0 then
            refresh_sources()
    table.remove(HIST['n_b6a48680'], 1); table.insert(HIST['n_b6a48680'], SRC['n_81cabaad'] or 0)
        end

        for _i = 1, #DRAW_ORDER do
            DRAW_ORDER[_i](cr, W, H)
        end
    end

    cairo_destroy(cr)
    if owns_surface then
        cairo_surface_destroy(cs)
    end
end

HIST['n_b6a48680'] = HIST['n_b6a48680'] or (function() local t = {} for i=1,48 do t[i] = 0 end return t end)()

function conky_main_draw()
    local ok, err = pcall(main_draw_impl)
    if not ok then
        print('[conky-studio] draw error: ' .. tostring(err))
    end
end

