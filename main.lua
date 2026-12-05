local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Menu = require("ui/widget/menu")
local _ = require("gettext")
local lfs = require("libs/libkoreader-lfs")
local DataStorage = require("datastorage")
local docsettings = require("frontend/docsettings")
local util = require("util")

local annotations = require("annotations")
local gdrive_sync = require("gdrive_sync")
local profiles = require("profiles")
local progress = require("progress")
local utils = require("utils")

-- Reader and File Manager instances share the selection and in-memory sessions.
local runtime = { revision = 0, open_toggle_revision = 0 }

local GDrive = WidgetContainer:extend{
    name = "gdrive",
    is_doc_only = false,
    settings = nil,
    history = {},
}

GDrive.default_settings = {
    download_dir = "/mnt/onboard/downloads",
    auto_sync = true,        -- auto sync on book open
    auto_sync_on_close = false, -- synchronous Drive calls can delay leaving the reader
    sync_progress = true,    -- auto push/pull reading progress
    sync_vocabulary = true,  -- include vocabulary in auto sync
}

function GDrive:init()
    self.ui.menu:registerToMainMenu(self)
    if runtime.settings then
        self.settings = runtime.settings
        return
    end
    local saved = G_reader_settings:readSetting("gdrive") or {}
    self.settings = { active_profile = saved.active_profile }
    for key, default in pairs(self.default_settings) do
        local value = saved[key]
        if value == nil then value = default end
        self.settings[key] = value
    end
    runtime.settings = self.settings
    self:reloadConfiguration(false)
end

function GDrive:save()
    G_reader_settings:saveSetting("gdrive", self.settings)
    if G_reader_settings.flush then G_reader_settings:flush() end
end

function GDrive:addToMainMenu(menu_items)
    menu_items.gdrive = {
        text = _("Google Drive"),
        sorting_hint = "tools",
        sub_item_table = {
            { text = _("Active profile"), callback = function() self:chooseProfile() end },
            { text = _("Browse"), callback = function() self:openBrowse() end },
            { text = _("Sync"), callback = function() self:sync(true) end },
            { text = _("Push Progress"), callback = function() self:pushProgress(true) end },
            { text = _("Pull Progress"), callback = function() self:pullProgress(true) end },
            { text = _("Sync Vocabulary"), callback = function() self:smartSyncVocabulary(true) end },
            {
                text = _("Settings"),
                sub_item_table = {
                    {
                        text = _("Auto-sync on open"),
                        checked_func = function() return self.settings.auto_sync end,
                        callback = function()
                            self.settings.auto_sync = not self.settings.auto_sync
                            runtime.open_toggle_revision = runtime.open_toggle_revision + 1
                            if runtime.open_sync then runtime.open_sync.cancel() end
                            self:save()
                        end,
                    },
                    {
                        text = _("Auto-sync on close"),
                        checked_func = function() return self.settings.auto_sync_on_close end,
                        callback = function()
                            self.settings.auto_sync_on_close = not self.settings.auto_sync_on_close
                            self:save()
                        end,
                    },
                    {
                        text = _("Auto-sync progress"),
                        checked_func = function() return self.settings.sync_progress end,
                        callback = function()
                            self.settings.sync_progress = not self.settings.sync_progress
                            self:save()
                        end,
                    },
                    {
                        text = _("Auto-sync vocabulary"),
                        checked_func = function() return self.settings.sync_vocabulary end,
                        callback = function()
                            self.settings.sync_vocabulary = not self.settings.sync_vocabulary
                            self:save()
                        end,
                    },
                    { text = _("Reload configuration"), callback = function() self:reloadConfiguration(true) end },
                    { text = _("Test connection"), callback = function() self:testConnection() end },
                    { text = _("Set Download Dir"), callback = function() self:setDownloadDir() end },
                }
            },
        }
    }
end

function GDrive:getDataDir()
    local base = DataStorage:getFullDataDir() or DataStorage:getDataDir()
    local dir = base .. "/gdrive"
    if not lfs.attributes(dir) then
        lfs.mkdir(dir)
    end
    return dir
end

function GDrive:showMessage(text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 5 })
end

