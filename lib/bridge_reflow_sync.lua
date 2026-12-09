-- lib/bridge_reflow_sync.lua
-- Reflowable document (EPUB/MOBI/AZW3/FB2/TXT/HTML) progress scaling & pagesCount cache
-- for Komga's /api/v1/books/{id}/read-progress endpoint.
--
-- Komga validates 1 <= page <= book.media.pagesCount (which for EPUBs is the spine/chapter
-- resource count, not KOReader's font-size-dependent page count). Sending raw KOReader
-- pages yields HTTP 400. This module maps percentage progress cleanly in both directions
-- while leaving fixed-layout books (CBZ/CBR/PDF) 1:1 untouched.

local M = {
    _pages_count_cache = {},
    _positions_cache = {},
    _divina_compat_cache = {},
    R2_POSITIONS_ACCEPT = "application/vnd.readium.position-list+json",
}

local REFLOWABLE_EXTENSIONS = {
    epub = true,
    mobi = true,
    azw = true,
    azw3 = true,
    fb2 = true,
    txt = true,
    html = true,
    htm = true,
    rtf = true,
    doc = true,
    docx = true,
}

local REFLOWABLE_MEDIA_TYPES = {
    ["application/epub+zip"] = true,
    ["application/x-mobipocket-ebook"] = true,
    ["application/vnd.amazon.ebook"] = true,
    ["text/plain"] = true,
    ["text/html"] = true,
}

local function isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function normalizeBookId(book_id)
    if type(book_id) ~= "string" and type(book_id) ~= "number" then return nil end
    local s = tostring(book_id)
    local stripped = s:match("^komga://book/(.+)$") or s
    if stripped == "" then return nil end
    return stripped
end

function M.isReflowableDocument(filepath)
    if type(filepath) ~= "string" or filepath == "" then return false end
    local ext = filepath:lower():match("%.([a-z0-9]+)$")
    if not ext then return false end
    return REFLOWABLE_EXTENSIONS[ext] == true
end

function M.isReflowableMediaType(media_type)
    if type(media_type) ~= "string" or media_type == "" then return false end
    return REFLOWABLE_MEDIA_TYPES[media_type:lower()] == true
end

function M.isReflowableBook(server_book, filepath)
    if M.isReflowableDocument(filepath) then return true end
    if type(server_book) == "table" then
        local media = type(server_book.media) == "table" and server_book.media or nil
        if media and M.isReflowableMediaType(media.mediaType) then
            return true
        end
        if type(server_book.url) == "string" and M.isReflowableDocument(server_book.url) then
            return true
        end
    end
    return false
end

function M.extractPagesCount(server_book)
    if type(server_book) ~= "table" then return nil end
    local media = type(server_book.media) == "table" and server_book.media or nil
    local raw = (media and media.pagesCount) or server_book.pagesCount or server_book.pages_count
    local n = tonumber(raw)
    if isFiniteNumber(n) and n >= 1 then
        return math.floor(n)
    end
    return nil
end

function M.cachePagesCount(book_id, pages_count)
    local id = normalizeBookId(book_id)
    local n = tonumber(pages_count)
    if id and isFiniteNumber(n) and n >= 1 then
        M._pages_count_cache[id] = math.floor(n)
        return M._pages_count_cache[id]
    end
    return nil
end

function M.extractDivinaCompatible(server_book)
    if type(server_book) ~= "table" then return nil end
    local media = type(server_book.media) == "table" and server_book.media or nil
    if media and type(media.epubDivinaCompatible) == "boolean" then
        return media.epubDivinaCompatible
    end
    if type(server_book.epubDivinaCompatible) == "boolean" then
        return server_book.epubDivinaCompatible
    end
    return nil
end

function M.isEpubBook(server_book, filepath)
    if type(filepath) == "string" and filepath:lower():match("%.epub$") then
        return true
    end
    if type(server_book) == "table" then
        local media = type(server_book.media) == "table" and server_book.media or nil
        if media then
            if type(media.mediaProfile) == "string" and media.mediaProfile:upper() == "EPUB" then
                return true
            end
            if type(media.mediaType) == "string" and media.mediaType:lower() == "application/epub+zip" then
                return true
            end
        end
        if type(server_book.url) == "string" and server_book.url:lower():match("%.epub$") then
            return true
        end
    end
    return false
end

function M.needsR2Progression(server_book, filepath, book_id, completed)
    if completed == true then
        return false
    end
    if not M.isEpubBook(server_book, filepath) then
        return false
    end
    local divina = M.extractDivinaCompatible(server_book)
    if divina == nil and book_id then
        local id = normalizeBookId(book_id)
        if id then
            divina = M._divina_compat_cache[id]
        end
    end
    if divina == true then
        return false
    end
    return true
end

function M.cacheFromBook(server_book)
    if type(server_book) ~= "table" then return nil end
    local id = normalizeBookId(server_book.id)
    local divina = M.extractDivinaCompatible(server_book)
    if id and divina ~= nil then
        M._divina_compat_cache[id] = divina
    end
    local pc = M.extractPagesCount(server_book)
    if id and pc then
        M._pages_count_cache[id] = pc
        return pc
    end
    return nil
end

function M.cachePositions(book_id, positions_resp)
    local id = normalizeBookId(book_id)
    if not id or type(positions_resp) ~= "table" then return nil end
    local list = positions_resp.positions
    if type(list) ~= "table" or #list == 0 then return nil end
    local total = tonumber(positions_resp.total)
    total = (isFiniteNumber(total) and total >= 1) and math.floor(total) or #list
    local entry = {
        total = total,
        positions = list,
    }
    M._positions_cache[id] = entry
    if not M._pages_count_cache[id] then
        M._pages_count_cache[id] = total
    end
    return entry
end

function M.getCachedPositions(book_id)
    local id = normalizeBookId(book_id)
    if not id then return nil end
    return M._positions_cache[id]
end

local function lookupBookshelfCachePagesCount(book_id)
    local ok_ds, DataStorage = pcall(require, "datastorage")
    local ok_ls, LuaSettings = pcall(require, "luasettings")
    if not (ok_ds and DataStorage and ok_ls and LuaSettings) then return nil end
    local ok_open, s = pcall(LuaSettings.open, LuaSettings, DataStorage:getSettingsDir() .. "/kokomga_bookshelf.lua")
    if not (ok_open and s) then return nil end
    local lists = s:readSetting("lists")
    if type(lists) ~= "table" then return nil end
    for _, list_data in pairs(lists) do
        local items = type(list_data) == "table" and list_data.items or nil
        if type(items) == "table" then
            local by_id = items.by_id or items.books
            if type(by_id) == "table" and type(by_id[book_id]) == "table" then
                local pc = M.extractPagesCount(by_id[book_id])
                if pc then return pc end
            end
            local by_series = items.by_series
            if type(by_series) == "table" then
                for _, dto in pairs(by_series) do
                    if type(dto) == "table" and normalizeBookId(dto.id) == book_id then
                        local pc = M.extractPagesCount(dto)
                        if pc then return pc end
                    end
                end
            end
        end
    end
    return nil
end

function M.getCachedPagesCount(book_id)
    local id = normalizeBookId(book_id)
    if not id then return nil end
    if M._pages_count_cache[id] then
        return M._pages_count_cache[id]
    end
    local pc = lookupBookshelfCachePagesCount(id)
    if pc then
        M._pages_count_cache[id] = pc
        return pc
    end
    return nil
end

function M.clearCache()
    M._pages_count_cache = {}
    M._positions_cache = {}
    M._divina_compat_cache = {}
end

function M.formatUtcTimestamp(ts)
    local n = tonumber(ts)
    if isFiniteNumber(n) and n > 0 then
        return os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(n))
    end
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

