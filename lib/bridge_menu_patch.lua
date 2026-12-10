-- lib/bridge_menu_patch.lua
-- Non-invasively injects network profile switching and library shelf picking into Bookshelf and Kokomga menus.

local logger = require("logger")
local UIManager = require("ui/uimanager")
local ButtonDialog = require("ui/widget/buttondialog")
local Notification = require("ui/widget/notification")
local _ = require("gettext")
local Health = require("lib/bridge_health")

local M = {}

local function liveModule(name)
    for _, mod in ipairs({ "apps/filemanager/filemanager", "apps/reader/readerui" }) do
        local ok, m = pcall(require, mod)
        local found = ok and m and m.instance and m.instance[name]
        if found then return found end
    end
end

local _captured_komga = nil

local function usable(plugin)
    return type(plugin) == "table" and (plugin.settings or plugin.api or plugin.sync) and plugin or nil
end

local function getUpvalueByName(fn, target_name)
    if type(fn) ~= "function" or type(debug) ~= "table" or type(debug.getupvalue) ~= "function" then
        return nil
    end
    local i = 1
    while true do
        local name, val = debug.getupvalue(fn, i)
        if not name then break end
        if name == target_name then return val end
        i = i + 1
    end
    return nil
end

local function extractFromKomgaSpec()
    local ok_s, Sources = pcall(require, "lib/bookshelf_sources")
    local komga_spec = ok_s and Sources and Sources.get and Sources.get("komga")
    if not (komga_spec and komga_spec.fetch) then return nil end
    local liveFn = getUpvalueByName(komga_spec.fetch, "livePlugin")
    if type(liveFn) == "function" then
        local p = getUpvalueByName(liveFn, "registered_plugin")
        if not usable(p) then
            local ok_l, res = pcall(liveFn)
            if ok_l then p = res end
        end
        if usable(p) then return p end
    end
    return nil
end

local function hookBookshelfInstance(bs)
    if bs and not bs._bridge_source_changed_hooked then
        bs._bridge_source_changed_hooked = true
        local orig_sc = bs.sourceChanged
        if type(orig_sc) == "function" then
            bs.sourceChanged = function(self_bs, id, ...)
                local res = orig_sc(self_bs, id, ...)
                if id == "komga" or id == "opds" then
                    pcall(orig_sc, self_bs, "hybrid", ...)
                end
                return res
            end
        end
    end
end

local function hookBookshelfRegister()
    hookBookshelfInstance(liveModule("bookshelf"))
    for k, v in pairs(package.loaded) do
        if type(k) == "string" and k:find("core/bookshelf") and type(v) == "table" and v.register then
            if not v._bridge_register_hooked then
                v._bridge_register_hooked = true
                local orig_reg = v.register
                v.register = function(bookshelf, plugin)
                    if usable(plugin) then _captured_komga = plugin end
                    hookBookshelfInstance(bookshelf)
                    return orig_reg(bookshelf, plugin)
                end
            end
        end
    end
end

local function hookSourcesChanged()
    local ok_s, Sources = pcall(require, "lib/bookshelf_sources")
    if ok_s and Sources and type(Sources.changed) == "function" and not Sources._bridge_changed_hooked then
        Sources._bridge_changed_hooked = true
        local orig_changed = Sources.changed
        Sources.changed = function(id, ...)
            local res = orig_changed(id, ...)
            if id == "komga" or id == "opds" then
                pcall(orig_changed, "hybrid", ...)
            end
            return res
        end
    end
end

local function getKomgaPlugin()
    local live = liveModule("kokomga")
    if usable(live) then
        _captured_komga = live
        return live
    end

    local ext = extractFromKomgaSpec()
    if usable(ext) then
        _captured_komga = ext
        return ext
    end

    if usable(_captured_komga) then return _captured_komga end

    local ok_p, PluginLoader = pcall(require, "pluginloader")
    local loaded = ok_p and PluginLoader and PluginLoader.loaded_plugins or nil
    local p = loaded and loaded["kokomga"]
    if usable(p) then
        _captured_komga = p
        return p
    end

    for k, v in pairs(package.loaded) do
        if type(k) == "string" and k:find("kokomga") and usable(v) then
            _captured_komga = v
            return v
        end
    end

    return (type(live) == "table" and live) or (type(p) == "table" and p) or (type(_captured_komga) == "table" and _captured_komga) or nil
end

M.getKomgaPlugin = getKomgaPlugin
M.getKokomgaPlugin = getKomgaPlugin
M.hookSourcesChanged = hookSourcesChanged
M.hookBookshelfRegister = hookBookshelfRegister

local function findKokomgaMenu()
    for k, v in pairs(package.loaded) do
        if type(k) == "string" and k:find("ui/menus/menu") and type(v) == "table" and v.createSettingsMenu then
            return v
        end
    end
    local komga = getKomgaPlugin()
    if komga and komga.menu then
        return getmetatable(komga.menu) or komga.menu
    end
    local ok_m, KokomgaMenu = pcall(require, "ui/menus/menu")
    if ok_m and KokomgaMenu and KokomgaMenu.createSettingsMenu then
        return KokomgaMenu
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- 1. Patch Bookshelf Settings Menu
-- ---------------------------------------------------------------------------

function M.patchBookshelfSettings(profiles_mod)
    local ok_s, Settings = pcall(require, "lib/bookshelf_settings")
    if not (ok_s and Settings and Settings._librarySubItems) then return end
    if Settings._bridge_patched then return end
    Settings._bridge_patched = true

    local orig_librarySubItems = Settings._librarySubItems
    Settings._librarySubItems = function(self_s)
        local items = orig_librarySubItems(self_s) or {}

        -- Insert "Switch Komga server / network…"
        local switch_item = {
            text      = _("Switch Komga server / network") .. "…",
            help_text = _("Switch between saved Komga server networks and profiles (e.g., Home vs University). Updates Kokomga, OPDS catalog, and all hybrid shelves together."),
            callback  = function(touchmenu_instance)
                if touchmenu_instance then UIManager:close(touchmenu_instance) end
                UIManager:nextTick(function()
                    profiles_mod.showNetworkProfilesDialog()
                end)
            end,
        }

        table.insert(items, switch_item)
        return items
    end

    logger.info("[Bridge] Patched Bookshelf Settings menu with network switcher")
end

-- ---------------------------------------------------------------------------
-- 2. Patch Kokomga Options Menu
-- ---------------------------------------------------------------------------