function GDrive:reloadConfiguration(interactive)
    if runtime.open_sync then runtime.open_sync.cancel() end
    runtime.revision = runtime.revision + 1
    runtime.accounts = {}
    local config, err = profiles.load(self:getDataDir())
    runtime.configuration, runtime.error = config, err
    if config and not config.implicit and #config.names == 1 and not self.settings.active_profile then
        self.settings.active_profile = config.names[1]
        self:save()
    end
    if not interactive then return end
    if config and not self:getActiveProfile() then
        self:showMessage(_("Configuration loaded. Choose an active profile."))
    elseif self:getContext(true) then
        self:showMessage(_("Google Drive configuration reloaded."))
    end
end

function GDrive:getActiveProfile()
    local config = runtime.configuration
    if not config then return end
    local name = self.settings.active_profile
    if config.implicit then
        -- Deleting config.json must not silently switch another account to Default.
        if name then return end
        name = config.names[1]
    end
    return config.profiles[name], name
end

function GDrive:getContext(interactive)
    local profile, name = self:getActiveProfile()
    if not profile then
        if interactive then
            self:showMessage(runtime.error or _("Select an active Google Drive profile first."))
        end
        return
    end
    local auth = runtime.accounts[profile.account]
    if not auth then
        local err
        auth, err = profiles.loadCredentials(self:getDataDir(), profile.account)
        if not auth then
            if interactive then self:showMessage(err) end
            return
        end
        runtime.accounts[profile.account] = auth
    end
    return { profile = profile, name = name, auth = auth, revision = runtime.revision }
end

function GDrive:isCurrentContext(context)
    return context and context.revision == runtime.revision and context.profile == self:getActiveProfile()
end

function GDrive:chooseProfile()
    local config = runtime.configuration
    if not config then
        self:showMessage(runtime.error)
        return
    end
    local current, current_name = self:getActiveProfile()
    local items, menu = {}, nil
    for _, name in ipairs(config.names) do
        table.insert(items, {
            text = name,
            callback = function()
                UIManager:close(menu)
                if config ~= runtime.configuration then return end
                if config.implicit then
                    self.settings.active_profile = nil
                else
                    self.settings.active_profile = name
                end
                if runtime.open_sync then runtime.open_sync.cancel() end
                runtime.revision = runtime.revision + 1
                self:save()
                self:getContext(true)
            end,
        })
    end
    menu = Menu:new{
        title = current and (_("Active profile:") .. " " .. current_name) or _("Select an active profile"),
        item_table = items,
    }
    UIManager:show(menu)
end

function GDrive:testConnection()
    local context = self:getContext(true)
    if not context then return end
    local Trapper = require("ui/trapper")
    local auth = context.auth
    Trapper:wrap(function()
        local complete, email = Trapper:dismissableRunInSubprocess(function()
            local network = require("network")
            local token = network.refreshToken(auth.client_id, auth.client_secret, auth.refresh_token)
            if token and token.access_token then return network.getAccountEmail(token.access_token) end
        end, _("Testing Google Drive connection…"), true)
        if complete and self:isCurrentContext(context) then
            if email and email ~= "" then
                self:showMessage(_("Connected to Google Drive as:") .. "\n" .. email)
            else
                self:showMessage(_("Google Drive connection failed. Check this account's credentials."))
            end
        end
    end)
end

--- Parse Google Drive ISO 8601 timestamp to Unix epoch
local function parseDriveTime(time_str)
    if not time_str or time_str == "" then return 0 end
    -- Format: "2024-01-15T10:30:00.000Z"
    local year, month, day, hour, min, sec = time_str:match(
        "(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)"
    )
    if not year then return 0 end
    local t = os.time({
        year = tonumber(year), month = tonumber(month), day = tonumber(day),
        hour = tonumber(hour), min = tonumber(min), sec = tonumber(sec),
    })
    -- Adjust for local timezone offset since os.time assumes local
    local utc = os.date("!*t", t)
    local loc = os.date("*t", t)
    local tz_offset = os.time(loc) - os.time(utc)
    return t - tz_offset
end