function M.selectLocatorForPercent(positions_data, percent)
    local list = type(positions_data) == "table" and (positions_data.positions or positions_data) or nil
    if type(list) ~= "table" or #list == 0 then
        return nil, nil
    end
    local n = #list
    local pct = tonumber(percent)
    if not isFiniteNumber(pct) then pct = 0 end
    if pct < 0 then pct = 0 end
    if pct > 1 then pct = 1 end

    local idx = math.floor(pct * n + 0.5)
    if idx < 1 then idx = 1 end
    -- Never select the final position while not completed, or Komga may mark the book finished
    if n > 1 and idx >= n then idx = n - 1 end

    local src = list[idx]
    if type(src) ~= "table" or type(src.href) ~= "string" or src.href == "" then
        return nil, nil
    end

    local src_loc = type(src.locations) == "table" and src.locations or {}
    local prog = tonumber(src_loc.progression)
    if not isFiniteNumber(prog) then prog = 0 end
    local tot_prog = tonumber(src_loc.totalProgression)
    if not isFiniteNumber(tot_prog) then
        tot_prog = (n > 1) and ((idx - 1) / n) or 0
    end
    local pos = tonumber(src_loc.position)
    if isFiniteNumber(pos) and pos >= 1 then
        pos = math.floor(pos)
    else
        pos = idx
    end

    local loc_copy = {
        progression = prog,
        position = pos,
        totalProgression = tot_prog,
    }
    if type(src_loc.fragments) == "table" and #src_loc.fragments > 0 then
        loc_copy.fragments = src_loc.fragments
    end

    local locator = {
        href = src.href,
        type = (type(src.type) == "string" and src.type ~= "") and src.type or "application/xhtml+xml",
        locations = loc_copy,
    }
    if type(src.title) == "string" and src.title ~= "" then
        locator.title = src.title
    end
    return locator, idx
