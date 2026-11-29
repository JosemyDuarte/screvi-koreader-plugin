local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local DocSettings = require("docsettings")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local ConfirmBox = require("ui/widget/confirmbox")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local rapidjson = require("rapidjson")
local T = require("ffi/util").template
local _ = require("gettext")
local lfs = require("libs/libkoreader-lfs")
local Articles = require("screvi_articles")

local Screvi = WidgetContainer:extend{
    name = "screvi",
    is_doc_only = false,
}

local API_URL = "https://api.screvi.com/api/extension/import"
local PAIRING_URL = "https://api.screvi.com/api/device-pairing"
local USER_AGENT = "screvi-koreader/1.4.0"
local SETTINGS_FILE = "screvi_settings.lua"
local IMPORT_TYPE = "koreader"
-- The server skips sources without an author, so never send an empty one.
local UNKNOWN_AUTHOR = "Unknown Author"
-- Keep each request well under the server's body limit and timeout.
local MAX_HIGHLIGHTS_PER_REQUEST = 500

--- Trimmed string, or nil when blank or not a string.
local function trim(s)
    if type(s) ~= "string" then return nil end
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return nil end
    return s
end

local function isWebLink(url)
    return type(url) == "string" and url:match("^https?://") ~= nil
end

-- ---------------------------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------------------------

-- ReaderUI and FileManager must never flush independent settings snapshots.
local shared
local function sharedState()
    if not shared then
        local settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/" .. SETTINGS_FILE)
        shared = {
            settings = settings,
            synced_hashes = settings:readSetting("synced_hashes", {}),
            article_hashes = settings:readSetting("article_hashes", {}),
            tracked = settings:readSetting("articles", {}),
            gone = settings:readSetting("gone_articles", {}),
        }
    end
    return shared
end
Screvi.sharedState = sharedState
Screvi.USER_AGENT = USER_AGENT

function Screvi:init()
    self.state = sharedState()
    self.settings = self.state.settings
    self.api_key = self.settings:readSetting("api_key", "")
    self.auto_sync = self.settings:readSetting("auto_sync", false)
    self.synced_hashes = self.state.synced_hashes
    self.articles = Articles.new(self)
    self.download_with_sync = self.settings:readSetting("download_with_sync", true)
    -- Drop hashes from 0.1 (8-char djb2); they never match the md5 ones.
    for hash in pairs(self.synced_hashes) do
        if #hash ~= 32 then self.synced_hashes[hash] = nil end
    end
    Screvi.instance = self
    Screvi.registerExporter()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    if self.ui.link and self.ui.link.addToExternalLinkDialog then
        self.ui.link:addToExternalLinkDialog("screvi", function(readerlink, url)
            return {
                text = _("Save to Screvi"),
                show_in_dialog_func = isWebLink,
                callback = function()
                    UIManager:close(readerlink.external_link_dialog)
                    self:saveLink(url)
                end,
            }
        end)
    end
end

function Screvi:onDispatcherRegisterActions()
    Dispatcher:registerAction("screvi_download", {
        category = "none",
        event = "ScreviDownload",
        title = _("Screvi: download articles"),
        general = true,
    })
    Dispatcher:registerAction("screvi_sync", {
        category = "none",
        event = "ScreviSync",
        title = _("Screvi: sync current book"),
        reader = true,
    })
    Dispatcher:registerAction("screvi_sync_all", {
        category = "none",
        event = "ScreviSyncAll",
        title = _("Screvi: sync all books"),
        general = true,
    })
end

function Screvi:onScreviSync()
    self:syncCurrentBook()
    return true
end

function Screvi:onScreviSyncAll()
    self:syncAllBooks()
    return true
end

function Screvi:onScreviDownload()
    self:downloadArticles()
    return true
end

function Screvi:onCloseDocument()
    if not self.auto_sync or not self:hasApiKey() then return end
    -- Never prompt for Wi-Fi when leaving a book: if we're offline, the
    -- highlights stay unsynced and go out with the next sync.
    if not NetworkMgr:isConnected() then return end
    local ok, book = pcall(self.getCurrentBook, self)
    if not ok then
        logger.warn("Screvi: could not read highlights on close:", book)
        return
    end
    -- Read the completion status now; the document is torn down by the next tick.
    if book and book.article_id then
        local read_ok, complete = pcall(self.articles.isFinished, self.articles, { file = book.file })
        book.complete = read_ok and complete
    end
    UIManager:nextTick(function()
        local sent_ok, err = pcall(function()
            if not self:probe(true) then
                if book and book.article_id and book.complete then
                    UIManager:show(InfoMessage:new{ text = _("Couldn't reach Screvi. The article will be archived the next time you download articles or sync."), timeout = 5 })
                end
                return
            end
            local operation = {}
            self:flushSaveQueue(true, operation)
            if book then self:upload({ book }, true, operation) end
            self.articles:onClose(book, operation)
        end)
        if not sent_ok then logger.warn("Screvi: auto-sync failed:", err) end
    end)
end

-- ---------------------------------------------------------------------------
-- Menu
-- ---------------------------------------------------------------------------