function GDrive:parseGDriveTime(time_str)
    return parseDriveTime(time_str)
end

local function copyFile(source, target)
    local input = io.open(source, "rb")
    if not input then return false end
    local output = io.open(target, "wb")
    if not output then
        input:close()
        return false
    end
    local ok = true
    while true do
        local chunk, err = input:read(64 * 1024)
        if not chunk then
            ok = not err
            break
        end
        if not output:write(chunk) then
            ok = false
            break
        end
    end
    input:close()
    local closed = output:close()
    return ok and closed
end

local function sqliteHeader(path)
    local input = io.open(path, "rb")
    if not input then return end
    local header = input:read(100)
    input:close()
    if header and #header == 100 and header:sub(1, 16) == "SQLite format 3\0" then return header end
end

local function vocabularyStamp(path)
    -- SQLite in TRUNCATE mode leaves a zero-length journal when idle.
    if lfs.attributes(path .. "-wal") or lfs.attributes(path .. "-shm")
            or (lfs.attributes(path .. "-journal", "size") or 0) > 0 then return nil end
    local attr = lfs.attributes(path)
    if not attr then return false end
    if attr.mode ~= "file" then return nil end
    local header = sqliteHeader(path)
    if not header then return nil end
    -- Include SQLite's change counter to catch updates within a single timestamp tick.
    return string.format("%s:%s:%s:%s:%s:", tostring(attr.dev), tostring(attr.ino), tostring(attr.size),
        tostring(attr.modification), tostring(attr.change)) .. header, attr.modification
end

local function readAnnotationMap(path)
    local map = utils.read_json_file(path)
    if not map then return end
    for key, value in pairs(map) do
        if type(key) ~= "string" or (key ~= "__progress__" and type(value) ~= "table") then return end
    end
    return map
end

function GDrive:startOpenSync(document, context, initial_position, is_current)
    local hash = document.file and util.partialMD5(document.file)
    if not hash then return end
    local root = self:getDataDir()
    local name = hash .. ".json"
    local account, parent = context.profile.account, context.profile.sync_parent
    local sdr_dir = docsettings:getSidecarDir(document.file)
    local vocabulary_path = DataStorage:getDataDir() .. "/settings/vocabulary_builder.sqlite3"
    local stamp, mtime = vocabularyStamp(vocabulary_path)
    local function snapshotPath(folder)
        if not profiles.isId(folder) or not sdr_dir or sdr_dir == "" then return end
        return sdr_dir .. "/" .. name .. "." .. account .. "." .. folder .. ".sync"
    end
    local function rememberFolder(result)
        if profiles.isId(result.sync_folder) then context.auth.sync_folders[parent] = result.sync_folder end
    end

    runtime.open_sync = runtime.open_sync or require("open_sync")
    runtime.open_sync.start{
        owner = self, stage_root = root, account = account, parent = parent, auth = context.auth,
        cached_folder = context.auth.sync_folders[parent], annotation_name = name,
        want_progress = self.settings.sync_progress, want_vocabulary = self.settings.sync_vocabulary and stamp ~= nil,
        vocabulary_mtime = mtime, parse_drive_time = parseDriveTime, is_current = is_current,
        apply = function(result, paths)
            if not is_current() then return end
            rememberFolder(result)
            local choices = {}
            local ann = result.annotations
            if ann and sdr_dir and sdr_dir ~= "" then
                local incoming = not ann.id and {} or readAnnotationMap(paths.annotation_in)
                if incoming then
                    local cached = ann.folder and snapshotPath(ann.folder)
                    local local_map = annotations.list_to_map(self.ui.annotation and self.ui.annotation.annotations)
                    choices.annotations = annotations.merge_and_apply(self, local_map,
                        cached and utils.read_json(cached) or {}, incoming, paths.annotation_out)
                end
            end
            if not is_current() then return end
            if result.progress and self.settings.sync_progress and initial_position and not initial_position.moved then
                local local_progress = progress.get_current_progress(self.ui)
                if local_progress and local_progress.progress == initial_position.progress then
                    local remote = utils.read_json_file(paths.progress_in)
                    if remote and remote.progress and remote.progress ~= local_progress.progress
                            and (document.info.has_pages and tonumber(remote.progress)
                                or not document.info.has_pages and type(remote.progress) == "string") then
                        progress.sync_to_progress(self.ui, remote)
                    end
                end
            end
            local vocab = result.vocabulary
            if vocab and is_current() and self.settings.sync_vocabulary and stamp ~= nil
                    and vocabularyStamp(vocabulary_path) == stamp then
                if vocab.action == "download" and sqliteHeader(paths.vocabulary_in) then
                    os.rename(paths.vocabulary_in, vocabulary_path)
                elseif vocab.action == "upload" then
                    choices.vocabulary = copyFile(vocabulary_path, paths.vocabulary_out)
                end
            end
            return choices
        end,
        committed = function(result, paths)
            if not is_current() then return end
            rememberFolder(result)
            local snapshot = result.annotations and snapshotPath(result.annotation_folder)
            if not snapshot then return end
            if not lfs.attributes(sdr_dir) then lfs.mkdir(sdr_dir) end
            -- Sidecars may be on another filesystem; stage in the destination directory.
            local staged = snapshot .. ".open-sync-temp"
            if not copyFile(paths.annotation_out, staged) or not os.rename(staged, snapshot) then os.remove(staged) end
        end,
    }