end

function M.buildR2ProgressionPayload(opts)
    opts = opts or {}
    local positions = opts.positions
    if not positions and opts.book_id then
        positions = M.getCachedPositions(opts.book_id)
    end
    if not positions then
        return nil, nil
    end
    local pct = M.computePercent(opts.current_page, opts.total_pages, opts.percent_finished)
    local locator, idx = M.selectLocatorForPercent(positions, pct)
    if not locator then
        return nil, nil
    end
    local payload = {
        modified = M.formatUtcTimestamp(opts.timestamp),
        device = {
            id = opts.device_id or "koreader",
            name = opts.device_name or "KOReader",
        },
        locator = locator,
    }
    return payload, idx
end

function M.computePercent(current_page, total_pages, percent_finished)
    local pf = tonumber(percent_finished)
    if isFiniteNumber(pf) then
        if pf < 0 then pf = 0 end
        if pf > 1 then pf = 1 end
        return pf
    end
    local cur = tonumber(current_page)
    local tot = tonumber(total_pages)
    if isFiniteNumber(cur) and isFiniteNumber(tot) and tot > 0 then
        local ratio = cur / tot
        if ratio < 0 then ratio = 0 end
        if ratio > 1 then ratio = 1 end
        return ratio
    end
    return 0
end

function M.scaleToKomgaPage(current_page, total_pages, komga_pages, percent_finished)
    local kp = tonumber(komga_pages)
    if not (isFiniteNumber(kp) and kp >= 1) then
        return 1
    end
    kp = math.floor(kp)
    if kp == 1 then
        return 1
    end
    local pct = M.computePercent(current_page, total_pages, percent_finished)
    local scaled = math.floor(pct * kp + 0.5)
    if scaled < 1 then scaled = 1 end
    -- Never push komga_pages while not completed, or Komga may treat the book as finished
    if scaled >= kp then scaled = kp - 1 end
    return scaled
end