function Screvi:addToMainMenu(menu_items)
    menu_items.screvi = {
        text = _("Screvi"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("Browse articles"), callback = function() self:browseArticles() end },
            {
                text = _("Download articles"), keep_menu_open = true,
                callback = function() self:downloadArticles() end,
            },
            {
                text = _("When an article is finished"),
                help_text = _("Applies when you mark an article Finished in KOReader (book status). Highlights are sent and the article is archived on Screvi with the next download or sync, or when you close it if auto-sync is on."),
                sub_item_table = {
                    self:finishedActionItem(_("Archive on Screvi and delete from device"), "delete"),
                    self:finishedActionItem(_("Archive on Screvi and keep on device"), "keep"),
                },
            },
            {
                text_func = function() return T(_("Download tag: %1"), self.articles.tag) end,
                keep_menu_open = true,
                callback = function(menu) self:showDownloadTagDialog(menu) end,
            },
            {
                text_func = function() return T(_("Download folder: %1"), self.articles.folder) end,
                keep_menu_open = true,
                callback = function(menu) self:chooseDownloadFolder(menu) end,
            },
            {
                text = _("Download articles with Sync all books"),
                checked_func = function() return self.download_with_sync end,
                callback = function()
                    self.download_with_sync = not self.download_with_sync
                    self.settings:saveSetting("download_with_sync", self.download_with_sync)
                    self.settings:flush()
                end,
                separator = true,
            },
            {
                text = _("Sync current book"),
                enabled_func = function() return self.ui.document ~= nil end,
                keep_menu_open = true,
                callback = function() self:syncCurrentBook() end,
            },
            {
                text = _("Sync all books"),
                keep_menu_open = true,
                callback = function() self:syncAllBooks() end,
            },
            {
                text = _("Auto-sync when closing a book"),
                help_text = _("Sends new highlights when you close a book, if Wi-Fi is already on."),
                checked_func = function() return self.auto_sync end,
                callback = function()
                    self.auto_sync = not self.auto_sync
                    self.settings:saveSetting("auto_sync", self.auto_sync)
                    self.settings:flush()
                end,
                separator = true,
            },
            {
                text_func = function()
                    return self:hasApiKey() and _("Connected to Screvi (reconnect)") or _("Connect to Screvi")
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:connect(touchmenu_instance)
                end,
            },
            {
                text_func = function()
                    return self:hasApiKey() and _("API key (set)") or _("API key (not set)")
                end,
                help_text = _("Paste a key by hand instead of connecting with a code."),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:showApiKeyDialog(touchmenu_instance)
                end,
            },
            {
                text = _("Re-send all highlights"),
                help_text = _("Forget book highlight history. Article highlight history is kept."),
                keep_menu_open = true,
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = _("Forget book sync history? The next sync will re-send book highlights. Article highlight history is kept."),
                        ok_text = _("Forget"),
                        ok_callback = function()
                            self:clearBookHashes()
                            self.settings:saveSetting("synced_hashes", self.synced_hashes)
                            self.settings:flush()
                        end,
                    })
                end,
            },
            {
                text_func = function()
                    local last = self.settings:readSetting("last_sync")
                    return last and T(_("Last sync: %1"), last) or _("Never synced")
                end,
                enabled_func = function() return false end,
            },
            {
                text = _("About"),
                keep_menu_open = true,
                callback = function()
                    UIManager:show(InfoMessage:new{
                        text = _("Screvi syncs your KOReader highlights and notes to screvi.com.\n\nUse \"Connect to Screvi\" to link this device with a short code, no typing needed."),
                    })
                end,
            },
        },
    }
end

-- ---------------------------------------------------------------------------
-- API key dialog
-- ---------------------------------------------------------------------------

--- Edit the tag used for article downloads.
function Screvi:finishedActionItem(text, action)
    return {
        text = text,
        radio = true,
        checked_func = function() return self.settings:readSetting("finished_action", "delete") == action end,
        callback = function()
            self.settings:saveSetting("finished_action", action)
            self.settings:flush()
        end,
    }
end