end

local function observePosition(position, field, value)
    if not position or position.moved or value == nil then return end
    if position[field] ~= nil and position[field] ~= value then position.moved = true end
    position[field] = value
end

function GDrive:onPageUpdate(page)
    observePosition(self.open_sync_position, "page", page)
end

function GDrive:onPosUpdate(pos)
    observePosition(self.open_sync_position, "pos", pos)
end

--- Auto-sync event: called when a book is opened
function GDrive:onReaderReady()
    self.open_sync_revision = (self.open_sync_revision or 0) + 1
    self.open_sync_position = nil
    if not self.settings.auto_sync then return end
    local document = self.ui and self.ui.document
    local context = document and self:getContext(false)
    if not context then return end
    local revision, toggle_revision = self.open_sync_revision, runtime.open_toggle_revision
    local start_progress = self.settings.sync_progress and progress.get_current_progress(self.ui)
    local initial_position
    if start_progress and start_progress.progress ~= nil then
        local paging, rolling = self.ui.paging, self.ui.rolling
        initial_position = {
            progress = start_progress.progress,
            page = paging and (paging.current_page or start_progress.progress) or rolling and rolling.current_page,
            pos = rolling and rolling.current_pos,
        }
        self.open_sync_position = initial_position
    end
    local function isCurrent()
        return self.settings.auto_sync and self.open_sync_revision == revision and self.ui
            and self.ui.document == document and runtime.open_toggle_revision == toggle_revision
            and self:isCurrentContext(context)
    end
    UIManager:scheduleIn(3, function()
        if isCurrent() then
            self:startOpenSync(document, context, initial_position, isCurrent)
        end
    end)
end

--- Auto-sync event: called before the open document is torn down.
function GDrive:onCloseDocument()
    self.open_sync_revision = (self.open_sync_revision or 0) + 1
    self.open_sync_position = nil
    if runtime.open_sync then runtime.open_sync.cancel(self) end
    if not self.settings.auto_sync_on_close then return end
    local context = self:getContext(false)
    if not context then return end
    context.synchronous = true
    self:sync(false, context)
    if self.settings.sync_progress then
        self:pushProgress(false, context)
    end
    if self.settings.sync_vocabulary then
        self:smartSyncVocabulary(false, context)
    end
end