function M.patchKokomgaMenu(profiles_mod)
    local KokomgaMenu = findKokomgaMenu()
    if not (KokomgaMenu and KokomgaMenu.createSettingsMenu) then return end
    if KokomgaMenu._bridge_patched then return end
    KokomgaMenu._bridge_patched = true

    local orig_createSettingsMenu = KokomgaMenu.createSettingsMenu
    KokomgaMenu.createSettingsMenu = function(self_m)
        local ok, menu = pcall(orig_createSettingsMenu, self_m)
        if not ok or type(menu) ~= "table" then
            logger.warn("[Bridge] Error in Kokomga createSettingsMenu:", tostring(menu))
            menu = {}
        end

        local found = false
        for i = 1, #menu do
            local section = menu[i]
            if section.text == "Server Setup" or section.text == _("Server Setup") or (section.text and section.text:find("Setup")) then
                if section.sub_item_table_func and not section._bridge_setup_patched then
                    section._bridge_setup_patched = true
                    local orig_sub = section.sub_item_table_func
                    section.sub_item_table_func = function()
                        local ok_s, sub_items = pcall(orig_sub)
                        if not ok_s then
                            logger.warn("[Bridge] Server Setup orig_sub failed:", tostring(sub_items))
                        end
                        sub_items = (ok_s and type(sub_items) == "table") and sub_items or {}
                        table.insert(sub_items, 1, {
                            text = _("Switch Server / Network Profiles…"),
                            keep_menu_open = true,
                            callback = function()
                                profiles_mod.showNetworkProfilesDialog()
                            end,
                        })
                        table.insert(sub_items, 2, {
                            text_func = function()
                                local ok_sq, SyncQueue = pcall(require, "lib/bridge_sync_queue")
                                local count = (ok_sq and SyncQueue and SyncQueue.count) and SyncQueue.count() or 0
                                if count > 0 then
                                    return string.format(_("Offline Sync Queue (%d pending)"), count)
                                else
                                    return _("Offline Sync Queue (empty)")
                                end
                            end,
                            help_text = _("Pushes buffered offline reading progress and finished book actions to the Komga server."),
                            keep_menu_open = true,
                            callback = function(touchmenu_instance)
                                local ok_sq, SyncQueue = pcall(require, "lib/bridge_sync_queue")
                                if ok_sq and SyncQueue then
                                    local count = SyncQueue.count and SyncQueue.count() or 0
                                    if count == 0 then
                                        UIManager:show(Notification:new{ text = _("Offline sync queue is empty.") })
                                        return
                                    end
                                    local ok_h, health_mod = pcall(require, "lib/bridge_health")
                                    local reachable = true
                                    if ok_h and health_mod and health_mod.isServerReachable then
                                        reachable = health_mod.isServerReachable()
                                    end
                                    if not reachable then
                                        UIManager:show(Notification:new{ text = _("Server unreachable. Actions will sync automatically when reconnected.") })
                                        return
                                    end
                                    UIManager:show(Notification:new{ text = string.format(_("Syncing %d pending action(s)..."), count) })
                                    local api = (self_m and self_m.plugin and self_m.plugin.api) or (getKomgaPlugin() and getKomgaPlugin().api)
                                    SyncQueue.flush(api, function(success, res)
                                        if success then
                                            if type(res) == "table" then
                                                local pushed = res.pushed or 0
                                                local pruned = res.pruned or 0
                                                if pruned > 0 then
                                                    UIManager:show(Notification:new{ text = string.format(_("Successfully synced %d action(s), pruned %d stale record(s)."), pushed, pruned) })
                                                else
                                                    UIManager:show(Notification:new{ text = string.format(_("Successfully synced %d action(s) to Komga."), pushed) })
                                                end
                                            else
                                                UIManager:show(Notification:new{ text = string.format(_("Successfully synced %s actions to Komga."), tostring(res)) })
                                            end
                                        else
                                            UIManager:show(Notification:new{ text = string.format(_("Sync paused: %s"), tostring(res)) })
                                        end
                                        if touchmenu_instance and touchmenu_instance.updateItems then
                                            pcall(touchmenu_instance.updateItems, touchmenu_instance)
                                        end
                                    end)
                                end
                            end,
                        })
                        return sub_items
                    end
                    found = true
                end
            elseif section.text == "Sync & Reading" or section.text == _("Sync & Reading")
                or section.text == "Options" or section.text == _("Options")
                or (type(section.text) == "string" and section.text:find("Option"))
            then
                if section.sub_item_table_func and not section._bridge_options_patched then
                    section._bridge_options_patched = true
                    local orig_sub_opt = section.sub_item_table_func
                    section.sub_item_table_func = function()
                        local ok_s, sub_items = pcall(orig_sub_opt)
                        if not ok_s then
                            logger.warn("[Bridge] Options orig_sub_opt failed:", tostring(sub_items))
                        end
                        sub_items = (ok_s and type(sub_items) == "table") and sub_items or {}

                        local rtl_idx = nil
                        for idx, item in ipairs(sub_items) do
                            if item.text and (item.text == "Auto RTL for Komga books" or item.text == _("Auto RTL for Komga books") or item.text:find("Auto RTL")) then
                                rtl_idx = idx
                                break
                            end
                        end

                        local adv_item = {
                            text = _("Auto RTL Advanced (Manga only)"),
                            help_text = _("Automatically sets RTL for Manga (CBZ/CBR and scanned PDFs) while keeping Light Novels (EPUBs and text PDFs) in normal LTR reading order."),
                            checked_func = function()
                                return G_reader_settings and G_reader_settings:isTrue("bridge_auto_rtl_advanced")
                            end,
                            keep_menu_open = true,
                            callback = function(touchmenu_instance)
                                local curr = G_reader_settings and G_reader_settings:isTrue("bridge_auto_rtl_advanced")
                                local new_val = not curr
                                if G_reader_settings then
                                    G_reader_settings:saveSetting("bridge_auto_rtl_advanced", new_val)
                                    pcall(function() G_reader_settings:flush() end)
                                end
                                local plug = (self_m and self_m.plugin) or getKomgaPlugin()
                                if new_val and plug and plug.settings and plug.settings.auto_rtl_direction then
                                    plug.settings.auto_rtl_direction = false
                                    pcall(function() plug:saveSettings() end)
                                end
                                if touchmenu_instance and touchmenu_instance.updateItems then
                                    pcall(touchmenu_instance.updateItems, touchmenu_instance)
                                end
                            end,
                        }

                        local defer_item = {
                            text = _("Defer reading progress sync (idle/close only)"),
                            help_text = _("Prevents page-turn latency by debouncing Komga progress updates until 5 seconds of reading inactivity or document close."),
                            checked_func = function()
                                if G_reader_settings and G_reader_settings.readSetting then
                                    local val = G_reader_settings:readSetting("bridge_defer_progress_sync")
                                    if val ~= nil then return val == true end
                                end
                                return true
                            end,
                            keep_menu_open = true,
                            callback = function(touchmenu_instance)
                                local curr = true
                                if G_reader_settings and G_reader_settings.readSetting then
                                    local val = G_reader_settings:readSetting("bridge_defer_progress_sync")
                                    if val ~= nil then curr = (val == true) end
                                end
                                local new_val = not curr
                                if G_reader_settings then
                                    G_reader_settings:saveSetting("bridge_defer_progress_sync", new_val)
                                    pcall(function() G_reader_settings:flush() end)
                                end
                                if touchmenu_instance and touchmenu_instance.updateItems then
                                    touchmenu_instance:updateItems()
                                end
                            end,
                        }

                        local long_strip_item = {
                            text = _("Auto Long-Strip Scroll Mode"),
                            help_text = _("Automatically enables continuous vertical scrolling, fit-to-content-width zoom, and LTR order for long-strip/webtoon comics without affecting normal manga."),
                            checked_func = function()
                                if G_reader_settings and G_reader_settings.readSetting then
                                    return G_reader_settings:readSetting("bridge_auto_long_strip") ~= false
                                end
                                return true
                            end,
                            keep_menu_open = true,
                            callback = function(touchmenu_instance)
                                local curr = true
                                if G_reader_settings and G_reader_settings.readSetting then
                                    curr = G_reader_settings:readSetting("bridge_auto_long_strip") ~= false
                                end
                                local new_val = not curr
                                if G_reader_settings then
                                    G_reader_settings:saveSetting("bridge_auto_long_strip", new_val)
                                    pcall(function() G_reader_settings:flush() end)
                                end
                                if touchmenu_instance and touchmenu_instance.updateItems then
                                    touchmenu_instance:updateItems()
                                end
                            end,
                        }

                        if rtl_idx then
                            table.insert(sub_items, rtl_idx + 1, adv_item)
                            table.insert(sub_items, rtl_idx + 2, long_strip_item)
                            table.insert(sub_items, rtl_idx + 3, defer_item)
                        else
                            table.insert(sub_items, adv_item)
                            table.insert(sub_items, long_strip_item)
                            table.insert(sub_items, defer_item)
                        end
                        return sub_items
                    end
                end
            end
        end

        if not found and #menu > 0 then
            table.insert(menu, 1, {
                text = _("Switch Server / Network Profiles…"),
                keep_menu_open = true,
                callback = function()
                    profiles_mod.showNetworkProfilesDialog()
                end,
            })
        end

        return menu
    end

    logger.info("[Bridge] Patched Kokomga Settings menu with network switcher and Auto RTL Advanced")
end

-- ---------------------------------------------------------------------------
-- 3. Enhance Komga Shelf Source with Library Selection
-- ---------------------------------------------------------------------------

function M.enhanceKomgaShelfSource(_profiles_mod)
    local ok_s, Sources = pcall(require, "lib/bookshelf_sources")
    if not (ok_s and Sources and Sources.get) then return end

    local komga_spec = Sources.get("komga")
    if not (komga_spec and komga_spec.pick) then return end
    if komga_spec._bridge_pick_patched then return end
    komga_spec._bridge_pick_patched = true

    local orig_pick = komga_spec.pick
    komga_spec.pick = function(draft, done)
        draft = type(draft) == "table" and draft or {}
        draft.source = type(draft.source) == "table" and draft.source or {}
        local komga = getKomgaPlugin()
        local libraries = nil
        local reachable = (not Health or not Health.isServerReachable or Health.isServerReachable())
        if reachable and komga and komga.api and type(komga.api.get_libraries) == "function" then
            local ok_l, res = pcall(komga.api.get_libraries, komga.api)
            if ok_l and type(res) == "table" then
                libraries = res
            elseif not ok_l then
                logger.warn("[Bridge] komga.api.get_libraries failed:", tostring(res))
            end
        end

        if not libraries or #libraries == 0 then
            return orig_pick(draft, done)
        end

        local d = nil
        -- Offer "All Libraries" vs specific library
        local buttons = {
            {
                {
                    text = _("All Libraries (All Series)"),
                    callback = function()
                        if d then UIManager:close(d); d = nil end
                        draft.source.library_id = nil
                        draft.source.library_names = nil
                        orig_pick(draft, done)
                    end,
                },
            },
        }

        for _, lib in ipairs(libraries) do
            if type(lib) == "table" and lib.id ~= nil then
                local l = lib
                buttons[#buttons + 1] = {
                    {
                        text = l.name or tostring(l.id),
                        callback = function()
                            if d then UIManager:close(d); d = nil end
                            draft.source.list = "all_series"
                            draft.source.library_id = { l.id }
                            draft.source.library_names = { [l.id] = l.name or tostring(l.id) }
                            draft.label = l.name or tostring(l.id)
                            done()
                        end,
                    },
                }
            end
        end

        buttons[#buttons + 1] = {
            {
                text = _("Other Komga Lists (Keep Reading, On Deck…)"),
                callback = function()
                    if d then UIManager:close(d); d = nil end
                    orig_pick(draft, done)
                end,
            },
        }

        buttons[#buttons + 1] = {
            {
                text = _("Cancel"),
                callback = function()
                    if d then UIManager:close(d); d = nil end
                    done(false)
                end,
            },
        }

        d = ButtonDialog:new{
            title = _("Select Komga Shelf Content"),
            buttons = buttons,
        }
        UIManager:show(d)
    end

    if komga_spec.editor_rows and not komga_spec._bridge_editor_rows_patched then
        komga_spec._bridge_editor_rows_patched = true
        local orig_editor_rows = komga_spec.editor_rows
        komga_spec.editor_rows = function(draft)
            local rows = orig_editor_rows and orig_editor_rows(draft) or {}
            if draft and draft.source and draft.source.kind == "komga" then
                if #rows < 3 then
                    rows[#rows + 1] = {
                        {
                            text = _("Include local library (Convert to Hybrid)"),
                            callback = function(d, done)
                                d.source.kind = "hybrid"
                                d.source.remote_kind = "komga"
                                done()
                            end,
                        },
                    }
                elseif #rows > 0 and #rows[#rows] < 3 then
                    table.insert(rows[#rows], {
                        text = _("Convert to Hybrid"),
                        callback = function(d, done)
                            d.source.kind = "hybrid"
                            d.source.remote_kind = "komga"
                            done()
                        end,
                    })
                end
            end
            return rows
        end
    end

    logger.info("[Bridge] Enhanced Komga shelf source with library picker and hybrid conversion")
end

-- ---------------------------------------------------------------------------
-- 4. Fix Spring Boot Sort Encoding Bug in KomgaAPI
-- ---------------------------------------------------------------------------

local function patchApiTable(target)
    if not (target and target.get_books_for_series) then return false end
    if target._bridge_sort_patched then return true end
    target._bridge_sort_patched = true

    local orig_get_books = target.get_books_for_series
    target.get_books_for_series = function(self, series_id, filters, page, size)
        -- Komga server defaults to metadata.numberSort,asc for series books.
        -- When { sort = "metadata.numberSort,asc" } is passed, escape_uri escapes ',' as '%2C',
        -- which breaks Spring Boot's SortHandlerMethodArgumentResolver (yielding HTTP 500/400).
        if type(filters) == "table" and filters.sort then
            local clean = {}
            for k, v in pairs(filters) do clean[k] = v end
            clean.sort = nil
            return orig_get_books(self, series_id, clean, page, size)
        end
        return orig_get_books(self, series_id, filters, page, size)
    end
    return true
end