function M.buildPatchPayload(opts)
    opts = opts or {}
    local completed = (opts.completed == true)
    if completed then
        -- Omit `page` when completed=true so Komga never rejects out-of-range page numbers
        return { completed = true }, nil
    end

    local is_reflowable = (opts.is_reflowable == true)
        or M.isReflowableBook(opts.server_book, opts.filepath)

    if not is_reflowable then
        local p = tonumber(opts.current_page)
        p = (isFiniteNumber(p) and p >= 1) and math.floor(p) or 1
        return { page = p, completed = false }, p
    end

    local komga_pages = tonumber(opts.komga_pages)
    if not (isFiniteNumber(komga_pages) and komga_pages >= 1) and opts.server_book then
        komga_pages = M.extractPagesCount(opts.server_book)
    end
    if not (isFiniteNumber(komga_pages) and komga_pages >= 1) and opts.book_id then
        komga_pages = M.getCachedPagesCount(opts.book_id)
    end

    local scaled_page = M.scaleToKomgaPage(
        opts.current_page,
        opts.total_pages,
        komga_pages,
        opts.percent_finished
    )
    return { page = scaled_page, completed = false }, scaled_page
end

function M.scaleFromKomgaPage(remote_page, komga_pages, local_total_pages, remote_completed)
    local tot = tonumber(local_total_pages)
    if not (isFiniteNumber(tot) and tot >= 1) then
        return 1
    end
    tot = math.floor(tot)
    if remote_completed == true then
        return tot
    end
    local rp = tonumber(remote_page)
    local kp = tonumber(komga_pages)
    if not (isFiniteNumber(rp) and rp >= 1 and isFiniteNumber(kp) and kp >= 1) then
        return 1
    end
    local pct = rp / kp
    if pct < 0 then pct = 0 end
    if pct > 1 then pct = 1 end
    local target = math.floor(pct * tot + 0.5)
    if target < 1 then target = 1 end
    if target > tot then target = tot end
    return target
end

function M.isInSync(remote_page, remote_completed, komga_pages, current_page, local_total_pages, percent_finished, local_completed)
    if remote_completed == true and local_completed == true then
        return true
    end
    if (remote_completed == true) ~= (local_completed == true) then
        return false
    end
    local rp = tonumber(remote_page)
    local kp = tonumber(komga_pages)
    if not (isFiniteNumber(rp) and rp >= 1 and isFiniteNumber(kp) and kp >= 1) then
        return false
    end
    local local_mapped = M.scaleToKomgaPage(current_page, local_total_pages, kp, percent_finished)
    return local_mapped == math.floor(rp)
end

