-- main.lua
-- Kokomga-Bookshelf Bridge Plugin entry point.

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")

local Profiles = require("lib/bridge_profiles")
local Auth = require("lib/bridge_auth")
local Cache = require("lib/bridge_cache")
local Linker = require("lib/bridge_linker")
local MenuPatch = require("lib/bridge_menu_patch")

local BridgePlugin = WidgetContainer:extend{
    name = "kokomga_bookshelf_bridge",
    is_doc_only = false,
}

local _deferred_fm_refresh = false
local _fm_refresh_flush_timer = nil

local function isReaderActive()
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

local function cancelDeferredFmRefreshTimer()
    if _fm_refresh_flush_timer then
        local ok_ui, UIManager = pcall(require, "ui/uimanager")
        if ok_ui and UIManager and UIManager.unschedule then
            pcall(UIManager.unschedule, UIManager, _fm_refresh_flush_timer)
        end
        _fm_refresh_flush_timer = nil
    end
end

local function installFileManagerRefreshGuard()
    local ok_fm, FileManager = pcall(require, "apps/filemanager/filemanager")
    if not (ok_fm and type(FileManager) == "table" and type(FileManager.onRefresh) == "function") then
        return
    end
    if FileManager._bridge_onRefresh_patched then
        return
    end
    local orig_onRefresh = FileManager.onRefresh
    FileManager._bridge_onRefresh_patched = true
    FileManager.onRefresh = function(self_fm, ...)
        if isReaderActive() then
            _deferred_fm_refresh = true
            logger.info("[Bridge] Deferred FileManager:onRefresh() while ReaderUI is active")
            return true
        end
        _deferred_fm_refresh = false
        return orig_onRefresh(self_fm, ...)
    end
end

local function flushDeferredFmRefresh()
    if not _deferred_fm_refresh or isReaderActive() then
        return false
    end
    local ok_fm, FileManager = pcall(require, "apps/filemanager/filemanager")
    if ok_fm and FileManager and FileManager.instance and type(FileManager.instance.onRefresh) == "function" then
        _deferred_fm_refresh = false
        logger.info("[Bridge] Flushing deferred FileManager:onRefresh() after reader closed")
        pcall(FileManager.instance.onRefresh, FileManager.instance)
        return true
    end
    return false
end

function BridgePlugin:init()
    BridgePlugin.instance = self

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    logger.info("[Bridge] Initializing Kokomga-Bookshelf Bridge...")

    -- 1. Install HTTP/HTTPS auth interceptor
    Auth.installInterceptor(Profiles)

    -- 2. Install cover cache cross-profile aliasing hook
    Cache.installCacheHook(Profiles)

    -- 3. Install menu patches across Bookshelf and Kokomga
    MenuPatch.installAll(Profiles)

    -- 4. Defer hidden FileManager:onRefresh() calls while ReaderUI is active
    installFileManagerRefreshGuard()

    -- 5. Register global dispatcher action
    local ok_disp, Dispatcher = pcall(require, "dispatcher")
    if ok_disp and Dispatcher and Dispatcher.registerAction then
        pcall(Dispatcher.registerAction, Dispatcher, "komga_switch_network", {
            category = "none",
            event = "KomgaSwitchNetwork",
            title = _("Switch Komga Server Network"),
            general = true,
        })
    end
end

function BridgePlugin:onKomgaSwitchNetwork()
    Profiles.showNetworkProfilesDialog()
    return true
end

function BridgePlugin:onReaderReady()
    cancelDeferredFmRefreshTimer()
    installFileManagerRefreshGuard()
    MenuPatch.patchKokomgaMenu(Profiles)
    MenuPatch.patchKomgaApi()
    MenuPatch.patchKokomgaAutoRtl()
    MenuPatch.patchKokomgaSync()
end

function BridgePlugin:onCloseDocument()
    local komga = MenuPatch.getKomgaPlugin and MenuPatch.getKomgaPlugin()
    if komga and komga.sync and komga.sync.flushDebouncedProgress then
        pcall(komga.sync.flushDebouncedProgress, komga.sync)
    end
    if _deferred_fm_refresh then
        cancelDeferredFmRefreshTimer()
        local ok_ui, UIManager = pcall(require, "ui/uimanager")
        if ok_ui and UIManager and UIManager.scheduleIn then
            _fm_refresh_flush_timer = function()
                _fm_refresh_flush_timer = nil
                flushDeferredFmRefresh()
            end
            UIManager:scheduleIn(1.0, _fm_refresh_flush_timer)
        else
            flushDeferredFmRefresh()
        end
    end
end

function BridgePlugin:onSuspend()
    if MenuPatch.onSuspend then MenuPatch.onSuspend() end
end

function BridgePlugin:onResume()
    if MenuPatch.onResume then MenuPatch.onResume() end
end

function BridgePlugin:addToMainMenu(menu_items)
    menu_items.kokomga_bookshelf_bridge = {
        text = _("Komga Bridge"),
        sorting_hint = "search",
        keep_menu_open = true,
        sub_item_table_func = function()
            return {
                {
                    text = _("Switch server network…"),
                    keep_menu_open = true,
                    callback = function()
                        Profiles.showNetworkProfilesDialog()
                    end,
                },
                {
                    text = _("Manage network profiles…"),
                    keep_menu_open = true,
                    callback = function()
                        Profiles.promptManageProfiles()
                    end,
                },
                {
                    text = _("Link Komga books to OPDS…"),
                    keep_menu_open = true,
                    callback = function()
                        Linker.linkKomgaBooksPrompt(Profiles)
                    end,
                },
            }
        end,
    }
end

-- Public API for other plugins (such as bookshelf-hybrid or kokomga)
BridgePlugin.getProfiles = Profiles.getProfiles
BridgePlugin.saveProfiles = Profiles.saveProfiles
BridgePlugin.switchServerAddress = Profiles.switchServerAddress
BridgePlugin.showNetworkProfilesDialog = Profiles.showNetworkProfilesDialog
BridgePlugin.normalizeBaseUrl = Profiles.normalizeBaseUrl
BridgePlugin.deriveOpdsUrl = Profiles.deriveOpdsUrl
BridgePlugin.getAuthHeaders = function(url) return Auth.getAuthHeaders(url, Profiles) end
BridgePlugin.linkKomgaBooksPrompt = function() return Linker.linkKomgaBooksPrompt(Profiles) end
BridgePlugin.getKokomgaPlugin = MenuPatch.getKokomgaPlugin

return BridgePlugin
