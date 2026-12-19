-- lib/bridge_sync_queue.lua
-- Persistent offline action queue for Komga reading progress and completion events.
-- Buffers updates when offline or when server is unreachable, and automatically
-- replays them in the background upon reconnect to prevent duplicate Keep Reading entries.

local logger = require("logger")
local os = require("os")

local ok_rs, ReflowSync = pcall(require, "lib/bridge_reflow_sync")
if not (ok_rs and ReflowSync) then
    local info = debug and debug.getinfo and debug.getinfo(1, "S")
    local base_dir = info and type(info.source) == "string" and info.source:match("^@(.+)/[^/]+$")
    if base_dir then
        local ok_df, mod = pcall(dofile, base_dir .. "/bridge_reflow_sync.lua")
        if ok_df and mod then
            ok_rs, ReflowSync = true, mod
        end
    end
end

local M = {
    _flushing = false,
    _flushing_started_at = nil,
    _flush_gen = 0,
    _settings_file = "kokomga_sync_queue.lua",
}

local function isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function isPermanentClientError(code)
    local n = tonumber(code)
    return n == 400 or n == 404 or n == 409 or n == 410 or n == 422
end

local function isTransientOrUnreachable(err, is_unreachable, code)
    if is_unreachable then return true end
    local n = tonumber(code)
    if n then
        if n == 0 or n == 401 or n == 403 or n == 408 or n == 429 or n >= 500 then
            return true
        end
    end
    local s = tostring(err or ""):lower()
    for _, pat in ipairs({ "timeout", "timed out", "unreachable", "refused", "closed", "reset", "no route", "host not found", "network is down", "502", "503", "504", "429", "401" }) do
        if s:find(pat, 1, true) then return true end
    end
    return false
end

local function getSettings()
    if M._flushing and M._flush_settings and M._flush_settings_file == M._settings_file then
        return M._flush_settings
    end
    local ok_ds, DataStorage = pcall(require, "datastorage")
    local ok_ls, LuaSettings = pcall(require, "luasettings")
    if ok_ds and DataStorage and ok_ls and LuaSettings then
        local dir = DataStorage:getSettingsDir()
        local s = LuaSettings:open(dir .. "/" .. M._settings_file)
        if M._flushing and s then
            M._flush_settings = s
            M._flush_settings_file = M._settings_file
        end
        return s
    end
    return nil
end

local function normalizeBookId(book_id)
    if type(book_id) ~= "string" and type(book_id) ~= "number" then return nil end
    local s = tostring(book_id)
    local stripped = s:match("^komga://book/(.+)$") or s
    if stripped == "" or #stripped > 128 or not stripped:match("^[%w%-_]+$") then
        return nil
    end
    return stripped
end

M.normalizeBookId = normalizeBookId

function M.getQueue()
    local s = getSettings()
    if s then
        return s:readSetting("queue") or {}
    end
    return {}
end

function M.count()
    local q = M.getQueue()
    local n = 0
    for _ in pairs(q) do
        n = n + 1
    end
    return n
end

function M.hasPending()
    return M.count() > 0
end