function M.patchKomgaApi()
    local patched_any = false

    -- 1. Scan package.loaded for any core/api module (avoid blind require/package.loadlib probes)
    for k, v in pairs(package.loaded) do
        if type(k) == "string" and k:find("core/api") and type(v) == "table" then
            if patchApiTable(v) then patched_any = true end
        end
    end

    -- 2. Check live plugin instance and its metatable
    local komga = getKomgaPlugin()
    if komga and komga.api then
        if patchApiTable(komga.api) then patched_any = true end
        if patchApiTable(getmetatable(komga.api)) then patched_any = true end
    end

    -- 3. Hook KomgaPlugin.init and initAPI on prototype so subsequent instances/re-inits are automatically patched
    local ok_p, PluginLoader = pcall(require, "pluginloader")
    local loaded = ok_p and PluginLoader and PluginLoader.loaded_plugins or nil
    local proto = loaded and loaded["kokomga"]
    if proto then
        if proto.initAPI and not proto._bridge_initapi_hooked then
            proto._bridge_initapi_hooked = true
            local orig_init_api = proto.initAPI
            proto.initAPI = function(self_k)
                orig_init_api(self_k)
                if self_k.api then
                    patchApiTable(self_k.api)
                    patchApiTable(getmetatable(self_k.api))
                end
            end
        end
        if proto.init and not proto._bridge_init_api_hooked then
            proto._bridge_init_api_hooked = true
            local orig_init = proto.init
            proto.init = function(self_k, ...)
                orig_init(self_k, ...)
                if self_k.api then
                    patchApiTable(self_k.api)
                    patchApiTable(getmetatable(self_k.api))
                end
            end
        end
    end

    if patched_any then
        logger.info("[Bridge] Patched KomgaAPI:get_books_for_series to fix Spring Boot sort encoding")
    end
end

-- ---------------------------------------------------------------------------
-- 5. Patch Kokomga Auto-RTL for CBZ/PDF Only (Fork Alignment)
-- ---------------------------------------------------------------------------

local function getPageWordCount(document, pageno)
    if not (document and pageno) then return 0 end
    local text_boxes = nil

    if document.getPageText and type(document.getPageText) == "function" then
        local ok, res = pcall(document.getPageText, document, pageno)
        if ok and res then text_boxes = res end
    end

    if not text_boxes then
        local backend = document._document or document
        if backend and backend.openPage and type(backend.openPage) == "function" then
            local ok_p, page = pcall(backend.openPage, backend, pageno)
            if ok_p and page then
                if page.getPageText and type(page.getPageText) == "function" then
                    local ok_t, res = pcall(page.getPageText, page)
                    if ok_t and res then text_boxes = res end
                end
                pcall(page.close, page)
            end
        end
    end

    if not text_boxes then return 0 end

    if type(text_boxes) == "string" then
        local _, count = text_boxes:gsub("%S+", "")
        return count
    end

    if type(text_boxes) == "table" then
        local count = 0
        for _, line in ipairs(text_boxes) do
            if type(line) == "table" then
                if #line > 0 then
                    count = count + #line
                elseif line.text and type(line.text) == "string" then
                    local _, c = line.text:gsub("%S+", "")
                    count = count + c
                end
            elseif type(line) == "string" then
                local _, c = line:gsub("%S+", "")
                count = count + c
            end
        end
        return count
    end

    return 0
end