function GDrive:sync(interactive, context)
    local document = self.ui and self.ui.document
    local file = document and document.file
    if not file then
        if interactive then
            UIManager:show(InfoMessage:new{ text = _("Please open a book first!") })
        end
        return
    end

    context = context or self:getContext(interactive)
    if not self:isCurrentContext(context) then return end
    local stored_annotations = self.ui.annotation and self.ui.annotation.annotations or {}
    local book_hash = util.partialMD5(file)
    if not book_hash then
        if interactive then
            UIManager:show(InfoMessage:new{ text = _("Failed to hash book file.") })
        end
        return
    end

    local sdr_dir = docsettings:getSidecarDir(file)
    if not sdr_dir or sdr_dir == "" then
        if interactive then UIManager:show(InfoMessage:new{ text = _("Cannot determine sidecar dir.") }) end
        return
    end
    if not lfs.attributes(sdr_dir) then
        lfs.mkdir(sdr_dir)
    end

    local annotation_filename = book_hash .. ".json"
    local json_path = annotations.write_annotations_json(document, stored_annotations, sdr_dir, annotation_filename, self.ui)
    if not json_path then
        if interactive then UIManager:show(InfoMessage:new{ text = _("Failed to write annotations JSON.") }) end
        return
    end

    self:withSyncFolder(interactive, context, document, function(network, token, folder_id)
        local folder = network.findFile(token, "annotations", folder_id, "application/vnd.google-apps.folder")
        local ann_folder_id = folder and folder.id or network.createFolder(token, "annotations", folder_id)
        if not profiles.isId(ann_folder_id) then
            if interactive then self:showMessage(_("Cannot access annotations folder.")) end
            return
        end

        local cache_key = context.profile.account .. "." .. ann_folder_id
        local ok = gdrive_sync.sync(network, token, json_path, annotation_filename, ann_folder_id, cache_key,
            function(local_file, cached_file, income_file)
                return annotations.sync_callback(self, local_file, cached_file, income_file)
            end)
        if interactive then self:showMessage(ok and _("Synced.") or _("Sync failed.")) end
    end, true)
end

--- Push current reading progress to GDrive
function GDrive:pushProgress(interactive, context)
    local document = self.ui and self.ui.document
    local file = document and document.file
    if not file then return end

    local book_hash = util.partialMD5(file)
    if not book_hash then return end

    self:withSyncFolder(interactive, context, document, function(network, token, folder_id)
        local ok = progress.push(self, network, token, folder_id, book_hash, interactive)
        if interactive then self:showMessage(ok and _("Progress pushed.") or _("Push progress failed.")) end
    end)
end

--- Pull reading progress from GDrive and navigate
function GDrive:pullProgress(interactive, context)
    local document = self.ui and self.ui.document
    local file = document and document.file
    if not file then return end

    local book_hash = util.partialMD5(file)
    if not book_hash then return end

    self:withSyncFolder(interactive, context, document, function(network, token, folder_id)
        progress.pull(self, network, token, folder_id, book_hash, interactive)
    end)
end

--- Smart 2-way sync for vocabulary
function GDrive:smartSyncVocabulary(interactive, context, document)
    local local_path = DataStorage:getDataDir() .. "/settings/vocabulary_builder.sqlite3"
    local has_local = lfs.attributes(local_path)
    local local_mtime = has_local and lfs.attributes(local_path, "modification") or 0

    self:withSyncFolder(interactive, context, document, function(network, token, folder_id)
        local remote_file = network.findFile(token, "vocabulary_builder.sqlite3", folder_id)

        if remote_file and has_local then
            local remote_mtime = self:parseGDriveTime(remote_file.modifiedTime)
            local THRESHOLD = 10
            if local_mtime > remote_mtime + THRESHOLD then
                network.updateFile(token, remote_file.id, local_path)
                if interactive then self:showMessage(_("Vocabulary uploaded (local newer)")) end
            elseif remote_mtime > local_mtime + THRESHOLD then
                network.downloadFileSync(token, remote_file.id, local_path)
                if interactive then self:showMessage(_("Vocabulary downloaded (remote newer)")) end
            elseif interactive then
                self:showMessage(_("Vocabulary in sync."))
            end
        elseif remote_file then
            network.downloadFileSync(token, remote_file.id, local_path)
            if interactive then self:showMessage(_("Vocabulary downloaded.")) end
        elseif has_local then
            network.uploadFile(token, local_path, "vocabulary_builder.sqlite3", folder_id)
            if interactive then self:showMessage(_("Vocabulary uploaded.")) end
        elseif interactive then
            self:showMessage(_("No vocabulary data found."))
        end
    end, true)
end