function Screvi:showDownloadTagDialog(menu)
    local dialog
    dialog = InputDialog:new{
        title = _("Download tag"), input = self.articles.tag,
        buttons = {{
            {
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    local tag = trim(dialog:getInputText())
                    if not tag then return end
                    self.articles.tag = tag
                    self.settings:saveSetting("download_tag", tag)
                    self.settings:flush()
                    UIManager:close(dialog)
                    if menu then menu:updateItems() end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- Choose a directory through KOReader's PathChooser, as Wallabag does.
function Screvi:chooseDownloadFolder(menu)
    local PathChooser = require("ui/widget/pathchooser")
    UIManager:show(PathChooser:new{
        path = self.articles.folder, select_file = false, show_files = false,
        onConfirm = function(path)
            self.articles.folder = path
            self.settings:saveSetting("download_folder", path)
            self.settings:flush()
            if menu then menu:updateItems() end
        end,
    })
end

--- Manual downloads may ask KOReader to connect to Wi-Fi.
function Screvi:downloadArticles()
    if not self:requireApiKey() then return end
    self:whenConnected(function()
        local operation = self:reachAndFlush()
        if not operation then return end
        self.articles:run()
    end)
end

--- Probe Screvi and send queued links. Returns the shared operation, or nil when Screvi is unreachable.
function Screvi:reachAndFlush()
    if not self:probe() then return end
    local operation = {}
    self:flushSaveQueue(false, operation)
    if operation.network_failed then return end
    return operation
end

function Screvi:whenConnected(action)
    if NetworkMgr:isConnected() then return action() end
    return NetworkMgr:runWhenConnected(action)
end

function Screvi:networkMessage()
    return _("Couldn't reach Screvi. This network may be blocking it. Try again on another network.")
end

function Screvi:probe(silent)
    local progress
    if not silent then
        progress = InfoMessage:new{ text = _("Connecting to Screvi…") }
        UIManager:show(progress)
        UIManager:forceRePaint()
    end
    local success, code = pcall(self.requestJson, self, "GET", Articles.API_URL .. "/articles?per_page=1", nil, true, nil, 5, 8)
    if progress then UIManager:close(progress) end
    if not success then code = nil end
    if code then return true end
    if not silent then UIManager:show(InfoMessage:new{ text = self:networkMessage() }) end
    return false
end

local function showProgress(text)
    local progress = InfoMessage:new{ text = text }
    UIManager:show(progress)
    UIManager:forceRePaint()
    return progress
end

--- Browse row: a ✓ for tracked articles, then the title and its site or author.
local function articleLabel(article, tracked)
    local source = trim(article.site_name) or trim(article.author)
    return (tracked and "✓ " or "") .. (article.title or article.url or "") .. (source and (" — " .. source) or "")
end

function Screvi:browseArticles(status, page)
    if not self:requireApiKey() then return end
    self:whenConnected(function()
        if not self:probe() then return end
        status, page = status or "inbox", page or 1
        local result, err = self.articles:request("GET", "/articles?home_status=" .. status .. "&page=" .. page .. "&per_page=20")
        if not result then UIManager:show(InfoMessage:new{ text = err }); return end
        local menu
        local function close() UIManager:close(menu) end
        local function refresh() close(); self:browseArticles(status, page) end
        local items = {
            { text = status == "inbox" and _("Show Later") or _("Show Inbox"), callback = function()
                close(); self:browseArticles(status == "inbox" and "later" or "inbox", 1)
            end },
        }
        for _i, article in ipairs(result.data or {}) do
            local tracked = self.articles.tracked[tostring(article.id)]
            local on_device = tracked and lfs.attributes(tracked.file, "mode") == "file"
            items[#items + 1] = { text = articleLabel(article, on_device), callback = function()
                self:showArticleActions(article, tracked, on_device, close, refresh)
            end }
        end
        if #(result.data or {}) == 0 then
            items[#items + 1] = { text = status == "inbox" and _("No articles in Inbox.") or _("No articles in Later."), select_enabled = false, dim = true }
        end
        if result.pagination and result.pagination.has_more then
            items[#items + 1] = { text = _("More…"), callback = function() close(); self:browseArticles(status, page + 1) end }
        end
        menu = require("ui/widget/menu"):new{ title = status == "inbox" and _("Screvi: Inbox") or _("Screvi: Later"), item_table = items }
        UIManager:show(menu)
    end)
end

--- Open/Download and Archive buttons for one Browse row.
function Screvi:showArticleActions(item, tracked, on_device, close, refresh)
    local dialog
    local function action(fn)
        return function()
            UIManager:close(dialog)
            local ok, why = fn()
            if not ok and why then UIManager:show(InfoMessage:new{ text = why, timeout = why == _("Already downloading articles…") and 3 or nil }) end
        end
    end
    dialog = require("ui/widget/buttondialog"):new{ title = item.title, buttons = {
        {{ text = on_device and _("Open") or _("Download"), callback = action(function()
            if on_device then
                close(); require("apps/reader/readerui"):showReader(tracked.file); return true
            end
            return self:browseDownload(item, tracked, refresh)
        end) }},
        {{ text = _("Archive without reading"), callback = action(function()
            if on_device and not tracked.kept and self.settings:readSetting("finished_action", "delete") ~= "keep" then
                UIManager:show(ConfirmBox:new{ text = _("Archive this article on Screvi and delete it from this device?"), ok_text = _("Archive"), cancel_text = _("Cancel"), ok_callback = action(function() return self:browseArchive(item, tracked, refresh) end) })
                return true
            end
            return self:browseArchive(item, tracked, refresh)
        end) }},
    } }
    UIManager:show(dialog)
end

--- Tag one article for download, then download it now.
function Screvi:browseDownload(item, tracked, refresh)
    if self.articles.running then return nil, _("Already downloading articles…") end
    local progress = showProgress(_("Downloading…"))
    local id = tostring(item.id)
    local counts = { downloaded = 0, not_ready = 0 }
    local success, ok, why, state = pcall(function()
        if item.parse_state == "failed" then return nil, _("Screvi couldn't read this article."), "failed" end
        local tagged, err, kind = self.articles:request("POST", "/articles/" .. id .. "/tags", { tags = { self.articles.tag } }, counts, id)
        if not tagged then return nil, err, kind end
        if item.parse_state ~= "parsed" then return nil, _("Screvi is still preparing this article. It will download with your next article download."), "not_ready" end
        self.state.gone[id] = nil
        -- A kept copy whose file was deleted can be downloaded again like any tracked article.
        local current = self.articles.tracked[id]
        if current and current.kept and lfs.attributes(current.file, "mode") ~= "file" then
            current.kept = nil
            self.articles:save()
        end
        return self.articles:downloadOne(item, counts)
    end)
    self:flushSynced(counts)
    local message = not success and _("Couldn't download this article. Try again.")
        or state == "gone" and _("This article is no longer on Screvi.")
        or not ok and why
        or counts.downloaded > 0 and _("Downloaded article.")
        or _("This article is already on the device.")
    UIManager:close(progress)
    UIManager:show(InfoMessage:new{ text = message })
    refresh()
    return true
end

--- Archive one article without downloading it; a tracked copy goes through the finished flow.
function Screvi:browseArchive(item, tracked, refresh)
    if self.articles.running then return nil, _("Already downloading articles…") end
    local progress = showProgress(_("Archiving…"))
    local id = tostring(item.id)
    local success, ok, why, state = pcall(function()
        if tracked and not tracked.kept then return self.articles:finish(id) end
        return self.articles:request("PATCH", "/articles/" .. id, { home_status = "archive" })
    end)
    UIManager:close(progress)
    if not success then
        logger.warn("Screvi: archive failed", ok)
        return nil, _("Couldn't archive this article. Try again.")
    end
    if state == "gone" and not tracked then why = _("This article is no longer on Screvi.") end
    if ok then
        refresh()
        UIManager:show(InfoMessage:new{ text = _("Archived on Screvi."), timeout = 3 })
    end
    return ok, why
end

function Screvi:queueLink(url)
    local queue = self.settings:readSetting("save_queue", {})
    for _i, saved in ipairs(queue) do if saved == url then return end end
    queue[#queue + 1] = url
    self.settings:saveSetting("save_queue", queue)
    self.settings:flush()
end

function Screvi:sendLink(url, operation)
    local code, result = self:requestJson("POST", Articles.API_URL .. "/articles",
        { url = url, tags = { self.articles.tag } }, true, operation, 5, 8)
    if not code then return nil, self:networkMessage(), "network" end
    if (code >= 200 and code < 300) or code == 409 then
        local article = result.data or result.article or result
        if article.id and (article.duplicate == true or code == 409) then
            local tagged, err, state = self.articles:request("POST", "/articles/" .. tostring(article.id) .. "/tags",
                { tags = { self.articles.tag } }, operation)
            if not tagged then
                if state == "gone" then return nil, _("This saved link is no longer on Screvi."), "permanent" end
                return nil, err, state
            end
            -- Saving an archived article again means "read it": archived articles never download.
            local existing = self.articles:request("GET", "/articles/" .. tostring(article.id) .. "?format=text&max_chars=1", nil, operation)
            if existing and type(existing.data) == "table" and existing.data.home_status == "archive" then
                local moved, move_err, move_state = self.articles:request("PATCH", "/articles/" .. tostring(article.id), { home_status = "inbox" }, operation)
                if not moved then return nil, move_err, move_state end
            end
            -- Saving again after deleting the local copy asks for a fresh download, not an archive.
            local tracked = self.articles.tracked[tostring(article.id)]
            if tracked and lfs.attributes(tracked.file, "mode") ~= "file" and not tracked.pending_file then
                self.articles:release(tostring(article.id))
            end
        end
        return true
    end
    if code == 403 then
        return nil, _("This device's key can't save articles. Reconnect with Connect to Screvi, or paste a key with read and write access from app.screvi.com → Settings → API."), "account"
    end
    return nil, self:httpError(code, result), (code == 400 or code == 404 or code == 410 or code == 422) and "permanent" or (code == 401 or code == 402) and "account" or "retry"
end

--- sendLink, treating an exception as a network failure.
function Screvi:trySendLink(url, operation)
    local success, ok, err, state = pcall(self.sendLink, self, url, operation)
    if not success then return nil, self:networkMessage(), "network" end
    return ok, err, state
end

function Screvi:saveLink(url)
    if not isWebLink(url) then return end
    if not self:requireApiKey() then return end
    local ok, err, state
    local connected = NetworkMgr:isConnected()
    if connected then
        local progress = showProgress(_("Saving to Screvi…"))
        ok, err, state = self:trySendLink(url, {})
        UIManager:close(progress)
    else state = "network" end
    if state == "network" or state == "retry" then
        self:queueLink(url)
        err = not connected and _("Saved on this device. It will be sent the next time you download articles or sync.")
            or state == "retry" and _("Screvi is busy right now. The link is saved on this device and will be sent later.")
            or _("Couldn't reach Screvi. The link is saved on this device and will be sent later.")
    end
    UIManager:show(InfoMessage:new{ text = ok and _("Saved to Screvi. It downloads with your next article download.") or err })
end

function Screvi:flushSaveQueue(silent, operation)
    operation = operation or {}
    local queue = self.settings:readSetting("save_queue", {})
    local errors = {}
    local function notice()
        if not silent and #errors > 0 then UIManager:show(InfoMessage:new{ text = table.concat(errors, "\n\n") }) end
    end
    while #queue > 0 do
        local ok, err, state = self:trySendLink(queue[1], operation)
        if not ok then errors[#errors + 1] = err end
        if not ok and state ~= "permanent" then notice(); return false end
        table.remove(queue, 1)
        self.settings:saveSetting("save_queue", queue)
        self.settings:flush()
    end
    notice()
    return true
end

function Screvi:hasApiKey()
    return self.api_key ~= nil and self.api_key ~= ""
end

function Screvi:showApiKeyDialog(touchmenu_instance)
    local dialog
    dialog = InputDialog:new{
        title = _("Screvi API key"),
        input = self.api_key,
        input_hint = "sk_live_…",
        description = _("Create one with read and write access at app.screvi.com → Settings → API."),
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local key = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        if key == self.api_key then return end
                        self.api_key = key
                        self.settings:saveSetting("api_key", key)
                        self.settings:flush()
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                        UIManager:show(InfoMessage:new{
                            text = key ~= "" and _("API key saved.") or _("API key removed."),
                            timeout = 2,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- ---------------------------------------------------------------------------
-- Pairing: connect with a short code instead of typing a key
-- ---------------------------------------------------------------------------

--- Treat JSON null as absent, including optional article metadata.
local function withoutJsonNull(value)
    if value == rapidjson.null then return nil end
    if type(value) == "table" then
        for key, item in pairs(value) do value[key] = withoutJsonNull(item) end
    end
    return value
end

--- Shared JSON transport. Always reset timeouts, even after a socket exception.
--- A 429 marks `operation` rate-limited so batch loops stop.
function Screvi:requestJson(method, url, body, authenticated, operation, block_timeout, total_timeout)
    if operation and operation.network_failed then return nil, {} end
    local http = require("socket.http")
    local ltn12 = require("ltn12")
    local socketutil = require("socketutil")
    local payload = body and rapidjson.encode(body)
    local sink = {}
    local headers = { ["User-Agent"] = USER_AGENT, ["Accept"] = "application/json" }
    if authenticated then headers["X-API-Key"] = self.api_key end
    if payload then
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#payload)
    end
    socketutil:set_timeout(block_timeout or 10, total_timeout or 30)
    local ok, _, code = pcall(http.request, {
        url = url, method = method, headers = headers,
        source = payload and ltn12.source.string(payload), sink = socketutil.table_sink and socketutil.table_sink(sink) or ltn12.sink.table(sink),
    })
    socketutil:reset_timeout()
    if not ok then logger.warn("Screvi: request failed", url) end
    if operation and (not ok or type(code) ~= "number") then operation.network_failed = true end
    if code == 429 and operation then operation.rate_limited = true end
    local decoded_ok, decoded = pcall(rapidjson.decode, table.concat(sink))
    return ok and type(code) == "number" and code or nil,
        decoded_ok and type(decoded) == "table" and withoutJsonNull(decoded) or {}
end

--- Pairing uses the same transport without sending an existing device key.
function Screvi:postJson(url, body)
    return self:requestJson("POST", url, body, false)
end

--- What the approval page shows as this device, e.g. "Kindle Paperwhite".
function Screvi.deviceName()
    local ok, Device = pcall(require, "device")
    if ok and type(Device) == "table" and type(Device.model) == "string" and Device.model ~= "" then
        return Device.model
    end
    return nil
end

--- Ask the server for a code. Returns the pairing, or nil and an error message.
function Screvi:startPairing()
    local code, body = self:postJson(PAIRING_URL .. "/start", {
        client = "koreader",
        device_name = Screvi.deviceName(),
    })
    if code == 201 and type(body.code) == "string" and type(body.poll_token) == "string" then
        return body
    end
    logger.warn("Screvi: pairing start failed", code, body.error)
    if not code then
        return nil, self:networkMessage()
    elseif code == 429 then
        return nil, _("Too many attempts. Wait a few minutes and try again.")
    end
    return nil, T(_("Couldn't start connecting (HTTP %1)."), code)
end

--- One poll. Returns "pending", "connected", "expired", "denied" or "error" (keep trying).
function Screvi:pollPairing(pairing)
    local code, body = self:postJson(PAIRING_URL .. "/poll", { poll_token = pairing.poll_token })
    if code ~= 200 then return "error" end
    if body.status == "approved" and type(body.api_key) == "string" and body.api_key ~= "" then
        self.api_key = body.api_key
        self.settings:saveSetting("api_key", body.api_key)
        self.settings:flush()
        return "connected"
    end
    if body.status == "expired" or body.status == "denied" or body.status == "pending" then
        return body.status
    end
    return "error"
end

--- The dialog: code, where to enter it, a QR code that goes straight there, and Cancel.
function Screvi:buildPairingDialog(pairing, on_cancel)
    local Blitbuffer = require("ffi/blitbuffer")
    local Button = require("ui/widget/button")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local Device = require("device")
    local Font = require("ui/font")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local InputContainer = require("ui/widget/container/inputcontainer")
    local QRWidget = require("ui/widget/qrwidget")
    local Size = require("ui/size")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local TextWidget = require("ui/widget/textwidget")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local VerticalSpan = require("ui/widget/verticalspan")
    local Screen = Device.screen

    local width = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * 0.85)
    local inner = width - 2 * Size.padding.large
    local qr_size = math.floor(inner * 0.6)
    local gap = VerticalSpan:new{ width = Size.span.vertical_large * 2 }

    local dialog = InputContainer:new{ modal = true }
    local content = VerticalGroup:new{
        align = "center",
        TextWidget:new{ text = _("Connect to Screvi"), face = Font:getFace("tfont") },
        gap,
        TextBoxWidget:new{
            text = _("On your phone or computer, open"),
            face = Font:getFace("cfont", 18), width = inner, alignment = "center",
        },
        TextWidget:new{ text = "app.screvi.com/pair", face = Font:getFace("cfont", 20), bold = true },
        TextBoxWidget:new{
            text = _("and enter this code:"),
            face = Font:getFace("cfont", 18), width = inner, alignment = "center",
        },
        gap,
        TextWidget:new{ text = pairing.code, face = Font:getFace("scfont", 36), bold = true },
        gap,
        QRWidget:new{
            text = pairing.verification_url_complete or ("https://app.screvi.com/pair?code=" .. pairing.code),
            width = qr_size, height = qr_size,
        },
        TextBoxWidget:new{
            text = _("Or scan this with your phone."),
            face = Font:getFace("cfont", 16), width = inner, alignment = "center",
        },
        gap,
        TextBoxWidget:new{
            text = _("Waiting for you to approve… The code works for 10 minutes."),
            face = Font:getFace("cfont", 16), width = inner, alignment = "center",
        },
        gap,
        Button:new{
            text = _("Cancel"),
            width = math.floor(inner * 0.5),
            callback = function()
                UIManager:close(dialog)
                on_cancel()
            end,
        },
    }
    dialog[1] = CenterContainer:new{
        dimen = Screen:getSize(),
        FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            radius = Size.radius.window,
            bordersize = Size.border.window,
            padding = Size.padding.large,
            width = width,
            content,
        },
    }
    function dialog:onShow()
        UIManager:setDirty(self, "full")
        return true
    end
    return dialog
end

--- Show a code, poll until it's approved, then keep the key. The person never types it.
function Screvi:connect(touchmenu_instance)
    self:whenConnected(function()
        local pairing, err = self:startPairing()
        if not pairing then
            UIManager:show(InfoMessage:new{ text = err })
            return
        end

        local interval = tonumber(pairing.interval) or 5
        local deadline = os.time() + (tonumber(pairing.expires_in) or 600)
        local active = true
        local dialog

        local function finish(msg, timeout)
            active = false
            if dialog then UIManager:close(dialog) end
            if touchmenu_instance then touchmenu_instance:updateItems() end
            UIManager:show(InfoMessage:new{ text = msg, timeout = timeout })
        end

        local poll
        poll = function()
            if not active then return end
            if os.time() >= deadline then
                return finish(_("The code expired. Choose \"Connect to Screvi\" to get a new one."))
            end
            local status = self:pollPairing(pairing)
            if status == "connected" then
                return finish(_("Connected to Screvi. Your highlights can now sync."), 4)
            elseif status == "denied" then
                return finish(_("The connection was declined on Screvi."))
            elseif status == "expired" then
                return finish(_("The code expired. Choose \"Connect to Screvi\" to get a new one."))
            end
            -- "pending", or a network hiccup: try again on the next tick.
            UIManager:scheduleIn(interval, poll)
        end

        dialog = self:buildPairingDialog(pairing, function()
            active = false
            UIManager:unschedule(poll)
        end)
        UIManager:show(dialog)
        UIManager:scheduleIn(interval, poll)
    end)
end

-- ---------------------------------------------------------------------------
-- Highlight extraction
-- ---------------------------------------------------------------------------

local function isEmpty(s)
    return s == nil or s == ""
end

--- KOReader stores local "YYYY-MM-DD HH:MM:SS"; Screvi wants UTC ISO 8601.
function Screvi.toIsoDate(datetime)
    if type(datetime) ~= "string" then return nil end
    local y, mo, d, h, mi, s = datetime:match("^(%d+)%-(%d+)%-(%d+)[ T](%d+):(%d+):(%d+)")
    if not y then return nil end
    local ts = os.time{
        year = tonumber(y), month = tonumber(mo), day = tonumber(d),
        hour = tonumber(h), min = tonumber(mi), sec = tonumber(s),
        -- Leave isdst absent so mktime infers DST for this local date.
        -- Lua 5.1/LuaJIT treats numeric -1 as true, forcing summer time.
    }
    if not ts then return nil end
    return os.date("!%Y-%m-%dT%H:%M:%SZ", ts)
end

--- Only an explicitly labelled ISBN: a wrong one would merge the wrong book.
function Screvi.parseIsbn(identifiers)
    if type(identifiers) ~= "string" then return nil end
    for line in identifiers:gmatch("[^\n]+") do
        local lower = line:lower()
        if lower:find("isbn", 1, true) then
            local digits = lower:gsub("[^%dx]", "")
            if #digits == 13 or #digits == 10 then
                return digits:upper()
            end
        end
    end
    return nil
end

function Screvi.bookFromProps(props, file)
    props = props or {}
    local title = trim(props.display_title) or trim(props.title)
    if not title and file then
        title = file:match("([^/]+)$"):gsub("%.[^.]+$", "")
    end
    local author = props.authors or props.author
    if type(author) == "string" then
        -- Multiple authors are newline-separated.
        author = trim(author:gsub("%s*\n%s*", ", "))
    else
        author = nil
    end
    return {
        file = file,
        name = title or _("Unknown"),
        author = author or UNKNOWN_AUTHOR,
        type = "book",
        isbn = Screvi.parseIsbn(props.identifiers),
        highlights = {},
    }
end

local function makeHighlight(text, note, datetime, pageno, chapter)
    local location = tonumber(pageno)
    chapter = trim(chapter)
    return {
        content = text,
        note = trim(note),
        date = Screvi.toIsoDate(datetime),
        location = location and tostring(location) or nil,
        -- An empty table would encode as [], so leave it out entirely.
        metadata = (location or chapter) and { page = location, chapter = chapter } or nil,
    }
end

--- Modern format (KOReader 2024.05+). Page bookmarks have no drawer and an
--- auto-generated text ("in <chapter>"), so they are not highlights.
function Screvi.parseAnnotations(annotations)
    local highlights = {}
    for _, item in ipairs(annotations or {}) do
        local text = trim(item.text)
        if item.drawer and text then
            local pageno = item.pageno or (type(item.page) == "number" and item.page) or nil
            table.insert(highlights, makeHighlight(text, item.note, item.datetime, pageno, item.chapter))
        end
    end
    return highlights
end

--- Legacy format: highlights keyed by page; notes live on the bookmark with
--- the same datetime, unless it is just the auto-text "Page N <quote> @ <date>".
function Screvi.parseLegacy(highlight_table, bookmarks)
    local notes = {}
    for _, bm in ipairs(bookmarks or {}) do
        if bm.datetime and bm.highlighted and not isEmpty(bm.text) then
            local is_auto = bm.text:match("^Page %S+ .* @ %d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d$")
            if not is_auto and bm.text ~= bm.notes then
                notes[bm.datetime] = bm.text
            end
        end
    end
    local highlights = {}
    local pages = {}
    for page in pairs(highlight_table or {}) do table.insert(pages, page) end
    table.sort(pages, function(a, b) return (tonumber(a) or 0) < (tonumber(b) or 0) end)
    for _, page in ipairs(pages) do
        for _, item in ipairs(highlight_table[page]) do
            local text = trim(item.text)
            if text then
                table.insert(highlights, makeHighlight(text, notes[item.datetime], item.datetime, page, item.chapter))
            end
        end
    end
    return highlights
end

--- The open book, read from memory so unsaved highlights are included.
function Screvi:getCurrentBook()
    if not self.ui or not self.ui.document then return nil end
    local file = self.ui.document.file
    local book = Screvi.bookFromProps(self.ui.doc_props, file)
    if self.ui.annotation and self.ui.annotation.annotations then
        book.highlights = Screvi.parseAnnotations(self.ui.annotation.annotations)
    end
    book.article_id = Articles.identify(self.state.tracked, file)
    return book
end

--- A book on disk, read from its sidecar.
function Screvi.getBookFromSidecar(file)
    local doc_settings = DocSettings:open(file)
    local book = Screvi.bookFromProps(doc_settings:readSetting("doc_props"), file)
    local annotations = doc_settings:readSetting("annotations")
    if annotations then
        book.highlights = Screvi.parseAnnotations(annotations)
    else
        book.highlights = Screvi.parseLegacy(
            doc_settings:readSetting("highlight"),
            doc_settings:readSetting("bookmarks"))
    end
    book.article_id = Articles.identify(sharedState().tracked, file)
    return book
end

--- Every book in reading history that has a sidecar.
function Screvi:getAllBooks()
    local current_file = self.ui.document and self.ui.document.file
    local books = {}
    for _, item in ipairs(require("readhistory").hist) do
        local file = item.file
        if file == current_file then
            local book = self:getCurrentBook()
            if book then table.insert(books, book) end
        elseif not item.dim and DocSettings:hasSidecarFile(file) then
            local ok, book = pcall(Screvi.getBookFromSidecar, file)
            if ok then
                table.insert(books, book)
            else
                logger.warn("Screvi: skipping", file, book)
            end
        end
    end
    return books
end

-- ---------------------------------------------------------------------------
-- Sync bookkeeping
-- ---------------------------------------------------------------------------

function Screvi.highlightHash(book, highlight)
    return md5((book.article_id and ("screvi-article:" .. book.article_id) or book.name) .. "\0" .. highlight.content .. "\0" .. (highlight.note or ""))
end

--- Copies of the books holding only highlights not yet sent.
function Screvi:pendingSources(books)
    local sources = {}
    for _, book in ipairs(books) do
        local pending = {}
        -- Articles deleted on Screvi keep their highlights on the device only.
        local gone = book.article_id and self.state.gone[tostring(book.article_id)]
        for _, h in ipairs(book.highlights) do
            if not gone and not self.synced_hashes[Screvi.highlightHash(book, h)] then
                table.insert(pending, h)
            end
        end
        if #pending > 0 then
            local source = {}
            for k, v in pairs(book) do source[k] = v end
            source.highlights = pending
            table.insert(sources, source)
        end
    end
    return sources
end

function Screvi:markSynced(sources, operation)
    for _, source in ipairs(sources) do
        for _, h in ipairs(source.highlights) do
            local hash = Screvi.highlightHash(source, h)
            self.synced_hashes[hash] = true
            if source.article_id then self.state.article_hashes[hash] = true end
        end
    end
    if operation then operation.sync_dirty = true; return end
    self:flushSynced()
end

--- Flush accepted highlight bookkeeping once at the operation boundary.
function Screvi:flushSynced(operation)
    if operation and not operation.sync_dirty then return end
    if operation then operation.sync_dirty = nil end
    self.settings:saveSetting("synced_hashes", self.synced_hashes)
    self.settings:saveSetting("article_hashes", self.state.article_hashes)
    self.settings:saveSetting("last_sync", os.date("%Y-%m-%d %H:%M"))
    self.settings:flush()
end

--- Re-send books without forgetting the article bulk endpoint's history.
function Screvi:clearBookHashes()
    for hash in pairs(self.synced_hashes) do
        if not self.state.article_hashes[hash] then self.synced_hashes[hash] = nil end
    end
end

--- Split sources into requests of at most MAX_HIGHLIGHTS_PER_REQUEST highlights.
--- A huge single book is split across requests too.
function Screvi.batchSources(sources, limit)
    limit = limit or MAX_HIGHLIGHTS_PER_REQUEST
    local batches, current, count = {}, {}, 0
    local function flush()
        if #current > 0 then table.insert(batches, current) end
        current, count = {}, 0
    end
    for _, source in ipairs(sources) do
        local i = 1
        while i <= #source.highlights do
            if count >= limit then flush() end
            local take = math.min(limit - count, #source.highlights - i + 1)
            local part = {}
            for k, v in pairs(source) do part[k] = v end
            part.highlights = { unpack(source.highlights, i, i + take - 1) }
            table.insert(current, part)
            count = count + take
            i = i + take
        end
    end
    flush()
    return batches
end

-- ---------------------------------------------------------------------------
-- Sync entry points
-- ---------------------------------------------------------------------------

function Screvi:requireApiKey()
    if self:hasApiKey() then return true end
    UIManager:show(ConfirmBox:new{
        text = _("This device isn't connected to Screvi yet. Connect it now? You'll get a short code to enter on your phone or computer."),
        ok_text = _("Connect"),
        ok_callback = function() self:connect() end,
    })
    return false
end

function Screvi:syncCurrentBook()
    if not self:requireApiKey() then return end
    local book = self:getCurrentBook()
    if not book then
        UIManager:show(InfoMessage:new{ text = _("No book is open."), timeout = 2 })
        return
    end
    local sources = self:pendingSources({ book })
    local queued = #self.settings:readSetting("save_queue", {}) > 0
    if #sources > 0 or queued then
        self:whenConnected(function()
            if not self:probe() then return end
            if queued then self:flushSaveQueue() end
            if #sources > 0 then self:upload(sources, false) end
        end)
    end
    if #sources == 0 then
        UIManager:show(InfoMessage:new{ text = #book.highlights == 0 and _("This book has no highlights.") or _("All highlights are already synced."), timeout = 2 })
    end
end

function Screvi:syncAllBooks()
    if not self:requireApiKey() then return end
    local scanning = InfoMessage:new{ text = _("Looking for highlights…") }
    UIManager:show(scanning)
    UIManager:forceRePaint()
    local books = self:getAllBooks()
    UIManager:close(scanning)
    local sources = self:pendingSources(books)
    local function showNothingToSync()
        local any = false
        for _, b in ipairs(books) do
            if #b.highlights > 0 then any = true break end
        end
        UIManager:show(InfoMessage:new{
            text = any and _("All highlights are already synced.") or _("No highlights found."),
            timeout = 2,
        })
    end
    self:whenConnected(function()
        local operation = self:reachAndFlush()
        if not operation then return end
        if #sources > 0 then
            self:upload(sources, false, operation)
            if operation.rate_limited or operation.network_failed then return end
        else
            showNothingToSync()
        end
        if self.download_with_sync then self.articles:run() end
    end)
end

-- ---------------------------------------------------------------------------
-- HTTP
-- ---------------------------------------------------------------------------

--- Translate import and article API failures into messages.
function Screvi:httpError(code, result)
    if not code then return self:networkMessage() end
    local server_msg = type(result.message) == "string" and result.message
        or type(result.error) == "string" and result.error or nil
    if code == 401 then
        return _("Screvi rejected the API key. Check it in Screvi → API key.")
    elseif code == 402 or code == 403 and result.code == "subscription_required" then
        return server_msg or _("A Screvi subscription is required.")
    elseif code == 403 then
        return server_msg or _("This API key isn't allowed to import highlights.")
    elseif code == 413 then
        return _("Too many highlights in one go. Try syncing a single book.")
    elseif code == 429 then
        return _("Too many requests. Wait a minute and try again.")
    end
    return T(_("Sync failed (HTTP %1)."), code) .. (server_msg and ("\n" .. server_msg) or "")
end

--- The import endpoint is reserved for books; article highlights have their own source.
function Screvi:post(sources, operation)
    local data = {}
    -- Not `_`: that would shadow gettext inside the loop.
    for _i, source in ipairs(sources) do
        if source.article_id then return nil, _("Article highlights must use article sync.") end
        -- Drop local-only fields.
        local item = {}
        for key, value in pairs(source) do
            if key ~= "file" and key ~= "complete" then item[key] = value end
        end
        data[#data + 1] = item
    end
    local socketutil = require("socketutil")
    local code, result = self:requestJson("POST", API_URL, { type = IMPORT_TYPE, data = data }, true, operation,
        socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    if code == 200 then return result end
    logger.warn("Screvi: import failed", code, result.error)
    return nil, self:httpError(code, result)
end

function Screvi:upload(sources, silent, operation)
    -- Only the call that started the sync may clear its flag.
    local owner = not self.state.sync_running
    local ok, result, counts = pcall(self.uploadBody, self, sources, silent, operation)
    if owner then self.state.sync_running = nil end
    if not ok then
        logger.warn("Screvi: upload failed", result)
        if not silent then UIManager:show(InfoMessage:new{ text = _("Couldn't sync highlights. Try again.") }) end
        return false, operation or {}
    end
    return result, counts
end

function Screvi:uploadBody(sources, silent, operation)
    if self.state.sync_running then
        if not silent then UIManager:show(InfoMessage:new{ text = _("Already syncing…") }) end
        return false, {}
    end
    self.state.sync_running = true
    operation = operation or {}
    sources = self:pendingSources(sources)
    local books, sent, added, failed = {}, 0, 0, nil
    local function failure(err)
        if err then failed = failed and (failed .. "\n" .. err) or err end
    end
    for _, source in ipairs(sources) do
        if operation.rate_limited or operation.network_failed then break end
        if source.article_id then
            local ok, err, _, new = self.articles:upload(source, operation)
            added = added + (new or 0)
            if ok then sent = sent + #source.highlights
            else failure(err) end
        else books[#books + 1] = source end
    end
    local batches = Screvi.batchSources(books)
    for _, batch in ipairs(batches) do
        if operation.rate_limited or operation.network_failed then break end
        local result, err = self:post(batch, operation)
        if not result then
            failure(err)
            break
        end
        self:markSynced(batch, operation)
        for _, s in ipairs(batch) do sent = sent + #s.highlights end
        local stats = type(result.results) == "table" and result.results or {}
        added = added + (tonumber(stats.newHighlights) or 0)
    end

    self:flushSynced(operation)
    logger.info("Screvi: sent", sent, "highlights,", added, "new")
    if silent or #sources == 0 then return not failed, operation end

    local msg
    if sent == 0 then
        msg = failed
    else
        local book_count = #sources
        if added == 0 then
            msg = _("Screvi already had these highlights.")
        elseif book_count == 1 then
            msg = T(_("Added %1 highlights from “%2” to Screvi."), added, sources[1].name)
        else
            msg = T(_("Added %1 highlights from %2 books to Screvi."), added, book_count)
        end
        if failed then
            msg = msg .. "\n\n" .. _("Some highlights weren't sent:") .. "\n" .. failed
        end
    end
    UIManager:show(InfoMessage:new{ text = msg, timeout = failed and nil or 3 })
    return not failed, operation
end

-- ---------------------------------------------------------------------------
-- Export highlights: offer Screvi as a target in KOReader's built-in exporter
-- ---------------------------------------------------------------------------

--- The key saved by Connect to Screvi, read fresh so every UI sees the latest one.
function Screvi.getApiKey()
    local key = sharedState().settings:readSetting("api_key")
    return type(key) == "string" and key ~= "" and key or nil
end

--- Register with the Exporter plugin through KOReader's Provider API. The exporter
--- collects providers when it starts, so this runs as soon as this module loads
--- (all plugin modules load before any plugin starts) and again from init.
function Screvi.registerExporter()
    if Screvi.exporter_registered then return true end
    local ok_provider, Provider = pcall(require, "provider")
    local ok_base, Base = pcall(require, "base")
    -- "base" is the Exporter plugin's module; make sure that's what we got.
    local is_exporter_base = ok_base and type(Base) == "table"
        and type(Base.new) == "function" and type(Base.makeJsonRequest) == "function"
    if not (ok_provider and is_exporter_base) then
        logger.dbg("Screvi: export target not registered yet")
        return false
    end
    local ok, target = pcall(function()
        return require("screvi_exporter").build(Base, {
            API_URL = API_URL,
            getApiKey = Screvi.getApiKey,
            isArticle = function(file)
                return Articles.identify(sharedState().tracked, file) ~= nil
            end,
            connect = function()
                if Screvi.instance then Screvi.instance:connect() end
            end,
        })
    end)
    if not ok then
        logger.warn("Screvi: could not add the export target:", target)
        return false
    end
    Screvi.exporter_registered = Provider:register("exporter", "screvi", target)
    logger.dbg("Screvi: export target registered:", Screvi.exporter_registered)
    return Screvi.exporter_registered
end

Screvi.registerExporter()

return Screvi
