local ButtonDialog = require("ui/widget/buttondialog")
local Device = require("device")
local Font = require("ui/font")
local InfoMessage = require("ui/widget/infomessage")
local ProgressWidget = require("ui/widget/progresswidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local network = require("network")
local _ = require("gettext")
local T = ffiutil.template

local M = {}
local active = false
local serial = 0
local POLL_INTERVAL = 0.5
local pathAttributes = lfs.symlinkattributes or lfs.attributes

local function notify(text)
    UIManager:show(InfoMessage:new{ text = text, timeout = 5 })
end

local function reserveStagingDir(dest_path)
    local parent = dest_path:match("^.*/") or "./"
    for _ = 1, 20 do
        serial = serial + 1
        local path = string.format("%s.gdrive-download-%d-%d", parent, os.time(), serial)
        if lfs.mkdir(path) then return path end
        if not pathAttributes(path) then return nil end
    end
end

local function getWorkerToken(auth)
    if auth.access_token and auth.access_token ~= "" and os.time() < (auth.token_expiry or 0) - 60 then
        return auth.access_token
    end
    local data = network.refreshToken(auth.client_id, auth.client_secret, auth.refresh_token)
    return data and data.access_token
end

local function startWorker(file, dest_path, auth, total)
    local dir = reserveStagingDir(dest_path)
    if not dir then return end
    local body, done = dir .. "/body", dir .. "/complete"
    local function cleanup()
        os.remove(body)
        os.remove(done)
        lfs.rmdir(dir)
    end
    local pid = ffiutil.runInSubProcess(function()
        local token = getWorkerToken(auth)
        if token and network.downloadFileStream(token, file.id, body, total) then
            -- KOReader's subprocess helper does not expose a success exit code.
            local marker = io.open(done, "wb")
            if marker then marker:close() end
        end
    end)
    if not pid then
        cleanup()
        return
    end
    return { pid = pid, body = body, done = done, cleanup = cleanup }
end

local function makeProgressDialog(title, total, on_cancel)
    local dialog = ButtonDialog:new{
        title = title,
        modal = true,
        dismissable = false,
        buttons = { { { text = _("Cancel"), callback = on_cancel } } },
    }
    local progress
    if dialog.addWidget and dialog.getAddedWidgetAvailableWidth then
        local width = dialog:getAddedWidgetAvailableWidth()
        progress = total and ProgressWidget:new{
            width = width,
            height = Device.screen:scaleBySize(12),
            percentage = 0,
            not_focusable = true,
        } or TextWidget:new{
            text = T(_("Bytes downloaded: %1"), 0),
            face = Font:getFace("infofont"),
            max_width = width,
            not_focusable = true,
        }
        dialog:addWidget(progress)
    end
    local function update(bytes)
        local fraction = total and math.min(bytes / total, 1)
        if progress then
            if fraction then
                progress:setPercentage(fraction)
            else
                progress:setText(T(_("Bytes downloaded: %1"), bytes))
            end
            UIManager:setDirty(dialog, "ui", dialog.dimen)
        else
            -- Older KOReader versions don't support embedding widgets in ButtonDialog.
            local status = fraction and T(_("Downloaded: %1%"), math.floor(fraction * 100))
                or T(_("Bytes downloaded: %1"), bytes)
            dialog:setTitle(title .. "\n\n" .. status)
        end
    end
    return dialog, update
end

local function runQueue(entries, auth, on_saved, batch, is_current, on_complete)
    if active then
        notify(_("A download is already running."))
        return
    end
    if not auth.client_id or auth.client_id == "" or not auth.refresh_token or auth.refresh_token == "" then
        notify(_("Setup Required"))
        return
    end
    if #entries == 0 then return end
    active = true
    local index, saved, skipped, failed = 0, 0, 0, 0
    local cancelled, dismissed = false, false
    local function cancel()
        cancelled = true
    end
    local function isCancelled()
        if is_current and not is_current() then cancelled = true end
        return cancelled
    end
    local function finish()
        active = false
        if dismissed then return end
        if batch then
            -- Keep the selection available for retry after a cancellation or failure.
            if not cancelled and failed == 0 and on_complete and not pcall(on_complete) then
                logger.warn("GDrive: could not reset the batch selection")
            end
            local heading = cancelled and _("Batch download cancelled.") or _("Batch download finished.")
            notify(heading .. "\n\n" .. T(_("Saved: %1\nSkipped: %2\nFailed: %3"), saved, skipped, failed))
        elseif cancelled then
            notify(_("Download cancelled."))
        elseif saved > 0 then
            notify(T(_("File saved to:\n%1"), entries[1].path))
        else
            notify(T(_("Download failed: %1"), entries[1].path))
        end
    end

    local advance
    local function watch(worker, entry, total)
        local title = batch and T(_("Downloading %1 of %2\n%3"), index, #entries, entry.file.name)
            or T(_("Downloading…\n%1"), entry.file.name)
        local dialog, update = makeProgressDialog(title, total and total > 0 and total or nil, cancel)
        local completed, closed = false, false
        local close_widget = dialog.onCloseWidget
        function dialog:onCloseWidget()
            closed = true
            if not completed then
                cancelled, dismissed = true, true
            end
            close_widget(self)
        end
        UIManager:show(dialog)

        local previous = 0
        local function poll()
            local stopping = isCancelled()
            if ffiutil.isSubProcessDone(worker.pid) then
                if not stopping then
                    if batch and pathAttributes(entry.path) then
                        -- Also check for files that appeared while this one was transferring.
                        skipped = skipped + 1
                    elseif lfs.attributes(worker.done) and os.rename(worker.body, entry.path) then
                        saved = saved + 1
                        if on_saved and not pcall(on_saved) then
                            logger.warn("GDrive: could not remember the download folder")
                        end
                    else
                        failed = failed + 1
                    end
                end
                worker.cleanup()
                completed = true
                if not closed then UIManager:close(dialog) end
                advance()
                return
            end
            if stopping then
                -- Reap before removing files the subprocess can still write.
                ffiutil.terminateSubProcess(worker.pid)
            else
                local bytes = lfs.attributes(worker.body, "size") or 0
                if bytes ~= previous then
                    previous = bytes
                    update(bytes)
                end
            end
            UIManager:scheduleIn(POLL_INTERVAL, poll)
        end
        UIManager:scheduleIn(POLL_INTERVAL, poll)
    end

    advance = function()
        while not isCancelled() and index < #entries do
            index = index + 1
            local entry = entries[index]
            if not entry.path then
                failed = failed + 1
            elseif batch and pathAttributes(entry.path) then
                skipped = skipped + 1
            else
                local total = tonumber(entry.file.size)
                local worker = startWorker(entry.file, entry.path, auth, total)
                if worker then return watch(worker, entry, total) end
                failed = failed + 1
            end
        end
        finish()
    end
    advance()
end

function M.start(file, dest_path, auth, on_saved)
    runQueue({ { file = file, path = dest_path } }, auth, on_saved, false)
end

function M.startBatch(files, directory, auth, on_saved, is_current, on_complete)
    local prefix = directory:gsub("/+$", "") .. "/"
    local entries = {}
    for _, file in ipairs(files) do
        local name = file.name:gsub("[\\/]", "_")
        local path
        if name ~= "" and name ~= "." and name ~= ".." and not name:find("%z") then
            path = prefix .. name
        end
        entries[#entries + 1] = { file = file, path = path }
    end
    runQueue(entries, auth, on_saved, true, is_current, on_complete)
end

return M