function M.enqueue(action_type, book_id, data)
    local id = normalizeBookId(book_id)
    if not id or id == "" then return false end

    local s = getSettings()
    if not s then return false end

    local q = s:readSetting("queue") or {}
    data = data or {}
    local existing = q[id]

    if action_type == "delete" then
        q[id] = {
            action = "delete",
            book_id = id,
            timestamp = os.time(),
            title = data.title or (existing and existing.title),
        }
    else
        local raw_page = tonumber(data.page)
        local new_page = (isFiniteNumber(raw_page) and raw_page) or (existing and existing.page) or 1
        local raw_total = tonumber(data.total_pages)
        local new_total = (isFiniteNumber(raw_total) and raw_total) or (existing and existing.total_pages)
        local new_completed = (data.completed == true) or (existing and existing.completed == true) or false
        if new_total and new_total > 0 and new_page >= new_total then
            new_completed = true
        end
        if existing and existing.page and new_page < existing.page and not data.force_page then
            new_page = existing.page
        end

        local raw_pct = tonumber(data.percent)
        local new_pct = (isFiniteNumber(raw_pct) and raw_pct >= 0 and raw_pct <= 1) and raw_pct
            or (existing and existing.percent)
        local fp = data.filepath or (existing and existing.filepath)
        local new_reflowable = (data.is_reflowable == true)
            or (existing and existing.is_reflowable == true)
            or (ok_rs and ReflowSync and ReflowSync.isReflowableDocument(fp))
            or false

        q[id] = {
            action = "progress",
            book_id = id,
            page = new_page,
            total_pages = new_total,
            percent = new_pct,
            is_reflowable = new_reflowable,
            completed = new_completed,
            timestamp = os.time(),
            title = data.title or (existing and existing.title),
            filepath = fp,
        }
    end

    s:saveSetting("queue", q)
    local ok_fl, fl_err = s:flush()
    if ok_fl == false then
        logger.warn("[Bridge SyncQueue] enqueue flush failed: " .. tostring(fl_err))
    end

    local entry = q[id]
    logger.info(string.format("[Bridge SyncQueue] Enqueued offline action '%s' for book %s (page=%s, completed=%s)",
        tostring(entry.action),
        tostring(id),
        tostring(entry.page),
        tostring(entry.completed)
    ))
    return true
end

function M.removeMultiple(book_ids, defer_flush)
    if not book_ids or #book_ids == 0 then return false end
    local s = getSettings()
    if not s then return false end

    local q = s:readSetting("queue") or {}
    local changed = false
    for _, raw_id in ipairs(book_ids) do
        local id = normalizeBookId(raw_id)
        if id and q[id] then
            q[id] = nil
            changed = true
            logger.info("[Bridge SyncQueue] Removed book " .. tostring(id) .. " from queue")
        end
    end
    if changed then
        s:saveSetting("queue", q)
        if not defer_flush then
            s:flush()
        end
        return true
    end
    return false
end

function M.removeIfUnchanged(book_id, expected_item, defer_flush)
    local id = normalizeBookId(book_id)
    if not id or type(expected_item) ~= "table" then return false end
    local s = getSettings()
    if not s then return false end

    local q = s:readSetting("queue") or {}
    local cur = q[id]
    if type(cur) ~= "table" then return false end
    if cur.action ~= expected_item.action
            or cur.timestamp ~= expected_item.timestamp
            or cur.page ~= expected_item.page
            or (cur.completed == true) ~= (expected_item.completed == true) then
        logger.info("[Bridge SyncQueue] Preserving newer mid-flush queue entry for book " .. tostring(id))
        return false
    end

    q[id] = nil
    s:saveSetting("queue", q)
    if not defer_flush then
        local ok_fl, fl_err = s:flush()
        if ok_fl == false then
            logger.warn("[Bridge SyncQueue] removeIfUnchanged flush failed: " .. tostring(fl_err))
        end
    end
    logger.info("[Bridge SyncQueue] Removed book " .. tostring(id) .. " from queue")
    return true
end

function M.remove(book_id, defer_flush)
    return M.removeMultiple({ book_id }, defer_flush)
end

function M.clear()
    local s = getSettings()
    if s then
        s:saveSetting("queue", {})
        s:flush()
        logger.info("[Bridge SyncQueue] Cleared offline queue")
        return true
    end
    return false
end

local function getKomgaApi()
    local ok_p, PluginLoader = pcall(require, "pluginloader")
    local loaded = ok_p and PluginLoader and PluginLoader.loaded_plugins or nil
    local komga = loaded and loaded["kokomga"]
    if komga and komga.api then return komga.api end

    for _, k in ipairs({ "plugins/kokomga.koplugin/core/api", "core/api" }) do
        local ok, Api = pcall(require, k)
        if ok and Api and Api.instance then return Api.instance end
    end
    return nil
end

local _cached_frontier_by_series = nil
local _cached_frontier_time = 0