function GDrive:getAccessToken(context, interactive, callback)
    if not self:isCurrentContext(context) then return end
    local auth = context.auth
    local function cachedToken()
        if auth.access_token and os.time() < (auth.token_expiry or 0) - 60 then
            return auth.access_token
        end
    end
    local function resolveToken()
        if not self:isCurrentContext(context) then return end
        local cached = cachedToken()
        if cached then
            callback(cached)
            return
        end
        local network = require("network")
        local ok, data = pcall(network.refreshToken, auth.client_id, auth.client_secret, auth.refresh_token)
        if ok and data and data.access_token then
            auth.access_token = data.access_token
            auth.token_expiry = os.time() + (tonumber(data.expires_in) or 3600)
            callback(auth.access_token)
        elseif interactive then
            self:showMessage(_("Could not refresh the Google Drive token for account:") .. " " .. context.profile.account)
        end
    end
    if context.synchronous or cachedToken() then
        resolveToken()
    else
        UIManager:scheduleIn(0.1, resolveToken)
    end
end

function GDrive:withSyncFolder(interactive, context, document, callback, foreground_write)
    context = context or self:getContext(interactive)
    if not context then return end
    local parent = context.profile.sync_parent
    local function canWrite()
        if not foreground_write or not runtime.open_sync then return true end
        if runtime.open_sync.isWriting(context.profile.account, parent) then
            if interactive then self:showMessage(_("Book-open sync is still uploading. Try again shortly.")) end
            return false
        end
        -- A background fetch must not apply data fetched before this foreground write.
        runtime.open_sync.cancel()
        return true
    end
    if not canWrite() then return end
    self:getAccessToken(context, interactive, function(token)
        if document and (not self.ui or self.ui.document ~= document) then return end
        if not canWrite() then return end
        local network = require("network")
        local folders = context.auth.sync_folders
        local folder_id = folders[parent]
        if not folder_id then
            local folder = network.findFile(token, "KOReader_Sync", parent, "application/vnd.google-apps.folder")
            folder_id = folder and folder.id or network.createFolder(token, "KOReader_Sync", parent)
            if not profiles.isId(folder_id) then
                if interactive then self:showMessage(_("Cannot access the sync folder for this profile.")) end
                return
            end
            folders[parent] = folder_id
        end
        callback(network, token, folder_id)
    end)
end

function GDrive:getCurrentBookPath()
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    if ok and ReaderUI.instance and ReaderUI.instance.document then
        return ReaderUI.instance.document.file
    end
    if self.ui and self.ui.document then
        return self.ui.document.file
    end
    local last = G_reader_settings:readSetting("last_file")
    if last and last ~= "" then return last end
    return nil
end

local function normalizeDownloadPath(path)
    if path:sub(1, 1) ~= "/" or path:find("[%z\r\n]") then return end
    for component in path:gmatch("[^/]+") do
        if component == "." or component == ".." then return end
    end
    path = path:gsub("/+", "/"):gsub("/$", "")
    return path == "" and "/" or path
end

function GDrive:checkDownloadContext(context)
    if not context or self:isCurrentContext(context) then return true end
    self:showMessage(_("The active profile changed. Browse again to download this file."))
    return false
end

function GDrive:editDownloadPath(dir, on_select, context)
    local InputDialog = require("ui/widget/inputdialog")
    local T = require("ffi/util").template
    local input
    local function selectPath(path)
        UIManager:close(input)
        on_select(path)
    end
    local function useFolder()
        if not self:checkDownloadContext(context) then return end
        local path = normalizeDownloadPath(input:getInputText())
        if not path then
            self:showMessage(_("Enter an absolute folder path without ‘.’ or ‘..’ components."))
            return
        end
        local mode = lfs.attributes(path, "mode")
        if mode == "directory" then
            selectPath(path)
        elseif mode then
            self:showMessage(_("This path exists but is not a folder."))
        else
            UIManager:show(ConfirmBox:new{
                text = T(_("Create this folder?\n\n%1"), path),
                ok_text = _("Create folder"),
                ok_callback = function()
                    if not self:checkDownloadContext(context) then return end
                    if util.makePath(path) and lfs.attributes(path, "mode") == "directory" then
                        selectPath(path)
                    else
                        self:showMessage(T(_("Could not create download folder:\n%1"), path))
                    end
                end,
            })
        end
    end
    input = InputDialog:new{
        title = _("Edit download folder"),
        input = dir,
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(input) end },
            { text = _("Use folder"), is_enter_default = true, callback = useFolder },
        } },
    }
    UIManager:show(input)
    input:onShowKeyboard()