local function isTextPdf(document)
    if not document then return false end

    local total_pages = 1
    if document.page_count and type(document.page_count) == "number" then
        total_pages = document.page_count
    elseif document.getPageCount and type(document.getPageCount) == "function" then
        local ok, count = pcall(document.getPageCount, document)
        if ok and type(count) == "number" then total_pages = count end
    end

    -- Sample pages across the first 10 pages to avoid front-cover and illustration bias
    local pages_to_check = {}
    if total_pages <= 3 then
        for p = 1, total_pages do pages_to_check[#pages_to_check + 1] = p end
    else
        local candidates = { 2, 3, 5, 8 }
        for _, p in ipairs(candidates) do
            if p <= total_pages then
                pages_to_check[#pages_to_check + 1] = p
            end
        end
    end

    for _, pageno in ipairs(pages_to_check) do
        local words = getPageWordCount(document, pageno)
        if words > 20 then
            return true, words
        end
    end

    return false, 0
end

local function isMangaDocument(document, filepath)
    if type(filepath) ~= "string" then return false end
    local lower = filepath:lower()

    -- 1. CBZ / CBR / ZIP / RAR are always manga / comics
    if lower:match("%.cbz$") or lower:match("%.cbr$") or lower:match("%.zip$") or lower:match("%.rar$") then
        return true
    end

    -- 2. EPUB / MOBI / AZW3 / FB2 / TXT / HTML are reflowable text (Light Novels / Books)
    if lower:match("%.epub$") or lower:match("%.mobi$") or lower:match("%.azw3?$")
        or lower:match("%.fb2$") or lower:match("%.txt$") or lower:match("%.html?$") then
        return false
    end

    -- 3. PDF: check if it's a text PDF (>20 words per page) or scanned comic/manga (<=20 words per page)
    if lower:match("%.pdf$") then
        local is_text, word_count = isTextPdf(document)
        if is_text then
            logger.info(string.format("[Bridge] PDF has %d words on sampled page (>20) -> Light Novel (LTR)", word_count))
            return false
        else
            logger.info(string.format("[Bridge] PDF has %d words on sampled page (<=20) -> Manga/Comic (RTL)", word_count))
            return true
        end
    end

    if document and document.is_flow_document then
        return false
    end

    return false
end

local function copy_file(src, dst)
    if type(src) ~= "string" or type(dst) ~= "string" or src == "" or dst == "" then return false end
    local ok_u, util = pcall(require, "util")
    if ok_u and util and util.makePath then
        local dest_dir = dst:match("^(.*)/[^/]+$")
        if dest_dir then pcall(util.makePath, dest_dir .. "/") end
    end

    local ok_fu, ffiutil = pcall(require, "ffi/util")
    if ok_fu and ffiutil and ffiutil.copyFile then
        local ok, res = pcall(ffiutil.copyFile, src, dst)
        if ok and res == true then return true end
    end

    local rf = io.open(src, "rb")
    if not rf then return false end
    local tmp = dst .. ".tmp"
    local wf = io.open(tmp, "wb")
    if not wf then
        rf:close()
        return false
    end
    local write_ok = true
    while true do
        local chunk = rf:read(65536)
        if not chunk then break end
        local ok_w = wf:write(chunk)
        if not ok_w then
            write_ok = false
            break
        end
    end
    rf:close()
    if write_ok then
        write_ok = (wf:flush() ~= nil)
    end
    local close_ok = wf:close()
    if not write_ok or not close_ok then
        pcall(os.remove, tmp)
        return false
    end
    local ren_ok = os.rename(tmp, dst)
    if not ren_ok then
        pcall(os.remove, tmp)
        return false
    end
    return true
end

local _dir_cover_cache = {}

function M.clearDirectoryCoverCache()
    _dir_cover_cache = {}
end

local function getDirectoryCover(filepath)
    if type(filepath) ~= "string" or filepath == "" then return nil end
    local dir = filepath:match("^(.*)/[^/]+$")
    if not dir or dir == "" then return nil end

    if _dir_cover_cache[dir] ~= nil then
        return _dir_cover_cache[dir] or nil
    end

    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    local candidates = { ".cover.jpg", ".cover.png", ".cover.webp", ".cover", "cover.jpg", "cover.png", "folder.jpg" }
    for _, name in ipairs(candidates) do
        local p = dir .. "/" .. name
        if ok_lfs and lfs then
            local attr_fn = lfs.symlinkattributes or lfs.attributes
            local ok_a, mode = pcall(attr_fn, p, "mode")
            if ok_a and mode == "file" then
                _dir_cover_cache[dir] = p
                return p
            end
        else
            local f = io.open(p, "rb")
            if f then
                f:close()
                _dir_cover_cache[dir] = p
                return p
            end
        end
    end
    _dir_cover_cache[dir] = false
    return nil
end

M.copy_file = copy_file
M.getDirectoryCover = getDirectoryCover
M.getPageWordCount = getPageWordCount
M.isTextPdf = isTextPdf
M.isMangaDocument = isMangaDocument

function M.handleAutoRtlAdvanced(ui)
    if not (G_reader_settings and G_reader_settings:isTrue("bridge_auto_rtl_advanced")) then
        return false
    end

    if not ui then
        local ok_r, RUI = pcall(require, "apps/reader/readerui")
        ui = ok_r and RUI and RUI.instance
    end
    if not (ui and ui.view and ui.document) then return false end

    local document = ui.document
    local filepath = document.file
    local is_manga = isMangaDocument(document, filepath)

    local target_order = is_manga and true or false
    local order_changed = false

    if ui.view.inverse_reading_order ~= target_order then
        logger.info(string.format("[Bridge] Auto-RTL Advanced: setting %s to %s reading order",
            is_manga and "Manga" or "Light Novel",
            target_order and "RTL" or "LTR"
        ))
        if type(ui.view.onToggleReadingOrder) == "function" then
            ui.view:onToggleReadingOrder(target_order)
        else
            ui.view.inverse_reading_order = target_order
            if type(ui.view.setupTouchZones) == "function" then
                ui.view:setupTouchZones()
            elseif ui.rolling and type(ui.rolling.setupTouchZones) == "function" then
                ui.rolling:setupTouchZones()
            elseif ui.paging and type(ui.paging.setupTouchZones) == "function" then
                ui.paging:setupTouchZones()
            end
        end
        if ui.doc_settings then
            pcall(function() ui.doc_settings:saveSetting("inverse_reading_order", target_order) end)
            pcall(function() ui.doc_settings:flush() end)
        end
        order_changed = true
    end

    -- Always ensure touch zones are synchronized with current inverse_reading_order
    if type(ui.view.setupTouchZones) == "function" then
        ui.view:setupTouchZones()
    elseif ui.rolling and type(ui.rolling.setupTouchZones) == "function" then
        ui.rolling:setupTouchZones()
    elseif ui.paging and type(ui.paging.setupTouchZones) == "function" then
        ui.paging:setupTouchZones()
    end

    return order_changed
end

local _suspend_in_progress = false
local _suspend_started_at = 0
local MAX_SUSPEND_TTL = 30
local _resume_cooldown_until = 0

local function isLifecycleCooldown()
    if _suspend_in_progress then
        if _suspend_started_at > 0 and (os.time() - _suspend_started_at) > MAX_SUSPEND_TTL then
            _suspend_in_progress = false
        else
            return true
        end
    end
    return os.time() < _resume_cooldown_until
end

local function isNetworkOffline()
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_nm and NetworkMgr then
        if NetworkMgr.isConnected then
            return not NetworkMgr:isConnected()
        elseif NetworkMgr.isOnline then
            return not NetworkMgr:isOnline()
        end
    end
    return false
end

local function hookOnReaderReady(proto)
    if not proto or proto._bridge_rtl_hooked then return end
    if type(proto.onReaderReady) ~= "function" then return end
    proto._bridge_rtl_hooked = true

    local orig_onReaderReady = proto.onReaderReady
    proto.onReaderReady = function(self_k, ...)
        local document = self_k.ui and self_k.ui.document
        local filepath = document and document.file
        local is_manga = isMangaDocument(document, filepath)

        local saved_rtl = nil
        local adv_active = G_reader_settings and G_reader_settings:isTrue("bridge_auto_rtl_advanced")
        if adv_active and self_k.settings and self_k.settings.auto_rtl_direction and not is_manga then
            -- Temporarily suppress standard auto_rtl_direction during onReaderReady for Light Novels
            saved_rtl = self_k.settings.auto_rtl_direction
            self_k.settings.auto_rtl_direction = false
        end

        local ok, res = pcall(orig_onReaderReady, self_k, ...)

        if saved_rtl ~= nil then
            self_k.settings.auto_rtl_direction = saved_rtl
        end

        if adv_active then
            M.handleAutoRtlAdvanced(self_k.ui)
        end

        local function deferredFlushCheck()
            local ok_h, health_mod = pcall(require, "lib/bridge_health")
            if not isLifecycleCooldown() and not isNetworkOffline() and ok_h and health_mod and health_mod.isServerReachable and health_mod.isServerReachable() then
                local ok_sq, SyncQueue = pcall(require, "lib/bridge_sync_queue")
                if ok_sq and SyncQueue and SyncQueue.hasPending and SyncQueue.hasPending() then
                    pcall(SyncQueue.flush, self_k.api)
                end
            end
        end
        if UIManager and type(UIManager.scheduleIn) == "function" then
            UIManager:scheduleIn(2.0, deferredFlushCheck)
        else
            deferredFlushCheck()
        end

        if not ok then
            logger.warn("[Bridge] Error in patched Kokomga onReaderReady:", tostring(res))
            return nil
        end
        return res
    end
    logger.info("[Bridge] Patched KokomgaPlugin:onReaderReady for Auto-RTL Advanced and sync queue flush")
end

local function hookScreensaverCover(proto)
    if not proto or proto._bridge_screensaver_hooked then return end
    proto._bridge_screensaver_hooked = true

    if type(proto.applyBookCoverToScreensaver) == "function" then
        local orig_apply = proto.applyBookCoverToScreensaver
        proto.applyBookCoverToScreensaver = function(self_k, target_path)
            local ok_p, PluginLoader = pcall(require, "pluginloader")
            local loaded = ok_p and PluginLoader and PluginLoader.loaded_plugins
            local bcs = loaded and (loaded["boox-cover-sync"] or loaded["boox_cover_sync"])
            if bcs and bcs.enabled and bcs ~= false then
                -- boox-cover-sync handles screensaver synchronization directly
                return
            end

            local ui = self_k.ui
            local filepath = target_path or (ui and ui.document and ui.document.file)
            if filepath and isMangaDocument(ui and ui.document, filepath) then
                local series_cover = getDirectoryCover(filepath)
                local dest = (self_k.settings and self_k.settings.boox_screensaver_path) or "/sdcard/Pictures/Screensaver/koreaderCover.png"
                if series_cover and copy_file(series_cover, dest) then
                    logger.info("[Bridge] Copied Manga series directory cover to Boox screensaver path:", series_cover, "->", dest)
                    return
                end
                logger.info("[Bridge] Manga series directory cover not found, falling back to chapter cover")
            end
            return orig_apply(self_k, target_path)
        end
        logger.info("[Bridge] Patched KokomgaPlugin:applyBookCoverToScreensaver for Manga series cover")
    end
end

function M.patchKokomgaAutoRtl()
    -- 1. Hook Reader modules if in reader view
    local ok_rr, ReaderRolling = pcall(require, "apps/reader/modules/readerrolling")
    if ok_rr and ReaderRolling and not ReaderRolling._bridge_rtl_hooked then
        ReaderRolling._bridge_rtl_hooked = true
        local orig_rr_ready = ReaderRolling.onReaderReady
        ReaderRolling.onReaderReady = function(self_rr, ...)
            if orig_rr_ready then orig_rr_ready(self_rr, ...) end
            M.handleAutoRtlAdvanced(self_rr.ui)
        end
    end

    local ok_rp, ReaderPaging = pcall(require, "apps/reader/modules/readerpaging")
    if ok_rp and ReaderPaging and not ReaderPaging._bridge_rtl_hooked then
        ReaderPaging._bridge_rtl_hooked = true
        local orig_rp_ready = ReaderPaging.onReaderReady
        ReaderPaging.onReaderReady = function(self_rp, ...)
            if orig_rp_ready then orig_rp_ready(self_rp, ...) end
            M.handleAutoRtlAdvanced(self_rp.ui)
            local ok_ls, LongStrip = pcall(require, "lib/bridge_long_strip")
            if ok_ls and LongStrip and LongStrip.applyIfNeeded then
                LongStrip.applyIfNeeded(self_rp.ui)
            end
        end
    end

    local ok_r, ReaderUI = pcall(require, "apps/reader/readerui")
    if ok_r and ReaderUI and ReaderUI.instance then
        M.handleAutoRtlAdvanced(ReaderUI.instance)
        local ok_ls, LongStrip = pcall(require, "lib/bridge_long_strip")
        if ok_ls and LongStrip and LongStrip.applyIfNeeded then
            LongStrip.applyIfNeeded(ReaderUI.instance)
        end
    end

    -- 2. Scan loaded plugins for kokomga prototype
    local ok_p, PluginLoader = pcall(require, "pluginloader")
    local loaded = ok_p and PluginLoader and PluginLoader.loaded_plugins or nil
    local proto = loaded and loaded["kokomga"]
    if proto then
        hookOnReaderReady(proto)
        hookScreensaverCover(proto)
        if proto.init and not proto._bridge_init_rtl_hooked then
            proto._bridge_init_rtl_hooked = true
            local orig_init = proto.init
            proto.init = function(self_k, ...)
                _captured_komga = self_k
                orig_init(self_k, ...)
                hookOnReaderReady(self_k)
                hookScreensaverCover(self_k)
            end
        end
    end

    -- 3. Scan live instance
    local live = liveModule("kokomga")
    if live then
        _captured_komga = live
        hookOnReaderReady(live)
        hookScreensaverCover(live)
        hookOnReaderReady(getmetatable(live))
        hookScreensaverCover(getmetatable(live))
    end
end

M.hookScreensaverCover = hookScreensaverCover

-- ---------------------------------------------------------------------------
-- 6. Patch Kokomga Sync for ANR & Offline Protection
-- ---------------------------------------------------------------------------

local function validateKomgaId(id)
    if type(id) == "number" then id = tostring(id) end
    if type(id) == "string" and #id > 0 and #id <= 128 and id:match("^[%w%-_]+$") then
        return id
    end
    return nil
end

local function safeDocPageCount(doc, fallback)
    if doc and type(doc.getPageCount) == "function" then
        local ok_c, cnt = pcall(doc.getPageCount, doc)
        if ok_c and type(cnt) == "number" and cnt > 0 then
            return cnt
        end
    end
    return fallback
end

local function patchSyncTarget(sync_target)
    if not (sync_target and type(sync_target) == "table") then return end
    if sync_target._bridge_anr_patched then return end
    sync_target._bridge_anr_patched = true

    local _ = require("gettext")

    -- 1. promptNextChapter
    if sync_target.promptNextChapter then
        local orig_prompt = sync_target.promptNextChapter
        sync_target.promptNextChapter = function(self_s, ui, show_native_func)
            local reachable, reason = Health.isServerReachable()

            -- 1. Always mark summary as complete in document settings and BookList cache
            if ui and ui.doc_settings then
                local summary = ui.doc_settings:readSetting("summary")
                if type(summary) ~= "table" then summary = {} end
                summary.status = "complete"
                summary.modified = os.date("%Y-%m-%d", os.time())
                ui.doc_settings:saveSetting("summary", summary)
                pcall(function() ui.doc_settings:flush() end)
            end
            if ui and ui.document and ui.document.file then
                pcall(function()
                    local BookList = require("ui/widget/booklist")
                    if BookList and BookList.setBookInfoCacheProperty then
                        BookList.setBookInfoCacheProperty(ui.document.file, "status", "complete")
                    end
                end)
            end

            -- 2. Only enqueue completion directly to SyncQueue when offline/unreachable;
            -- when online, orig_prompt -> pushProgressForDocument dispatches one async PATCH
            -- (and falls back to SyncQueue.enqueue on failure), avoiding concurrent double-pushes.
            if not reachable then
                local filepath = ui and ui.document and ui.document.file
                local book_id = filepath and self_s.getOrMatchBook and self_s:getOrMatchBook(filepath)
                if book_id then
                    local current_page = ui.view and ui.view.state and ui.view.state.page or 1
                    local total_pages = (ui.view and ui.view.state and ui.view.state.page_count)
                        or safeDocPageCount(ui.document, current_page)
                    local SyncQueue = require("lib/bridge_sync_queue")
                    SyncQueue.enqueue("progress", book_id, {
                        page = total_pages,
                        total_pages = total_pages,
                        completed = true,
                        filepath = filepath,
                    })
                    logger.info(string.format("[Bridge] Immediate completion buffered for book %s (page %d/%d, completed=true)",
                        tostring(book_id), total_pages, total_pages))
                end
            end

            -- 3. Offline handling: allow Kokomga to check book_index without hanging on network
            if not reachable then
                logger.info("[Bridge] Komga server unreachable (" .. tostring(reason) .. "), running promptNextChapter in offline mode")
                local orig_resolve = self_s.resolveNextBook
                if orig_resolve then
                    self_s.resolveNextBook = function(self_r, bid)
                        local index = self_r.plugin and self_r.plugin.book_index
                        local known = index and index.getNext(bid)
                        if known then return known, "index" end
                        return nil, known == false and "none" or "offline"
                    end
                end

                local ok, ret = pcall(orig_prompt, self_s, ui, show_native_func)
                if orig_resolve then
                    self_s.resolveNextBook = orig_resolve
                end

                if not ok then
                    logger.err("[Bridge] promptNextChapter offline error:", tostring(ret))
                    if show_native_func then
                        show_native_func()
                        return true
                    end
                    return false
                end
                if not ret and show_native_func then
                    show_native_func()
                    return true
                end
                return ret
            end

            local ok, ret = pcall(orig_prompt, self_s, ui, show_native_func)
            if not ok then
                logger.err("[Bridge] promptNextChapter error:", tostring(ret))
                if show_native_func then
                    show_native_func()
                    return true
                end
                return false
            end
            return ret
        end
    end

    -- 2. preDownloadNextBook
    if sync_target.preDownloadNextBook then
        local orig_predl = sync_target.preDownloadNextBook
        sync_target.preDownloadNextBook = function(self_s, filepath)
            local reachable, reason = Health.isServerReachable()
            if not reachable then
                logger.info("[Bridge] Komga server unreachable (" .. tostring(reason) .. "), skipping preDownloadNextBook")
                return
            end
            return orig_predl(self_s, filepath)
        end
    end

    -- 3. downloadBookCoverIfMissing
    if sync_target.downloadBookCoverIfMissing then
        local orig_dl_cover = sync_target.downloadBookCoverIfMissing
        sync_target.downloadBookCoverIfMissing = function(self_s, book, local_path)
            local reachable = Health.isServerReachable()
            if not reachable then
                logger.info("[Bridge] Komga server unreachable, skipping downloadBookCoverIfMissing")
                return
            end
            return orig_dl_cover(self_s, book, local_path)
        end
    end

    -- 4. downloadSeriesCoverIfMissing
    if sync_target.downloadSeriesCoverIfMissing then
        local orig_dl_series_cover = sync_target.downloadSeriesCoverIfMissing
        sync_target.downloadSeriesCoverIfMissing = function(self_s, book, final_dir, series_title)
            local reachable = Health.isServerReachable()
            if not reachable then
                logger.info("[Bridge] Komga server unreachable, skipping downloadSeriesCoverIfMissing")
                return
            end
            return orig_dl_series_cover(self_s, book, final_dir, series_title)
        end
    end

local _reflow_sync_mod = nil
local function getReflowSync()
    if _reflow_sync_mod ~= nil then return _reflow_sync_mod or nil end
    local ok_rs, mod = pcall(require, "lib/bridge_reflow_sync")
    if ok_rs and mod then
        _reflow_sync_mod = mod
        return mod
    end
    local info = debug and debug.getinfo and debug.getinfo(1, "S")
    local base_dir = info and type(info.source) == "string" and info.source:match("^@(.+)/[^/]+$")
    if base_dir then
        local ok_df, df_mod = pcall(dofile, base_dir .. "/bridge_reflow_sync.lua")
        if ok_df and df_mod then
            _reflow_sync_mod = df_mod
            return df_mod
        end
    end
    _reflow_sync_mod = false
    return nil
end

    -- 5. downloadBook
    if sync_target.downloadBook then
        local orig_dl_book = sync_target.downloadBook
        sync_target.downloadBook = function(self_s, book, series_title, on_success_callback, on_failure_callback, quiet)
            local reachable = Health.isServerReachable()
            if not reachable then
                if self_s.plugin and self_s.plugin.notify then
                    self_s.plugin:notify(_("Komga server is unreachable. Cannot download book."), "error")
                end
                if on_failure_callback then
                    if UIManager and UIManager.nextTick then
                        UIManager:nextTick(function()
                            on_failure_callback("Komga server unreachable")
                        end)
                    else
                        on_failure_callback("Komga server unreachable")
                    end
                end
                return
            end
            local wrapped_success = function(local_path, ...)
                local ReflowSync = getReflowSync()
                if ReflowSync and ReflowSync.seedDownloadProgress and local_path and book then
                    pcall(ReflowSync.seedDownloadProgress, local_path, book)
                end
                if on_success_callback then
                    return on_success_callback(local_path, ...)
                end
            end
            return orig_dl_book(self_s, book, series_title, wrapped_success, on_failure_callback, quiet)
        end
    end

local function readDocPercentFinished(ui)
    if not (ui and ui.doc_settings and ui.doc_settings.readSetting) then return nil end
    local lpct = tonumber(ui.doc_settings:readSetting("percent_finished"))
    if lpct and lpct == lpct and lpct >= 0 and lpct <= 1 then
        return lpct
    end
    return nil
end

local function decodeJsonSafe(body)
    if type(body) ~= "string" or body == "" then return nil end
    local ok_j, json = pcall(require, "json")
    if ok_j and json and type(json.decode) == "function" then
        local ok_d, data = pcall(json.decode, body)
        if ok_d and type(data) == "table" then return data end
    end
    local ok_rj, rapidjson = pcall(require, "rapidjson")
    if ok_rj and rapidjson and type(rapidjson.decode) == "function" then
        local ok_d, data = pcall(rapidjson.decode, body)
        if ok_d and type(data) == "table" then return data end
    end
    return nil
end

local function enqueueDocumentProgress(self_s, ui, SyncQueue, reason_label)
    if not (ui and ui.document) then return false end
    local filepath = ui.document.file
    local book_id = filepath and self_s.getOrMatchBook and self_s:getOrMatchBook(filepath)
    if not book_id then return false end

    local current_page = ui.view and ui.view.state and ui.view.state.page or 1
    local total_pages = (ui.view and ui.view.state and ui.view.state.page_count)
        or safeDocPageCount(ui.document, current_page)
    local is_completed = (total_pages and total_pages > 0 and current_page >= total_pages)
    local lpct = readDocPercentFinished(ui)
    if ui.doc_settings then
        local summary = ui.doc_settings:readSetting("summary")
        if summary and type(summary) == "table" and summary.status == "complete" then
            is_completed = true
        end
        if lpct and lpct >= 0.99 then
            is_completed = true
        end
    end
    local ReflowSync = getReflowSync()
    local is_reflowable = ReflowSync and ReflowSync.isReflowableDocument(filepath) or false
    SyncQueue.enqueue("progress", book_id, {
        page = current_page,
        total_pages = total_pages,
        percent = lpct,
        is_reflowable = is_reflowable,
        completed = is_completed,
        filepath = filepath,
    })
    logger.info(string.format("[Bridge] %s: buffered pushProgressForDocument for book %s (page %d/%d, completed=%s)",
        tostring(reason_label or "Deferred"), tostring(book_id), current_page, total_pages, tostring(is_completed)))
    return true
end

local _recent_push_cache = {}

local function isHealthReachableNoProbe()
    if Health and Health.isReachableFast then
        return Health.isReachableFast()
    end
    if Health and Health.isServerReachable then
        return Health.isServerReachable()
    end
    return true
end

local function dispatchAsyncProgressPush(self_s, book_id, current_page, total_pages, SyncQueue, orig_push, is_quiet, force_completed, filepath, percent_finished, is_reflowable)
    local valid_id = validateKomgaId(book_id)
    local completed = (force_completed == true) or (total_pages and total_pages > 0 and current_page >= total_pages) or false
    local ReflowSync = getReflowSync()
    local reflow = (is_reflowable == true) or (ReflowSync and ReflowSync.isReflowableDocument(filepath)) or false
    local ok_ah, AsyncHttp = pcall(require, "lib/bridge_async_http")
    local api = self_s and self_s.plugin and self_s.plugin.api
    if valid_id and ok_ah and AsyncHttp and AsyncHttp.isAvailable and AsyncHttp.isAvailable()
            and SyncQueue.buildApiRequestOpts and api then
        -- Deduplicate rapid identical progress/completion pushes (e.g. promptNextChapter + KOSync periodic + onCloseDocument)
        local now = os.time()
        local prev = _recent_push_cache[valid_id]
        if prev then
            local age = now - (prev.ts or 0)
            if completed and prev.completed and age < 60 then
                return true
            end
            if not completed and not prev.completed and prev.page == current_page and age < 15 then
                return true
            end
        end
        _recent_push_cache[valid_id] = { page = current_page, completed = completed, ts = now }
        if self_s and self_s.plugin then
            self_s.plugin.komga_pushed_page = current_page
        end

        local function enqueueFallback(code, err_msg)
            _recent_push_cache[valid_id] = nil
            if Health and Health.reportFailure then
                Health.reportFailure(err_msg)
            end
            SyncQueue.enqueue("progress", valid_id, {
                page = current_page,
                total_pages = total_pages,
                percent = percent_finished,
                is_reflowable = reflow,
                completed = completed,
                filepath = filepath,
            })
            logger.warn(string.format("[Bridge] Async pushProgress failed for %s (code=%s, err=%s); queued for retry",
                tostring(valid_id), tostring(code), tostring(err_msg)))
        end

        local function onPushSuccess()
            Health.reportSuccess()
            if SyncQueue.remove then
                pcall(SyncQueue.remove, valid_id)
            end
            if SyncQueue.hasPending() then
                SyncQueue.flush(api)
            end
        end

        local function sendPatch(komga_pages, server_book)
            local payload
            if ReflowSync and ReflowSync.buildPatchPayload then
                payload = ReflowSync.buildPatchPayload({
                    book_id = valid_id,
                    current_page = current_page,
                    total_pages = total_pages,
                    percent_finished = percent_finished,
                    completed = completed,
                    is_reflowable = reflow,
                    filepath = filepath,
                    komga_pages = komga_pages,
                    server_book = server_book,
                })
            elseif completed then
                payload = { completed = true }
            else
                payload = { page = current_page, completed = false }
            end
            local req_opts = SyncQueue.buildApiRequestOpts(
                api,
                "/api/v1/books/" .. valid_id .. "/read-progress",
                "PATCH",
                payload
            )
            if not req_opts then return false end
            return AsyncHttp.requestAsync(req_opts, function(ok, code, _, err_msg)
                if ok then
                    onPushSuccess()
                else
                    enqueueFallback(code, err_msg)
                end
            end)
        end

        local function sendR2Progression(positions_data)
            local r2_payload = ReflowSync and ReflowSync.buildR2ProgressionPayload and ReflowSync.buildR2ProgressionPayload({
                book_id = valid_id,
                positions = positions_data,
                current_page = current_page,
                total_pages = total_pages,
                percent_finished = percent_finished,
            })
            if not r2_payload then return false end
            local req_opts = SyncQueue.buildApiRequestOpts(
                api,
                "/api/v1/books/" .. valid_id .. "/progression",
                "PUT",
                r2_payload
            )
            if not req_opts then return false end
            return AsyncHttp.requestAsync(req_opts, function(ok, code, _, err_msg)
                if ok then
                    Health.reportSuccess()
                    if SyncQueue.hasPending() then
                        SyncQueue.flush(api)
                    end
                elseif tonumber(code) == 409 then
                    Health.reportSuccess()
                    logger.info(string.format("[Bridge] Server progression is newer (HTTP 409) for %s; skipping re-enqueue", tostring(valid_id)))
                else
                    enqueueFallback(code, err_msg)
                end
            end)
        end

        if reflow and not completed and ReflowSync then
            if ReflowSync.needsR2Progression and ReflowSync.needsR2Progression(nil, filepath, valid_id, completed) then
                local cached_pos = ReflowSync.getCachedPositions(valid_id)
                if cached_pos then
                    if sendR2Progression(cached_pos) then
                        return true
                    end
                else
                    local pos_headers = { Accept = ReflowSync.R2_POSITIONS_ACCEPT or "application/vnd.readium.position-list+json" }
                    local pos_opts = SyncQueue.buildApiRequestOpts(api, "/api/v1/books/" .. valid_id .. "/positions", "GET", nil, pos_headers)
                    if pos_opts then
                        local launched = AsyncHttp.requestAsync(pos_opts, function(ok, code, body, err_msg)
                            if ok then
                                local decoded = decodeJsonSafe(body)
                                local cached = decoded and ReflowSync.cachePositions(valid_id, decoded) or nil
                                if cached then
                                    sendR2Progression(cached)
                                else
                                    enqueueFallback(code, "Malformed R2 positions response")
                                end
                            else
                                enqueueFallback(code, err_msg)
                            end
                        end)
                        if launched then
                            return true
                        end
                    end
                end
            else
                local cached_kp = ReflowSync.getCachedPagesCount(valid_id)
                if cached_kp then
                    if sendPatch(cached_kp, nil) then
                        return true
                    end
                else
                    local get_opts = SyncQueue.buildApiRequestOpts(api, "/api/v1/books/" .. valid_id, "GET", nil)
                    if get_opts then
                        local launched = AsyncHttp.requestAsync(get_opts, function(ok, code, body, err_msg)
                            if ok then
                                local server_book = decodeJsonSafe(body)
                                if server_book then
                                    ReflowSync.cacheFromBook(server_book)
                                end
                                sendPatch(nil, server_book)
                            else
                                enqueueFallback(code, err_msg)
                            end
                        end)
                        if launched then
                            return true
                        end
                    end
                end
            end
        else
            if sendPatch(nil, nil) then
                return true
            end
        end
    end
    if not valid_id then
        logger.warn("[Bridge] Rejected invalid book_id in dispatchAsyncProgressPush:", tostring(book_id))
        return false
    end
    return orig_push(self_s, valid_id, current_page, total_pages, is_quiet)
end

    -- 6. pushProgressForDocument
    if sync_target.pushProgressForDocument then
        local orig_push_doc = sync_target.pushProgressForDocument
        local function unscheduleDebounce(self_s)
            if self_s._debounced_progress_timer then
                if UIManager and UIManager.unschedule then
                    pcall(UIManager.unschedule, UIManager, self_s._debounced_progress_timer)
                end
                self_s._debounced_progress_timer = nil
            end
        end

        sync_target.flushDebouncedProgress = function(self_s)
            unscheduleDebounce(self_s)
            if self_s._pending_push_ui then
                local p_ui = self_s._pending_push_ui
                local p_net = self_s._pending_ensure_networking
                self_s._pending_push_ui = nil
                self_s._pending_ensure_networking = nil
                if p_ui and p_ui.document then
                    logger.info("[Bridge] Explicit flush of debounced reading progress")
                    local ok_f, err_f = pcall(sync_target.pushProgressForDocument, self_s, p_ui, false, p_net)
                    if not ok_f then
                        logger.warn("[Bridge] flushDebouncedProgress failed:", tostring(err_f))
                    end
                end
            end
        end

        sync_target.pushProgressForDocument = function(self_s, ui, is_quiet, ensure_networking)
            local defer_enabled = true
            if G_reader_settings and G_reader_settings.readSetting then
                local val = G_reader_settings:readSetting("bridge_defer_progress_sync")
                if val ~= nil then defer_enabled = (val == true) end
            end

            local is_finished = false
            if ui and ui.document then
                local current_page = ui.view and ui.view.state and ui.view.state.page or 1
                local total_pages = (ui.view and ui.view.state and ui.view.state.page_count)
                    or safeDocPageCount(ui.document, 0)
                if total_pages > 0 and current_page >= total_pages then
                    is_finished = true
                end
                if ui.doc_settings then
                    local summary = ui.doc_settings:readSetting("summary")
                    if type(summary) == "table" and summary.status == "complete" then
                        is_finished = true
                    end
                    local lpct = tonumber(ui.doc_settings:readSetting("percent_finished"))
                    if lpct and lpct >= 0.99 then
                        is_finished = true
                    end
                end
            end

            -- Flush prior book's pending progress if switching documents before timer fires
            if self_s._pending_push_ui and self_s._pending_push_ui ~= ui then
                self_s:flushDebouncedProgress()
            end

            -- When reading normally (is_quiet == true), debounce progress push to avoid page turn latency.
            -- Completion events (is_finished == true) must NEVER be debounced.
            -- Enforce a 15s max-wait cap so fast continuous page-turning never starves sync.
            local now_ts = os.time()
            local max_wait_reached = (self_s._first_debounced_at ~= nil) and ((now_ts - self_s._first_debounced_at) >= 15)
            if not is_finished and defer_enabled and is_quiet and not max_wait_reached then
                unscheduleDebounce(self_s)

                if not self_s._first_debounced_at then
                    self_s._first_debounced_at = now_ts
                end
                self_s._pending_push_ui = ui
                self_s._pending_ensure_networking = ensure_networking

                self_s._debounced_progress_timer = function()
                    self_s._debounced_progress_timer = nil
                    self_s._first_debounced_at = nil
                    if self_s._pending_push_ui then
                        local p_ui = self_s._pending_push_ui
                        local p_net = self_s._pending_ensure_networking
                        self_s._pending_push_ui = nil
                        self_s._pending_ensure_networking = nil
                        if p_ui and p_ui.document then
                            logger.info("[Bridge] Executing debounced pushProgressForDocument after 5s idle pause")
                            local ok_f, err_f = pcall(sync_target.pushProgressForDocument, self_s, p_ui, false, p_net)
                            if not ok_f then
                                logger.warn("[Bridge] Debounced pushProgressForDocument failed:", tostring(err_f))
                            end
                        end
                    end
                end

                if UIManager and UIManager.scheduleIn then
                    UIManager:scheduleIn(5, self_s._debounced_progress_timer)
                else
                    self_s._debounced_progress_timer()
                end
                return
            end

            unscheduleDebounce(self_s)
            self_s._first_debounced_at = nil
            self_s._pending_push_ui = nil
            self_s._pending_ensure_networking = nil

            local SyncQueue = require("lib/bridge_sync_queue")
            local is_offline = isNetworkOffline()
            local lifecycle_busy = isLifecycleCooldown()
            local reachable = isHealthReachableNoProbe()
            local cb_active = (self_s.isCircuitBreakerActive and self_s:isCircuitBreakerActive())

            if lifecycle_busy or is_offline or not reachable or cb_active then
                local why = lifecycle_busy and "Lifecycle cooldown" or "Offline/unreachable"
                enqueueDocumentProgress(self_s, ui, SyncQueue, why)
                return
            end

            local filepath = ui and ui.document and ui.document.file
            local book_id = filepath and self_s.getOrMatchBook and self_s:getOrMatchBook(filepath)
            if book_id then
                local current_page = ui.view and ui.view.state and ui.view.state.page or 1
                local total_pages = (ui.view and ui.view.state and ui.view.state.page_count)
                    or safeDocPageCount(ui.document, current_page)
                local lpct = readDocPercentFinished(ui)
                local ReflowSync = getReflowSync()
                local is_reflowable = ReflowSync and ReflowSync.isReflowableDocument(filepath) or false
                return dispatchAsyncProgressPush(self_s, book_id, current_page, total_pages, SyncQueue,
                    function() return orig_push_doc(self_s, ui, is_quiet, ensure_networking) end,
                    is_quiet, is_finished, filepath, lpct, is_reflowable)
            end

            -- No matched book_id for direct push: still flush any pending offline queue items
            if SyncQueue.hasPending() and self_s.plugin and self_s.plugin.api then
                SyncQueue.flush(self_s.plugin.api)
            end

            return orig_push_doc(self_s, ui, is_quiet, ensure_networking)
        end
    end

    -- 7. pushProgress
    if sync_target.pushProgress then
        local orig_push = sync_target.pushProgress
        sync_target.pushProgress = function(self_s, book_id, current_page, total_pages, is_quiet)
            local SyncQueue = require("lib/bridge_sync_queue")
            local is_offline = isNetworkOffline()
            local lifecycle_busy = isLifecycleCooldown()
            local reachable = isHealthReachableNoProbe()
            local cb_active = (self_s.isCircuitBreakerActive and self_s:isCircuitBreakerActive())

            if lifecycle_busy or is_offline or not reachable or cb_active then
                local completed = (total_pages and total_pages > 0 and current_page >= total_pages)
                SyncQueue.enqueue("progress", book_id, {
                    page = current_page,
                    total_pages = total_pages,
                    completed = completed,
                })
                logger.info(string.format("[Bridge] %s: buffered pushProgress for book %s (page %d/%s, completed=%s)",
                    lifecycle_busy and "Lifecycle cooldown" or "Offline/unreachable",
                    tostring(book_id), current_page, tostring(total_pages), tostring(completed)))
                return
            end

            return dispatchAsyncProgressPush(self_s, book_id, current_page, total_pages, SyncQueue, orig_push, is_quiet, false, nil)
        end
    end

    -- 7b. pullProgress (non-blocking async pull on book open + percentage-scaled sync for reflowable documents)
    if sync_target.pullProgress then
        local orig_pull = sync_target.pullProgress
        sync_target.pullProgress = function(self_s, ui, is_manual, ensure_networking)
            local filepath = ui and ui.document and ui.document.file
            local ReflowSync = getReflowSync()
            local is_reflowable = (filepath and ReflowSync and ReflowSync.isReflowableDocument(filepath)) or false
            if not (self_s.plugin and self_s.plugin.settings and self_s.plugin.settings.use_komga_sync) then
                return false
            end
            local api = self_s.plugin.api
            if not (api and filepath) then
                return orig_pull(self_s, ui, is_manual, ensure_networking)
            end

            local book_id = self_s.getOrMatchBook and self_s:getOrMatchBook(filepath)
            local i18n_t = (self_s.plugin.i18n and self_s.plugin.i18n.T) or function(fmt, a, b)
                return tostring(fmt):gsub("%%1", tostring(a or "")):gsub("%%2", tostring(b or ""))
            end
            local i18n_ = (self_s.plugin.i18n and self_s.plugin.i18n._) or _
            if not book_id then
                if is_manual and self_s.plugin.notify then
                    self_s.plugin:notify(i18n_("Click 'Match' first."), "error")
                end
                return false
            end

            local function applyPulledBook(book, b_err)
                -- Ignore stale async response if user already switched/closed the document
                if not (ui and ui.document and ui.document.file == filepath) then
                    return true
                end
                if type(book) ~= "table" then
                    if is_manual and self_s.plugin.notify then
                        self_s.plugin:notify(i18n_t(i18n_("Failed to pull progress - %1"), tostring(b_err)), "error")
                    end
                    return false
                end
                local komga_pages = ReflowSync and ReflowSync.cacheFromBook(book) or nil
                local progress = type(book.readProgress) == "table" and book.readProgress or nil
                if not progress or (not progress.page and progress.completed ~= true) then
                    return true
                end

                local current_page = ui.view and ui.view.state and ui.view.state.page or 1
                local total_pages = (ui.view and ui.view.state and ui.view.state.page_count)
                    or safeDocPageCount(ui.document, current_page)
                local remote_page = tonumber(progress.page)
                local remote_completed = (progress.completed == true)
                local target_page

                if is_reflowable and ReflowSync then
                    -- One-shot guard for freshly download-seeded reflowable books:
                    -- ReaderRolling:_gotoPercent uses doc_height (pixel scroll), so discrete page rounding
                    -- can differ by +-1 from server_page. If the server has not moved since download,
                    -- treat as in-sync without showing a false "Server is ahead" prompt.
                    local seeded_page = ui.doc_settings and ui.doc_settings.readSetting
                        and tonumber(ui.doc_settings:readSetting("bridge_seeded_server_page"))
                    if seeded_page then
                        if ui.doc_settings.saveSetting then
                            ui.doc_settings:saveSetting("bridge_seeded_server_page", nil)
                            if ui.doc_settings.flush then
                                ui.doc_settings:flush()
                            end
                        end
                        if not remote_completed and remote_page and math.floor(remote_page) == math.floor(seeded_page) then
                            if is_manual and self_s.plugin.notify then
                                self_s.plugin:notify(i18n_("Already at server progress"), "info")
                            end
                            return true
                        end
                    end

                    local lpct = readDocPercentFinished(ui)
                    local local_completed = (total_pages > 0 and current_page >= total_pages)
                        or (lpct ~= nil and lpct >= 0.99)
                    if ui.doc_settings then
                        local summary = ui.doc_settings:readSetting("summary")
                        if type(summary) == "table" and summary.status == "complete" then
                            local_completed = true
                        end
                    end
                    if ReflowSync.isInSync(remote_page, remote_completed, komga_pages, current_page, total_pages, lpct, local_completed) then
                        if is_manual and self_s.plugin.notify then
                            self_s.plugin:notify(i18n_("Already at server progress"), "info")
                        end
                        return true
                    end
                    target_page = ReflowSync.scaleFromKomgaPage(remote_page, komga_pages, total_pages, remote_completed)
                else
                    target_page = remote_page or (remote_completed and total_pages) or current_page
                end

                if target_page == current_page then
                    if is_manual and self_s.plugin.notify then
                        self_s.plugin:notify(i18n_("Already at server progress"), "info")
                    end
                    return true
                end

                local ok_pl, PluginLoader = pcall(require, "pluginloader")
                local kosync = ok_pl and PluginLoader and PluginLoader.getPluginInstance and PluginLoader:getPluginInstance("kosync")
                local strategy, text
                if target_page > current_page then
                    strategy = (kosync and kosync.settings and kosync.settings.sync_forward) or 1
                    if is_reflowable then
                        local pct_label = math.floor(((target_page / math.max(1, total_pages)) * 100) + 0.5)
                        text = i18n_t(i18n_("Server is ahead (%1%, Page %2). Jump?"), pct_label, target_page)
                    else
                        text = i18n_t(i18n_("Server is ahead (Page %1). Jump?"), target_page)
                    end
                else
                    strategy = (kosync and kosync.settings and kosync.settings.sync_backward) or 1
                    if is_reflowable then
                        local pct_label = math.floor(((target_page / math.max(1, total_pages)) * 100) + 0.5)
                        text = i18n_t(i18n_("Server is behind (%1%, Page %2). Jump?"), pct_label, target_page)
                    else
                        text = i18n_t(i18n_("Server is behind (Page %1). Jump?"), target_page)
                    end
                end

                if strategy == 1 then
                    local ConfirmBox = require("ui/widget/confirmbox")
                    local Event = require("ui/event")
                    UIManager:show(ConfirmBox:new{
                        text = text,
                        ok_callback = function()
                            UIManager:broadcastEvent(Event:new("GotoPage", target_page))
                        end,
                    })
                elseif strategy == 2 then
                    local Event = require("ui/event")
                    UIManager:broadcastEvent(Event:new("GotoPage", target_page))
                    if is_manual and self_s.plugin.notify then
                        self_s.plugin:notify(i18n_t(i18n_("Jumped to Page %1"), target_page), "info")
                    end
                end
                return true
            end

            local function do_pull()
                local valid_id = validateKomgaId(book_id)
                if not valid_id then return false end

                -- Automatic book-open pull: run non-blocking via AsyncHttp so we never
                -- freeze the UI thread while input is inhibited on book open.
                if not is_manual then
                    local ok_ah, AsyncHttp = pcall(require, "lib/bridge_async_http")
                    local SyncQueue = require("lib/bridge_sync_queue")
                    if ok_ah and AsyncHttp and AsyncHttp.isAvailable and AsyncHttp.isAvailable()
                            and SyncQueue.buildApiRequestOpts then
                        local req_opts = SyncQueue.buildApiRequestOpts(api, "/api/v1/books/" .. valid_id, "GET", nil)
                        if req_opts then
                            local function fireAsyncPull()
                                if not (ui and ui.document and ui.document.file == filepath) then return end
                                AsyncHttp.requestAsync(req_opts, function(ok, _code, body, err_msg)
                                    if ok then
                                        Health.reportSuccess()
                                        local book = decodeJsonSafe(body)
                                        applyPulledBook(book, nil)
                                    else
                                        logger.info("[Bridge] Async pullProgress failed for " .. tostring(valid_id) .. ": " .. tostring(err_msg))
                                    end
                                end)
                            end
                            -- Defer sh -c curl fork briefly so KOReader finishes restoring input first
                            if UIManager and type(UIManager.scheduleIn) == "function" then
                                UIManager:scheduleIn(0.3, fireAsyncPull)
                            else
                                fireAsyncPull()
                            end
                            return true
                        end
                    end
                end

                if not is_reflowable then
                    return orig_pull(self_s, ui, is_manual, ensure_networking)
                end

                local reachable = Health.isServerReachable()
                if not reachable then
                    if is_manual and self_s.plugin.notify then
                        self_s.plugin:notify(i18n_("Komga server is unreachable."), "error")
                    end
                    return false
                end
                local book, b_err = api:request("/api/v1/books/" .. valid_id)
                return applyPulledBook(book, b_err)
            end

            local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
            if ok_nm and NetworkMgr and NetworkMgr.isOnline and not NetworkMgr:isOnline() then
                if is_manual and NetworkMgr.willRerunWhenOnline then
                    NetworkMgr:willRerunWhenOnline(do_pull)
                end
                return false
            end
            return do_pull()
        end
    end

    -- 8. collectBgDownloads
    if sync_target.collectBgDownloads then
        local orig_collect = sync_target.collectBgDownloads
        sync_target.collectBgDownloads = function(self_s)
            local pushes_before = {}
            if self_s.bg_processes then
                for _, proc in ipairs(self_s.bg_processes) do
                    if type(proc) == "table" and proc.pid ~= nil and proc.is_push and proc.book_id then
                        pushes_before[proc.pid] = {
                            book_id = proc.book_id,
                            page = proc.page,
                            total_pages = proc.total_pages,
                            completed = proc.completed,
                            filepath = proc.filepath,
                            start_time = proc.start_time,
                        }
                    end
                end
            end

            orig_collect(self_s)

            -- If circuit breaker tripped during collect, enqueue any removed pushes
            if self_s.isCircuitBreakerActive and self_s:isCircuitBreakerActive() then
                local remaining_pids = {}
                if self_s.bg_processes then
                    for _, proc in ipairs(self_s.bg_processes) do
                        if type(proc) == "table" and proc.pid ~= nil then
                            remaining_pids[proc.pid] = true
                        end
                    end
                end
                for pid, info in pairs(pushes_before) do
                    if not remaining_pids[pid] then
                        local SyncQueue = require("lib/bridge_sync_queue")
                        SyncQueue.enqueue("progress", info.book_id, {
                            page = info.page,
                            total_pages = info.total_pages,
                            completed = info.completed,
                            filepath = info.filepath,
                        })
                        logger.info(string.format("[Bridge] Enqueued failed push for book %s after circuit breaker trip", tostring(info.book_id)))
                    end
                end
            end
        end
    end

    logger.info("[Bridge] Patched KomgaSync with ANR offline protection and offline sync queue")
end

local function hookOnNetworkConnected(target)
    if not (target and type(target) == "table") then return end
    if target._bridge_net_hooked then return end
    target._bridge_net_hooked = true
    local orig_net = target.onNetworkConnected
    target.onNetworkConnected = function(self_k, ...)
        pcall(Health.resetCircuitBreaker)
        if _suspend_in_progress then
            return
        end
        local SyncQueue = require("lib/bridge_sync_queue")
        local komga = getKomgaPlugin()
        local api = (self_k and self_k.api) or (komga and komga.api)
        local function doFlush()
            if isLifecycleCooldown() or isNetworkOffline() then return end
            if api then
                pcall(SyncQueue.flush, api)
            else
                pcall(SyncQueue.flush)
            end
        end
        if isLifecycleCooldown() then
            if UIManager and UIManager.scheduleIn then
                local delay = math.max(0.5, (_resume_cooldown_until - os.time()) + 0.5)
                UIManager:scheduleIn(delay, doFlush)
            end
            return
        end
        doFlush()
        if orig_net then
            return orig_net(self_k, ...)
        end
    end
end

local function hookLifecycleEvents(target)
    if not (target and type(target) == "table") then return end
    if target._bridge_lifecycle_hooked then return end
    target._bridge_lifecycle_hooked = true

    if type(target.onSuspend) == "function" or type(target._onSuspend) == "function" then
        local fn_name = type(target.onSuspend) == "function" and "onSuspend" or "_onSuspend"
        local orig_suspend = target[fn_name]
        target[fn_name] = function(self_t, ...)
            if self_t and self_t._bridge_resume_timer and UIManager and UIManager.unschedule then
                pcall(UIManager.unschedule, UIManager, self_t._bridge_resume_timer)
                self_t._bridge_resume_timer = nil
            end
            if self_t and self_t.sync and self_t.sync.flushDebouncedProgress then
                pcall(self_t.sync.flushDebouncedProgress, self_t.sync)
            end
            _suspend_in_progress = true
            _suspend_started_at = os.time()
            local ok_s, res = pcall(orig_suspend, self_t, ...)
            if not ok_s then
                _suspend_in_progress = false
                error(res)
            end
            return res
        end
    end

    if type(target.onResume) == "function" or type(target._onResume) == "function" then
        local fn_name = type(target.onResume) == "function" and "onResume" or "_onResume"
        local orig_resume = target[fn_name]
        target[fn_name] = function(self_t, ...)
            _suspend_in_progress = false
            _resume_cooldown_until = os.time() + 3
            if self_t and self_t._bridge_resume_timer and UIManager and UIManager.unschedule then
                pcall(UIManager.unschedule, UIManager, self_t._bridge_resume_timer)
                self_t._bridge_resume_timer = nil
            end
            local args = { ... }
            local n_args = select("#", ...)
            if UIManager and UIManager.scheduleIn then
                -- Defer resume network syncs past the 3s cooldown so MainActivity.onResume/surfaceCreated never wait on sockets
                local timer_fn
                timer_fn = function()
                    if self_t then self_t._bridge_resume_timer = nil end
                    if _suspend_in_progress then return end
                    local ok_r, err_r = pcall(orig_resume, self_t, unpack(args, 1, n_args))
                    if not ok_r then
                        logger.warn("[Bridge] Deferred onResume error:", tostring(err_r))
                    end
                end
                if self_t then self_t._bridge_resume_timer = timer_fn end
                UIManager:scheduleIn(3.1, timer_fn)
                return
            end
            return orig_resume(self_t, ...)
        end
    end
end

local function hookOnCloseDocument(target)
    if not (target and type(target) == "table") then return end
    if target._bridge_close_hooked then return end
    target._bridge_close_hooked = true
    local orig_close = target.onCloseDocument
    target.onCloseDocument = function(self_k, ...)
        if self_k.sync and self_k.sync.flushDebouncedProgress then
            pcall(self_k.sync.flushDebouncedProgress, self_k.sync)
        end
        if orig_close then
            return orig_close(self_k, ...)
        end
    end
end

function M.patchKokomgaSync()
    for k, v in pairs(package.loaded) do
        if type(k) == "string" and k:find("core/sync") and type(v) == "table" then
            patchSyncTarget(v)
            patchSyncTarget(getmetatable(v))
        end
    end

    local komga = getKomgaPlugin()
    if komga then
        hookOnNetworkConnected(komga)
        hookOnCloseDocument(komga)
        hookLifecycleEvents(komga)
        if komga.sync then
            patchSyncTarget(komga.sync)
            patchSyncTarget(getmetatable(komga.sync))
        end
    end

    local ok_p, PluginLoader = pcall(require, "pluginloader")
    local loaded = ok_p and PluginLoader and PluginLoader.loaded_plugins or nil
    local proto = loaded and loaded["kokomga"]
    if proto then
        hookOnNetworkConnected(proto)
        hookOnCloseDocument(proto)
        hookLifecycleEvents(proto)
        if proto.sync then
            patchSyncTarget(proto.sync)
            patchSyncTarget(getmetatable(proto.sync))
        end
        if proto.init and not proto._bridge_init_sync_hooked then
            proto._bridge_init_sync_hooked = true
            local orig_init = proto.init
            proto.init = function(self_k, ...)
                orig_init(self_k, ...)
                hookOnNetworkConnected(self_k)
                hookOnCloseDocument(self_k)
                hookLifecycleEvents(self_k)
                if self_k.sync then
                    patchSyncTarget(self_k.sync)
                    patchSyncTarget(getmetatable(self_k.sync))
                end
            end
        end
    end

    local kosync = loaded and loaded["kosync"]
    if kosync then
        hookLifecycleEvents(kosync)
    end
end

local _pending_queue_flush_timer = nil
local _startup_queue_flush_scheduled = false

local function isReachableFastSafe()
    if Health and Health.isReachableFast then
        return Health.isReachableFast()
    end
    if Health and Health.isServerReachable then
        return Health.isServerReachable()
    end
    return true
end

local function schedulePendingQueueFlush(delay_s)
    if not (UIManager and UIManager.scheduleIn) then return end
    if _pending_queue_flush_timer and UIManager.unschedule then
        pcall(UIManager.unschedule, UIManager, _pending_queue_flush_timer)
        _pending_queue_flush_timer = nil
    end
    local cb
    cb = function()
        _pending_queue_flush_timer = nil
        if isLifecycleCooldown() or isNetworkOffline() or not isReachableFastSafe() then
            return
        end
        local ok_sq, SyncQueue = pcall(require, "lib/bridge_sync_queue")
        if not (ok_sq and SyncQueue and SyncQueue.hasPending and SyncQueue.hasPending()) then
            return
        end
        local komga = getKomgaPlugin()
        if komga and komga.api then
            logger.info("[Bridge] Auto-flushing pending SyncQueue items")
            pcall(SyncQueue.flush, komga.api)
        end
    end
    _pending_queue_flush_timer = cb
    UIManager:scheduleIn(delay_s or 4, cb)
end

function M.onSuspend()
    local komga = getKomgaPlugin()
    if komga and komga.sync and komga.sync.flushDebouncedProgress then
        pcall(komga.sync.flushDebouncedProgress, komga.sync)
    end
    -- Durably persist active Komga book progress to SyncQueue before standby, and
    -- fire a non-blocking async push when online so another device sees latest page immediately.
    if komga and komga.sync then
        local ok_r, ReaderUI = pcall(require, "apps/reader/readerui")
        local ui = ok_r and ReaderUI and ReaderUI.instance or nil
        local filepath = ui and ui.document and ui.document.file
        local book_id = filepath and komga.sync.getOrMatchBook and komga.sync:getOrMatchBook(filepath)
        if book_id then
            local ok_sq, SyncQueue = pcall(require, "lib/bridge_sync_queue")
            if ok_sq and SyncQueue then
                local current_page = ui.view and ui.view.state and ui.view.state.page or 1
                local total_pages = (ui.view and ui.view.state and ui.view.state.page_count)
                    or safeDocPageCount(ui.document, current_page)
                local raw_pct = ui.doc_settings and ui.doc_settings.readSetting
                    and tonumber(ui.doc_settings:readSetting("percent_finished"))
                local lpct = (raw_pct and raw_pct == raw_pct and raw_pct >= 0 and raw_pct <= 1) and raw_pct or nil
                local ok_rs, ReflowSync = pcall(require, "lib/bridge_reflow_sync")
                local is_reflowable = (ok_rs and ReflowSync and ReflowSync.isReflowableDocument
                    and ReflowSync.isReflowableDocument(filepath)) or false
                local completed = (total_pages > 0 and current_page >= total_pages) or (lpct ~= nil and lpct >= 0.99)
                SyncQueue.enqueue("progress", book_id, {
                    page = current_page,
                    total_pages = total_pages,
                    percent = lpct,
                    is_reflowable = is_reflowable,
                    completed = completed,
                    filepath = filepath,
                })
                local ok_ah, AsyncHttp = pcall(require, "lib/bridge_async_http")
                if not isNetworkOffline() and isReachableFastSafe()
                    and ok_ah and AsyncHttp and AsyncHttp.isAvailable and AsyncHttp.isAvailable()
                    and komga.sync.pushProgressForDocument
                then
                    pcall(komga.sync.pushProgressForDocument, komga.sync, ui, false, false)
                end
            end
        end
    end
    _suspend_in_progress = true
    _suspend_started_at = os.time()
end

function M.onResume()
    _suspend_in_progress = false
    _resume_cooldown_until = os.time() + 3
    schedulePendingQueueFlush(4)
end

function M.installAll(profiles_mod)
    Health.patchNetworkMgrOnline()
    hookBookshelfRegister()
    hookSourcesChanged()
    M.patchBookshelfSettings(profiles_mod)
    M.patchKokomgaMenu(profiles_mod)
    M.enhanceKomgaShelfSource(profiles_mod)
    M.patchKomgaApi()
    M.patchKokomgaAutoRtl()
    M.patchKokomgaSync()
    if not _startup_queue_flush_scheduled then
        _startup_queue_flush_scheduled = true
        schedulePendingQueueFlush(4)
    end
    if UIManager and UIManager.nextTick then
        -- Re-run once after all plugins finish init so late-loaded plugins (kokomga, bookshelf, kosync) are hooked
        UIManager:nextTick(function()
            Health.patchNetworkMgrOnline()
            hookBookshelfRegister()
            hookSourcesChanged()
            M.patchBookshelfSettings(profiles_mod)
            M.patchKokomgaMenu(profiles_mod)
            M.enhanceKomgaShelfSource(profiles_mod)
            M.patchKomgaApi()
            M.patchKokomgaAutoRtl()
            M.patchKokomgaSync()
            local ok_p, PluginLoader = pcall(require, "pluginloader")
            local loaded = ok_p and PluginLoader and PluginLoader.loaded_plugins or nil
            if loaded and loaded["kosync"] then
                hookLifecycleEvents(loaded["kosync"])
            end
        end)
    end
end

return M