local function getFrontierBySeries()
    local now = os.time()
    if _cached_frontier_by_series and (now - _cached_frontier_time < 10) then
        return _cached_frontier_by_series
    end
    local ok_ds, DataStorage = pcall(require, "datastorage")
    local ok_ls, LuaSettings = pcall(require, "luasettings")
    if ok_ds and ok_ls and DataStorage and LuaSettings then
        local s = LuaSettings:open(DataStorage:getSettingsDir() .. "/kokomga_bookshelf.lua")
        if s then
            local lists = s:readSetting("lists") or {}
            local aq = lists["active_queue"]
            local by_series = (aq and aq.items and aq.items.by_series) or {}
            _cached_frontier_by_series = by_series
            _cached_frontier_time = now
            return by_series
        end
    end
    return {}
end

function M.isServerFurther(server_book, queued_item)
    if not server_book or type(server_book) ~= "table" or not queued_item then
        return false, "missing data"
    end

    if ok_rs and ReflowSync and ReflowSync.cacheFromBook then
        ReflowSync.cacheFromBook(server_book)
    end

    local raw_prog = server_book.readProgress
    local s_prog = (type(raw_prog) == "table") and raw_prog or nil
    local s_completed = (s_prog and s_prog.completed == true)
    local s_page = s_prog and tonumber(s_prog.page) or 0
    local q_completed = (queued_item.completed == true)
    local q_page = tonumber(queued_item.page) or 0

    -- 1. Unread action in queue ("delete")
    if queued_item.action == "delete" then
        if not s_completed and s_page == 0 then
            return true, "server already unread"
        end
        return false, "server still has progress; must send DELETE"
    end

    -- 2. Book completion comparison
    if s_completed then
        if not q_completed then
            return true, string.format("server is completed, queue is page %d", q_page)
        else
            return true, "both completed"
        end
    end

    if q_completed then
        return false, "queue is completed, server is not"
    end

    -- 3. In-progress page comparison (scale reflowable books into Komga's pagesCount space)
    local effective_q_page = q_page
    local is_reflowable = (queued_item.is_reflowable == true)
        or (ok_rs and ReflowSync and ReflowSync.isReflowableBook(server_book, queued_item.filepath))
    if is_reflowable and ok_rs and ReflowSync then
        local komga_pages = ReflowSync.extractPagesCount(server_book)
        if komga_pages then
            effective_q_page = ReflowSync.scaleToKomgaPage(
                q_page,
                queued_item.total_pages,
                komga_pages,
                queued_item.percent
            )
        end
    end
    if s_page >= effective_q_page and s_page > 0 then
        return true, string.format("server page %d >= queue page %d", s_page, effective_q_page)
    end

    -- 4. Series frontier comparison (if book belongs to a series)
    local raw_series_id = server_book.seriesId
    local series_id = (type(raw_series_id) == "string" or type(raw_series_id) == "number") and raw_series_id or nil
    if series_id then
        local by_series = getFrontierBySeries()
        local frontier_dto = by_series and by_series[tostring(series_id)]
        if type(frontier_dto) == "table" then
            local ok_d, Dedup = pcall(require, "lib/hybrid_dedup")
            if ok_d and Dedup and Dedup.extractChapterNumber then
                local ok_fn, frontier_num = pcall(Dedup.extractChapterNumber, frontier_dto)
                local ok_bn, book_num = pcall(Dedup.extractChapterNumber, server_book)
                if not ok_bn or not book_num then
                    if queued_item.filepath then
                        ok_bn, book_num = pcall(Dedup.extractChapterNumber, { filepath = queued_item.filepath })
                    end
                end
                if ok_fn and ok_bn and frontier_num and book_num and book_num < frontier_num and not q_completed then
                    return true, string.format("server series frontier chapter %s > queued chapter %s", tostring(frontier_num), tostring(book_num))
                end
            end
        end
    end

    return false, "queue is further"
end

local function buildApiRequestOpts(api, path, method, body_table, extra_headers)
    local base_url = api and api.base_url
    if not base_url or base_url == "" then
        local ok_h, Health = pcall(require, "lib/bridge_health")
        local ok_p, Profiles = pcall(require, "lib/bridge_profiles")
        if ok_h and Health and Health.getActiveServerUrl then
            base_url = Health.getActiveServerUrl(ok_p and Profiles)
        end
    end
    if not base_url or base_url == "" then return nil end
    local url = tostring(base_url):gsub("/+$", "") .. path

    local headers = {}
    if api and type(api.get_headers) == "function" then
        local ok_hdr, h = pcall(api.get_headers, api)
        if ok_hdr and type(h) == "table" then
            for k, v in pairs(h) do headers[k] = v end
        end
    end
    local ok_ba, BridgeAuth = pcall(require, "lib/bridge_auth")
    local ok_p, Profiles = pcall(require, "lib/bridge_profiles")
    if ok_ba and BridgeAuth and BridgeAuth.getAuthHeaders then
        local extra = BridgeAuth.getAuthHeaders(url, ok_p and Profiles)
        if type(extra) == "table" then
            for k, v in pairs(extra) do
                if not headers[k] then headers[k] = v end
            end
        end
    end
    if type(extra_headers) == "table" then
        for k, v in pairs(extra_headers) do
            local lk = tostring(k):lower()
            for hk in pairs(headers) do
                if tostring(hk):lower() == lk and hk ~= k then
                    headers[hk] = nil
                end
            end
            headers[k] = v
        end
    end

    local body_str = nil
    if body_table ~= nil then
        local ok_j, json = pcall(require, "json")
        if ok_j and json and json.encode then
            local ok_enc, encoded = pcall(json.encode, body_table)
            if ok_enc and type(encoded) == "string" then
                body_str = encoded
                headers["Content-Type"] = "application/json"
            else
                logger.warn("[Bridge SyncQueue] json.encode failed: " .. tostring(encoded))
                return nil
            end
        else
            logger.warn("[Bridge SyncQueue] json module unavailable for request body")
            return nil
        end
    end

    return {
        url = url,
        method = method or "GET",
        headers = headers,
        body = body_str,
        connect_timeout = 5,
        max_time = 15,
    }
end
M.buildApiRequestOpts = buildApiRequestOpts

local function invalidateActiveQueueAndRepo()
    _cached_frontier_by_series = nil
    _cached_frontier_time = 0
    pcall(function()
        local DataStorage = require("datastorage")
        local LuaSettings = require("luasettings")
        local s = LuaSettings:open(DataStorage:getSettingsDir() .. "/kokomga_bookshelf.lua")
        if s then
            local lists = s:readSetting("lists") or {}
            if lists["active_queue"] ~= nil then
                lists["active_queue"] = nil
                s:saveSetting("lists", lists)
                s:flush()
            end
        end
    end)

    local ok_repo, Repo = pcall(require, "lib/bookshelf_book_repository")
    if ok_repo and Repo then
        if Repo.invalidateBookCache then
            pcall(Repo.invalidateBookCache, "hybrid-remote-mode")
        end
        if Repo.invalidateAllCache then
            pcall(Repo.invalidateAllCache)
        end
    end

    -- Do not broadcast BookshelfRefreshLibrary while ReaderUI is active on top: rebuilding the
    -- hidden Bookshelf mid-reading triggers a spurious ~1.3s fetch and UI refresh over the page.
    local function isReaderOnTop()
        local ok_r, ReaderUI = pcall(require, "apps/reader/readerui")
        if not (ok_r and ReaderUI and ReaderUI.instance ~= nil) then
            return false
        end
        local ok_p, Park = pcall(require, "lib/bookshelf_reader_park")
        if ok_p and Park and type(Park.isParked) == "function" then
            local ok_pk, parked = pcall(Park.isParked)
            if ok_pk and parked then
                return false
            end
        end
        local ok_ui, UIManager = pcall(require, "ui/uimanager")
        local stack = ok_ui and UIManager and UIManager._window_stack
        if type(stack) == "table" and #stack > 0 then
            local reader_idx, shelf_idx = nil, nil
            for i = 1, #stack do
                local entry = stack[i]
                local w = (type(entry) == "table" and entry.widget) or entry
                if type(w) == "table" then
                    if w == ReaderUI.instance or w.name == "ReaderUI" then
                        reader_idx = i
                    elseif w.name == "BookshelfWidget" or w._bookshelf_widget or w._is_bookshelf_widget then
                        shelf_idx = i
                    end
                end
            end
            if shelf_idx and (not reader_idx or shelf_idx > reader_idx) then
                return false
            end
        end
        return true
    end
    if isReaderOnTop() then
        return
    end

    local ok_ui, UIManager = pcall(require, "ui/uimanager")
    local ok_ev, Event = pcall(require, "ui/event")
    if ok_ui and ok_ev and UIManager and Event and UIManager.nextTick and UIManager.broadcastEvent then
        UIManager:nextTick(function()
            if isReaderOnTop() then
                return
            end
            UIManager:broadcastEvent(Event:new("BookshelfRefreshLibrary"))
        end)
    end
end

local function fetchServerBook(api, book_id)
    if not api or not book_id then return nil, "missing api or book_id" end
    local res, err, is_unreachable
    if type(api.get_book) == "function" then
        res, err, is_unreachable = api:get_book(book_id)
    elseif type(api.request) == "function" then
        res, err, is_unreachable = api:request("/api/v1/books/" .. tostring(book_id), "GET", nil, { timeout = 3, total_timeout = 5 })
    end
    if not res and err then
        local err_str = tostring(err):lower()
        if is_unreachable or err_str:find("timeout") or err_str:find("unreachable") or err_str:find("refused") then
            return nil, err, true
        end
    end
    return res, err, false
end

function M.flush(api, on_complete)
    if M._flushing then
        local elapsed = M._flushing_started_at and (os.time() - M._flushing_started_at) or 0
        if elapsed > 60 then
            logger.warn(string.format("[Bridge SyncQueue] Stale flush lock detected (%ds elapsed); resetting lock", elapsed))
            M._flushing = false
            M._flushing_started_at = nil
        else
            logger.info("[Bridge SyncQueue] Flush already in progress, skipping")
            if on_complete then on_complete(false, "In progress") end
            return false
        end
    end

    local q = M.getQueue()
    local count = 0
    for _ in pairs(q) do count = count + 1 end
    if count == 0 then
        local stats = { pushed = 0, pruned = 0, total = 0 }
        setmetatable(stats, { __tostring = function() return "0" end })
        if on_complete then on_complete(true, stats) end
        return true
    end

    local ok_h, Health = pcall(require, "lib/bridge_health")
    if ok_h and Health and Health.isServerReachable then
        local reachable, reason = Health.isServerReachable()
        if not reachable then
            logger.info("[Bridge SyncQueue] Komga server unreachable (" .. tostring(reason) .. "), skipping flush")
            if on_complete then on_complete(false, reason) end
            return false
        end
    end

    api = api or getKomgaApi()
    if not api then
        logger.warn("[Bridge SyncQueue] No Komga API available to flush queue")
        if on_complete then on_complete(false, "No API") end
        return false
    end

    M._flushing = true
    M._flushing_started_at = os.time()
    M._flush_gen = (M._flush_gen or 0) + 1
    local my_gen = M._flush_gen
    logger.info(string.format("[Bridge SyncQueue] Starting cooperative flush for %d pending items (gen=%d)", count, my_gen))

    local actions_list = {}
    for _, item in pairs(q) do
        actions_list[#actions_list + 1] = item
    end

    local pushed_cnt = 0
    local pruned_cnt = 0
    local unreachable_encountered = false
    local failure_reason = nil
    local finished = false

    local ok_ui, UIManager = pcall(require, "ui/uimanager")
    local has_ui = (ok_ui and UIManager and UIManager.scheduleIn)
    local ok_ah, AsyncHttp = pcall(require, "lib/bridge_async_http")
    local use_async_http = has_ui and ok_ah and AsyncHttp and AsyncHttp.isAvailable and AsyncHttp.isAvailable()

    local function isStaleGen()
        return M._flush_gen ~= my_gen
    end

    local function finish_flush()
        if finished or isStaleGen() then return end
        finished = true
        if pushed_cnt > 0 or pruned_cnt > 0 then
            local s = getSettings()
            if s and s.flush then
                local ok_fl, fl_err = pcall(function() return s:flush() end)
                if not ok_fl or fl_err == false then
                    logger.warn("[Bridge SyncQueue] finish_flush disk flush failed: " .. tostring(fl_err))
                end
            end
        end
        M._flush_settings = nil
        M._flush_settings_file = nil
        M._flushing = false
        M._flushing_started_at = nil
        if pushed_cnt > 0 or pruned_cnt > 0 then
            invalidateActiveQueueAndRepo()
        end
        local stats = {
            pushed = pushed_cnt,
            pruned = pruned_cnt,
            total = pushed_cnt + pruned_cnt,
        }
        setmetatable(stats, {
            __tostring = function() return tostring(stats.total) end
        })
        logger.info(string.format("[Bridge SyncQueue] Cooperative flush finished. Pushed: %d, Pruned: %d, Remaining: %d",
            pushed_cnt, pruned_cnt, M.count()))
        if on_complete then
            if unreachable_encountered then
                on_complete(false, failure_reason or "Server unreachable", stats)
            else
                on_complete(true, stats)
            end
        end
    end

    local function step(idx)
        if isStaleGen() then return end
        if unreachable_encountered or idx > #actions_list then
            finish_flush()
            return
        end

        local item = actions_list[idx]
        local book_id = item and normalizeBookId(item.book_id)
        if not book_id then
            if has_ui then
                UIManager:scheduleIn(0.05, function() step(idx + 1) end)
            else
                step(idx + 1)
            end
            return
        end

        local function scheduleNext()
            if isStaleGen() then return end
            if has_ui then
                UIManager:scheduleIn(0.05, function() step(idx + 1) end)
            else
                step(idx + 1)
            end
        end

        local function handlePushResult(success, err, is_unreachable, http_code)
            if isStaleGen() then return end
            if success then
                M.removeIfUnchanged(book_id, item, true)
                pushed_cnt = pushed_cnt + 1
                logger.info(string.format("[Bridge SyncQueue] Flushed book %s (page=%s, completed=%s)",
                    tostring(book_id),
                    tostring(item.page),
                    tostring(item.completed)
                ))
                scheduleNext()
            else
                if tonumber(http_code) == 409 then
                    logger.info(string.format("[Bridge SyncQueue] Server progression is newer (HTTP 409) for book %s; pruning queued update", tostring(book_id)))
                    M.removeIfUnchanged(book_id, item, true)
                    pruned_cnt = pruned_cnt + 1
                    scheduleNext()
                elseif isPermanentClientError(http_code) or (http_code == nil and not isTransientOrUnreachable(err, is_unreachable, http_code)) then
                    logger.warn(string.format("[Bridge SyncQueue] Dropping book %s from queue after permanent client error: %s", tostring(book_id), tostring(err)))
                    M.removeIfUnchanged(book_id, item, true)
                    pruned_cnt = pruned_cnt + 1
                    scheduleNext()
                else
                    logger.warn("[Bridge SyncQueue] Flush interrupted by transient/unreachable error:", tostring(err))
                    if ok_h and Health and Health.tripCircuitBreaker then
                        Health.tripCircuitBreaker(err)
                    end
                    unreachable_encountered = true
                    failure_reason = tostring(err)
                    finish_flush()
                end
            end
        end

        local function performPush(server_book)
            local use_r2 = (item.action ~= "delete")
                and ok_rs and ReflowSync
                and ReflowSync.needsR2Progression
                and ReflowSync.needsR2Progression(server_book, item.filepath, book_id, item.completed == true)

            if use_r2 then
                local function sendR2Progression(positions_data)
                    local r2_payload = ReflowSync.buildR2ProgressionPayload({
                        book_id = book_id,
                        positions = positions_data,
                        current_page = item.page,
                        total_pages = item.total_pages,
                        percent_finished = item.percent,
                        timestamp = item.timestamp,
                    })
                    if not r2_payload then
                        handlePushResult(false, "Unable to build R2 progression payload", false, 400)
                        return
                    end
                    if use_async_http then
                        local put_opts = buildApiRequestOpts(api, "/api/v1/books/" .. tostring(book_id) .. "/progression", "PUT", r2_payload)
                        if put_opts then
                            AsyncHttp.requestAsync(put_opts, function(ok, code, _, err_msg)
                                local ok_cb, cb_err = pcall(function()
                                    local num_code = tonumber(code) or 0
                                    handlePushResult(ok, err_msg, num_code == 0, num_code)
                                end)
                                if not ok_cb then
                                    logger.warn("[Bridge SyncQueue] Async R2 PUT callback error: " .. tostring(cb_err))
                                    scheduleNext()
                                end
                            end)
                            return
                        end
                    end
                    local success, err, is_unreachable = api:request("/api/v1/books/" .. tostring(book_id) .. "/progression", "PUT", r2_payload, { timeout = 3, total_timeout = 5 })
                    handlePushResult(success, err, is_unreachable, nil)
                end

                local cached_pos = ReflowSync.getCachedPositions(book_id)
                if cached_pos then
                    sendR2Progression(cached_pos)
                    return
                end

                local pos_headers = { Accept = ReflowSync.R2_POSITIONS_ACCEPT or "application/vnd.readium.position-list+json" }
                if use_async_http then
                    local pos_opts = buildApiRequestOpts(api, "/api/v1/books/" .. tostring(book_id) .. "/positions", "GET", nil, pos_headers)
                    if pos_opts then
                        AsyncHttp.requestAsync(pos_opts, function(ok, code, resp_body, err_msg)
                            local ok_cb, cb_err = pcall(function()
                                local num_code = tonumber(code) or 0
                                if not ok then
                                    handlePushResult(false, err_msg, num_code == 0, num_code)
                                    return
                                end
                                local ok_j, json = pcall(require, "json")
                                local decoded = nil
                                if ok_j and json and json.decode and resp_body and resp_body ~= "" then
                                    local ok_d, tbl = pcall(json.decode, resp_body)
                                    if ok_d and type(tbl) == "table" then
                                        decoded = tbl
                                    end
                                end
                                local cached = decoded and ReflowSync.cachePositions(book_id, decoded) or nil
                                if not cached then
                                    handlePushResult(false, "Malformed R2 positions response", true, 0)
                                    return
                                end
                                sendR2Progression(cached)
                            end)
                            if not ok_cb then
                                logger.warn("[Bridge SyncQueue] Async R2 positions callback error: " .. tostring(cb_err))
                                scheduleNext()
                            end
                        end)
                        return
                    end
                end

                local pos_res, pos_err, pos_unreach = api:request("/api/v1/books/" .. tostring(book_id) .. "/positions", "GET", nil, { timeout = 3, total_timeout = 5, headers = pos_headers })
                if pos_res and type(pos_res) == "table" then
                    local cached = ReflowSync.cachePositions(book_id, pos_res)
                    if cached then
                        sendR2Progression(cached)
                        return
                    end
                end
                handlePushResult(false, pos_err or "Failed to fetch R2 positions", pos_unreach, nil)
                return
            end

            local payload
            if item.action ~= "delete" then
                if ok_rs and ReflowSync and ReflowSync.buildPatchPayload then
                    payload = ReflowSync.buildPatchPayload({
                        book_id = book_id,
                        current_page = item.page,
                        total_pages = item.total_pages,
                        percent_finished = item.percent,
                        completed = item.completed == true,
                        is_reflowable = item.is_reflowable == true,
                        filepath = item.filepath,
                        server_book = server_book,
                    })
                elseif item.completed == true then
                    payload = { completed = true }
                else
                    payload = { page = item.page, completed = false }
                end
            end

            if use_async_http then
                local req_opts
                if item.action == "delete" then
                    req_opts = buildApiRequestOpts(api, "/api/v1/books/" .. tostring(book_id) .. "/read-progress", "DELETE", nil)
                else
                    req_opts = buildApiRequestOpts(api, "/api/v1/books/" .. tostring(book_id) .. "/read-progress", "PATCH", payload)
                end
                if req_opts then
                    AsyncHttp.requestAsync(req_opts, function(ok, code, _, err_msg)
                        local ok_cb, cb_err = pcall(function()
                            local num_code = tonumber(code) or 0
                            local is_unreach = (num_code == 0)
                            handlePushResult(ok, err_msg, is_unreach, num_code)
                        end)
                        if not ok_cb then
                            logger.warn("[Bridge SyncQueue] Async push callback error: " .. tostring(cb_err))
                            scheduleNext()
                        end
                    end)
                    return
                end
            end

            local success, err, is_unreachable
            if item.action == "delete" then
                success, err, is_unreachable = api:request("/api/v1/books/" .. tostring(book_id) .. "/read-progress", "DELETE", nil, { timeout = 3, total_timeout = 5 })
            elseif payload and payload.page == nil and type(api.request) == "function" then
                success, err, is_unreachable = api:request("/api/v1/books/" .. tostring(book_id) .. "/read-progress", "PATCH", payload, { timeout = 3, total_timeout = 5 })
            else
                local push_page = (payload and payload.page) or item.page
                local push_completed = (payload and payload.completed) or item.completed
                success, err, is_unreachable = api:patch_read_progress(book_id, push_page, push_completed, { timeout = 3, total_timeout = 5 })
            end
            handlePushResult(success, err, is_unreachable, nil)
        end

        local function handleServerBook(server_book, s_err, s_unreachable)
            if isStaleGen() then return end
            if s_unreachable then
                logger.warn("[Bridge SyncQueue] Flush interrupted by unreachable server during book check:", tostring(s_err))
                if ok_h and Health and Health.tripCircuitBreaker then
                    Health.tripCircuitBreaker(s_err)
                end
                unreachable_encountered = true
                failure_reason = tostring(s_err)
                finish_flush()
                return
            end

            local server_further, reason = false, nil
            if server_book and type(server_book) == "table" then
                if ok_rs and ReflowSync and ReflowSync.cacheFromBook then
                    ReflowSync.cacheFromBook(server_book)
                end
                server_further, reason = M.isServerFurther(server_book, item)
            end

            if server_further then
                logger.info(string.format("[Bridge SyncQueue] Server progress is further for book %s (%s). Dropping stale queued update.",
                    tostring(book_id), tostring(reason)))
                M.removeIfUnchanged(book_id, item, true)
                pruned_cnt = pruned_cnt + 1
                scheduleNext()
            else
                performPush(server_book)
            end
        end

        -- Skip redundant GET when item is already completed=true (not a delete)
        if item.completed == true and item.action ~= "delete" then
            performPush()
            return
        end

        if use_async_http then
            local get_opts = buildApiRequestOpts(api, "/api/v1/books/" .. tostring(book_id), "GET", nil)
            if get_opts then
                AsyncHttp.requestAsync(get_opts, function(ok, code, resp_body, err_msg)
                    local ok_cb, cb_err = pcall(function()
                        local num_code = tonumber(code) or 0
                        if not ok then
                            local is_unreach = isTransientOrUnreachable(err_msg, num_code == 0, num_code)
                            handleServerBook(nil, err_msg, is_unreach)
                            return
                        end
                        local ok_j, json = pcall(require, "json")
                        local decoded = nil
                        if ok_j and json and json.decode and resp_body and resp_body ~= "" then
                            local ok_d, tbl = pcall(json.decode, resp_body)
                            if ok_d and type(tbl) == "table" then
                                decoded = tbl
                            else
                                logger.warn("[Bridge SyncQueue] Malformed JSON on GET book " .. tostring(book_id) .. "; retaining item")
                                handleServerBook(nil, "Malformed JSON response", true)
                                return
                            end
                        end
                        handleServerBook(decoded, nil, false)
                    end)
                    if not ok_cb then
                        logger.warn("[Bridge SyncQueue] Async GET callback error: " .. tostring(cb_err))
                        scheduleNext()
                    end
                end)
                return
            end
        end

        local ok_step, step_err = pcall(function()
            local server_book, s_err, s_unreachable = fetchServerBook(api, book_id)
            handleServerBook(server_book, s_err, s_unreachable)
        end)
        if not ok_step then
            logger.warn("[Bridge SyncQueue] Unexpected error flushing item " .. tostring(idx) .. ": " .. tostring(step_err))
            scheduleNext()
        end
    end

    step(1)
    if unreachable_encountered then
        return false, failure_reason or "Server unreachable"
    end
    return true, (pushed_cnt + pruned_cnt)
end

return M