end

function GDrive:chooseDownloadFolder(dir, on_select, context)
    local PathChooser = require("ui/widget/pathchooser")
    if lfs.attributes(dir, "mode") ~= "directory" then
        dir = require("apps/filemanager/filemanagerutil").getHomeFolder()
    end
    local function editPath(picker, item)
        if not item.edit_download_path then return end
        self:editDownloadPath(picker.path, function(path)
            UIManager:close(picker)
            on_select(path)
        end, context)
        return true
    end
    UIManager:show(PathChooser:new{
        select_directory = true,
        select_file = false,
        show_files = false,
        path = dir,
        onConfirm = function(path)
            if self:checkDownloadContext(context) then on_select(path) end
        end,
        genItemTableFromPath = function(picker, path)
            local items = PathChooser.genItemTableFromPath(picker, path)
            -- Do not affect the native check for whether other directories can be opened.
            if path == picker.path then
                table.insert(items, 1, { text = _("Edit path"), edit_download_path = true })
            end
            return items
        end,
        onMenuSelect = function(picker, item)
            return editPath(picker, item) or PathChooser.onMenuSelect(picker, item)
        end,
        onMenuHold = function(picker, item)
            return editPath(picker, item) or PathChooser.onMenuHold(picker, item)
        end,
    })
end

function GDrive:setDownloadDir()
    self:chooseDownloadFolder(self.settings.download_dir, function(path)
        self.settings.download_dir = path
        self:save()
        self:showMessage(_("Download dir set to:\n") .. path)
    end)
end

function GDrive:openBrowse()
    local context = self:getContext(true)
    if not context then return end
    self.history = {}
    self:browse(context, context.profile.folder_id, context.name)
end

function GDrive:browse(context, folder_id, folder_name)
    local revision = (self.browse_revision or 0) + 1
    self.browse_revision = revision
    self:getAccessToken(context, true, function(token)
        if self.browse_revision ~= revision then return end
        local Trapper = require("ui/trapper")
        Trapper:wrap(function()
            local complete, data = Trapper:dismissableRunInSubprocess(function()
                return require("network").listFiles(token, folder_id)
            end, _("Loading Google Drive folder…"))
            if not complete or self.browse_revision ~= revision or not self:isCurrentContext(context) then return end
            if not data then
                self:showMessage(_("Could not list this Google Drive folder."))
                return
            end
            self:showBrowseMenu(context, folder_id, folder_name, data.files)
        end)
    end)
end