-- Seed KOReader's .sdr DocSettings reading position on Komga book download:
--   * Partially read fixed-layout (CBZ/CBR/PDF) -> last_page + percent_finished + status="reading"
--   * Partially read reflowable (EPUB/MOBI/etc.) -> last_percent (0..100 for ReaderRolling:_gotoPercent)
--       + percent_finished (0..1) + status="reading" + one-shot bridge_seeded_server_page
--   * Completed -> beginning of book (last_page=1 for fixed-layout, percent_finished=0, unread status)
--   * Unread -> no-op
--   * Existing local reading progress in .sdr -> preserved untouched
function M.seedDownloadProgress(filepath, server_book, opts)
    if type(filepath) ~= "string" or filepath == "" or type(server_book) ~= "table" then
        return false, "invalid_args"
    end

    M.cacheFromBook(server_book)

    local DocSettings = opts and opts.doc_settings_module
    if not DocSettings then
        local ok_ds, mod = pcall(require, "docsettings")
        if not (ok_ds and mod and mod.open) then
            return false, "no_docsettings"
        end
        DocSettings = mod
    end

    local ok_open, ds = pcall(DocSettings.open, DocSettings, filepath)
    if not (ok_open and ds) then
        return false, "open_failed"
    end

    -- Preserve guard: never overwrite existing local reading progress
    local existing_xp = ds:readSetting("last_xpointer")
    local existing_lp = ds:readSetting("last_percent")
    local existing_page = tonumber(ds:readSetting("last_page"))
    local existing_pf = tonumber(ds:readSetting("percent_finished"))
    if existing_xp ~= nil
        or existing_lp ~= nil
        or (isFiniteNumber(existing_page) and existing_page > 1)
        or (isFiniteNumber(existing_pf) and existing_pf > 0) then
        return false, "existing_progress"
    end

    local rp = type(server_book.readProgress) == "table" and server_book.readProgress or nil
    local completed = (rp and rp.completed == true)
        or (server_book.is_completed == true)
        or (server_book.status == "complete")
        or (server_book.read_status == "complete")

    local server_page = rp and tonumber(rp.page) or nil
    if isFiniteNumber(server_page) and server_page >= 1 then
        server_page = math.floor(server_page)
    else
        server_page = nil
    end

    local pages_count = M.extractPagesCount(server_book)
    if not pages_count then
        local raw_pages = tonumber(server_book.pages or server_book.page_count)
        if isFiniteNumber(raw_pages) and raw_pages >= 1 then
            pages_count = math.floor(raw_pages)
        end
    end

    local fallback_pct = tonumber(server_book.percent_finished)
    if not (isFiniteNumber(fallback_pct) and fallback_pct > 0) then
        fallback_pct = nil
    end

    local is_reflowable = M.isReflowableBook(server_book, filepath)

    if completed then
        if not is_reflowable then
            ds:saveSetting("last_page", 1)
        end
        ds:saveSetting("percent_finished", 0)
        ds:saveSetting("bridge_seeded_server_page", nil)
        local summary = ds:readSetting("summary")
        if type(summary) == "table" and summary.status == "complete" then
            summary.status = nil
            ds:saveSetting("summary", summary)
        end
        ds:flush()
        return true, "seeded_completed_beginning"
    end

    if not server_page and not (fallback_pct and fallback_pct < 1) then
        return false, "unread"
    end

    if is_reflowable then
        local pct
        if server_page and pages_count and pages_count > 0 then
            pct = server_page / pages_count
        elseif fallback_pct then
            pct = fallback_pct
        else
            return false, "unread"
        end
        if pct < 0.0001 then pct = 0.0001 end
        if pct > 0.999 then pct = 0.999 end

        -- ReaderRolling:_gotoPercent expects 0..100; DocSettings.percent_finished is 0..1
        ds:saveSetting("last_percent", pct * 100)
        ds:saveSetting("percent_finished", pct)
        local summary = ds:readSetting("summary")
        if type(summary) ~= "table" then summary = {} end
        summary.status = "reading"
        ds:saveSetting("summary", summary)
        if server_page then
            ds:saveSetting("bridge_seeded_server_page", server_page)
        end
        ds:flush()
        return true, "seeded_reflow"
    end

    -- Fixed-layout (CBZ/CBR/PDF)
    local target_page = server_page
    if not target_page and fallback_pct and pages_count and pages_count > 0 then
        target_page = math.floor(fallback_pct * pages_count + 0.5)
    end
    if not (isFiniteNumber(target_page) and target_page >= 1) then
        return false, "unread"
    end
    target_page = math.floor(target_page)
    if pages_count and pages_count > 1 and target_page >= pages_count then
        target_page = pages_count - 1
    end

    local pct = (pages_count and pages_count > 0) and (target_page / pages_count) or (fallback_pct or 0)
    if pct < 0 then pct = 0 end
    if pct > 0.999 then pct = 0.999 end

    ds:saveSetting("last_page", target_page)
    ds:saveSetting("percent_finished", pct)
    local summary = ds:readSetting("summary")
    if type(summary) ~= "table" then summary = {} end
    summary.status = "reading"
    ds:saveSetting("summary", summary)
    ds:flush()
    return true, "seeded_fixed"
end

return M