function GDrive:showBrowseMenu(context, folder_id, folder_name, files)
    local T = require("ffi/util").template
    local folder_type = "application/vnd.google-apps.folder"
    local file_count = 0
    for _, file in ipairs(files) do
        if file.mimeType ~= folder_type then file_count = file_count + 1 end
    end
    local selected, menu
    local title = folder_name or "GDrive"
    local function render(keep_page)
        local items, menu_title = {}, title
        local function add(text, action)
            items[#items + 1] = { text = text, callback = function()
                if menu == self.current_menu and self:isCurrentContext(context) then action() end
            end }
        end
        if selected then
            local picked = {}
            for _, file in ipairs(files) do
                if selected[file.id] then picked[#picked + 1] = file end
            end
            menu_title = T(_("%1 (%2 selected)"), title, #picked)
            add(T(_("Download selected (%1)"), #picked), function()
                if #picked == 0 then return end
                self:showDownloadDialog(picked, context, true, function()
                    if menu == self.current_menu and UIManager:isWidgetShown(menu) and self:isCurrentContext(context) then
                        selected = nil
                        render()
                    end
                end)
            end)
            if #picked == file_count then
                add(_("Clear selection"), function()
                    selected = {}
                    render(true)
                end)
            else
                add(_("Select all"), function()
                    for _, file in ipairs(files) do
                        if file.mimeType ~= folder_type then selected[file.id] = true end
                    end
                    render(true)
                end)
            end
            add(_("Cancel selection"), function()
                selected = nil
                render()
            end)
            for _, file in ipairs(files) do
                if file.mimeType ~= folder_type then
                    add((selected[file.id] and "[x] " or "[ ] ") .. file.name, function()
                        selected[file.id] = not selected[file.id] or nil
                        render(true)
                    end)
                end
            end
        else
            if #self.history > 0 then
                add(_(".. [Back]"), function()
                    local last = table.remove(self.history)
                    UIManager:close(menu)
                    self:browse(context, last.id, last.name)
                end)
            end
            if file_count > 0 then
                add(_("Select files"), function() selected = {}; render() end)
            end
            for _, file in ipairs(files) do
                if file.mimeType == folder_type then
                    add("[DIR] " .. file.name, function()
                        self.history[#self.history + 1] = { id = folder_id, name = folder_name }
                        UIManager:close(menu)
                        self:browse(context, file.id, file.name)
                    end)
                else
                    add(file.name, function() self:download(file, context) end)
                end
            end
        end
        if menu then
            -- -1 asks KOReader to keep the current page when a file is toggled.
            menu:switchItemTable(menu_title, items, keep_page and -1 or nil)
        else
            menu = Menu:new{ title = menu_title, item_table = items }
            self.current_menu = menu
            UIManager:show(menu)
        end
    end
    render()
end

function GDrive:download(file, context)
    self:showDownloadDialog({ file }, context, false)
end

function GDrive:showDownloadDialog(files, context, batch, on_complete)
    context = context or self:getContext(true)
    if not self:isCurrentContext(context) then return end
    local ButtonDialog = require("ui/widget/buttondialog")
    local T = require("ffi/util").template
    local file = files[1]
    local clean_name = file.name:gsub("[\\/]", "_")
    local dir = self.settings.download_dir
    local dialog

    local function title()
        if batch then
            return T(_("Download selected files (%1)\n\nDownload folder:\n%2\n\nExisting files will be skipped."), #files, dir)
        end
        return T(_("Download %1\n\nDownload folder:\n%2"), clean_name, dir)
    end
    local function selectFolder(path)
        dir = path
        dialog:setTitle(title())
    end

    dialog = ButtonDialog:new{
        title = title(),
        buttons = {
            {
                { text = _("Choose folder"), callback = function() self:chooseDownloadFolder(dir, selectFolder, context) end },
                { text = _("Edit path"), callback = function() self:editDownloadPath(dir, selectFolder, context) end },
            },
            {
                { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
                {
                    text = _("Download"),
                    callback = function()
                        if not self:checkDownloadContext(context) then return end
                        local selected_dir = dir
                        if lfs.attributes(selected_dir, "mode") ~= "directory" then
                            self:showMessage(_("Download folder is unavailable. Choose or edit the folder first."))
                            return
                        end
                        UIManager:close(dialog)
                        local function rememberFolder()
                            if self.settings.download_dir ~= selected_dir then
                                self.settings.download_dir = selected_dir
                                self:save()
                            end
                        end
                        if batch then
                            require("download").startBatch(files, selected_dir, context.auth, rememberFolder, function()
                                return self:isCurrentContext(context)
                            end, on_complete)
                            return
                        end
                        local dest_path = selected_dir:gsub("/+$", "") .. "/" .. clean_name
                        local function start()
                            if not self:checkDownloadContext(context) then return end
                            require("download").start(file, dest_path, context.auth, rememberFolder)
                        end
                        local mode = lfs.attributes(dest_path, "mode")
                        if mode == "directory" then
                            UIManager:show(InfoMessage:new{ text = _("A folder already exists with that filename.") })
                        elseif mode then
                            UIManager:show(ConfirmBox:new{
                                text = _("File already exists. Would you like to overwrite it?"),
                                ok_callback = start,
                            })
                        else
                            start()
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

return GDrive
