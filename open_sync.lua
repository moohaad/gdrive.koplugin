--- Book-open sync: run Drive I/O in workers; apply results only on KOReader's UI thread.
local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")
local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local network = require("network")
local profiles = require("profiles")
local time = require("ui/time")

local M = {}
local FOLDER = "application/vnd.google-apps.folder"
local VOCABULARY = "vocabulary_builder.sqlite3"
local POLL_INTERVAL = 0.25
local PHASE_TIMEOUT = 60
local active, pending
local serial = 0

local function reserveDir(root)
    for _ = 1, 20 do
        serial = serial + 1
        local path = string.format("%s/.open-sync-%d-%d", root, os.time(), serial)
        if lfs.mkdir(path) then return path end
        if not lfs.attributes(path) then return end
    end
end

local function writeResult(path, data)
    local encoded = json.encode(data)
    local file = io.open(path, "wb")
    if not file then return end
    local written = file:write(encoded)
    local closed = file:close()
    if not written or not closed then os.remove(path) end
end

local function readResult(path)
    local file = io.open(path, "rb")
    if not file then return end
    local encoded = file:read("*a")
    file:close()
    local ok, data = pcall(json.decode, encoded)
    if ok and type(data) == "table" then return data end
end

local function getToken(auth)
    if auth.access_token and auth.access_token ~= "" and os.time() < (auth.token_expiry or 0) - 60 then
        return auth.access_token
    end
    local data = network.refreshToken(auth.client_id, auth.client_secret, auth.refresh_token)
    return data and data.access_token
end

-- Preserve the difference between confirmed absence and a failed lookup.
local function find(token, name, parent, mime_type)
    local file, err = network.findFile(token, name, parent, mime_type)
    if err or (file and not profiles.isId(file.id)) then return nil, false end
    return file, true
end

local function fetchAnnotations(token, folder, name, path)
    local subfolder, found = find(token, "annotations", folder, FOLDER)
    if not found then return end
    if not subfolder then return {} end
    local remote, looked_up = find(token, name, subfolder.id)
    if not looked_up then return end
    if remote and not network.downloadFileStream(token, remote.id, path) then return end
    return { folder = subfolder.id, id = remote and remote.id }
end

local function fetchProgress(token, folder, name, path)
    local subfolder = find(token, "progress", folder, FOLDER)
    if not subfolder then return end
    local remote = find(token, name:gsub("%.json$", "_progress.json"), subfolder.id)
    return remote and network.downloadFileStream(token, remote.id, path) or nil
end

local function fetchVocabulary(request, token, folder, path)
    local remote, found = find(token, VOCABULARY, folder)
    if not found then return end
    local local_mtime = request.vocabulary_mtime
    if not remote then
        return local_mtime and { action = "upload" }
    end
    if local_mtime then
        local remote_mtime = request.parse_drive_time(remote.modifiedTime)
        if not remote_mtime or remote_mtime == 0 then return end
        if local_mtime > remote_mtime + 10 then return { action = "upload", id = remote.id } end
        if remote_mtime <= local_mtime + 10 then return end
    end
    if network.downloadFileStream(token, remote.id, path) then return { action = "download" } end
end

local function fetch(request, paths)
    local token = getToken(request.auth)
    if not token then return end
    local folder = request.cached_folder
    if not profiles.isId(folder) then
        local match, found = find(token, "KOReader_Sync", request.parent, FOLDER)
        if not found then return end
        folder = match and match.id
    end
    if not folder then
        -- Only a later, still-current job may create folders and files.
        local needs_vocab = request.want_vocabulary and request.vocabulary_mtime
        return { annotations = {}, vocabulary = needs_vocab and { action = "upload" } or nil }
    end
    return {
        sync_folder = folder,
        annotations = fetchAnnotations(token, folder, request.annotation_name, paths.annotation_in),
        progress = request.want_progress and fetchProgress(token, folder, request.annotation_name, paths.progress_in),
        vocabulary = request.want_vocabulary and fetchVocabulary(request, token, folder, paths.vocabulary_in),
    }
end

local function writeFile(token, id, path, name, folder)
    if id then return network.updateFile(token, id, path) end
    return network.uploadFile(token, path, name, folder)
end

local function upload(request, paths, input)
    local token = getToken(request.auth)
    if not token then return end
    local fetched, choices = input.fetched, input.choices
    local folder = fetched.sync_folder or network.createFolder(token, "KOReader_Sync", request.parent)
    if not profiles.isId(folder) then return end
    local result = { sync_folder = folder }
    if choices.annotations and fetched.annotations then
        local ann = fetched.annotations
        local subfolder = ann.folder or network.createFolder(token, "annotations", folder)
        if profiles.isId(subfolder) then
            result.annotation_folder = subfolder
            result.annotations = writeFile(token, ann.id, paths.annotation_out, request.annotation_name, subfolder)
        end
    end
    if choices.vocabulary and fetched.vocabulary and fetched.vocabulary.action == "upload" then
        result.vocabulary = writeFile(token, fetched.vocabulary.id, paths.vocabulary_out, VOCABULARY, folder)
    end
    return result
end

local function launch(job, action, result_path, input)
    -- Only capture job-local, plain data in the worker closure, never the job's UI callbacks.
    local request, paths = job.request, job.paths
    local pid = ffiutil.runInSubProcess(function()
        local ok = pcall(function()
            local result = action(request, paths, input)
            if result then writeResult(result_path, result) end
        end)
        if not ok then os.remove(result_path) end
    end)
    if not pid then return false end
    job.pid, job.result_path = pid, result_path
    job.deadline = time.now() + time.s(PHASE_TIMEOUT)
    return true
end

function M.cancel(owner)
    if pending and (not owner or pending.owner == owner) then pending = nil end
    if active and (not owner or active.options.owner == owner) then active.cancelled = true end
end

function M.isWriting(account, parent)
    return active and active.writing and active.options.account == account and active.request.parent == parent
end

function M.start(options)
    if not options.is_current() then return end
    if active then
        active.cancelled = true
        pending = options
        return
    end
    local dir = reserveDir(options.stage_root)
    if not dir then
        logger.warn("GDrive: cannot stage book-open sync")
        return
    end
    local job = {
        options = options,
        request = {
            auth = options.auth,
            parent = options.parent,
            cached_folder = options.cached_folder,
            annotation_name = options.annotation_name,
            want_progress = options.want_progress,
            want_vocabulary = options.want_vocabulary,
            vocabulary_mtime = options.vocabulary_mtime,
            parse_drive_time = options.parse_drive_time,
        },
        paths = {
            annotation_in = dir .. "/annotations.in", annotation_out = dir .. "/annotations.out",
            progress_in = dir .. "/progress.in",
            vocabulary_in = dir .. "/vocabulary.in", vocabulary_out = dir .. "/vocabulary.out",
            fetch_result = dir .. "/fetch.json", upload_result = dir .. "/upload.json",
        },
    }
    active = job

    local function finish(failed)
        if failed then logger.warn("GDrive: book-open sync failed in " .. (job.writing and "upload" or "fetch")) end
        for _, path in pairs(job.paths) do os.remove(path) end
        lfs.rmdir(dir)
        active = nil
        local next_job = pending
        pending = nil
        if next_job then M.start(next_job) end
    end

    local function poll()
        if not options.is_current() then job.cancelled = true end
        if not ffiutil.isSubProcessDone(job.pid) then
            if time.now() >= job.deadline then job.cancelled, job.timed_out = true, true end
            if job.cancelled then ffiutil.terminateSubProcess(job.pid) end
            UIManager:scheduleIn(POLL_INTERVAL, poll)
            return
        end
        if job.cancelled then return finish(job.timed_out) end
        local result = readResult(job.result_path)
        if not result then return finish(true) end
        if job.writing then
            local ok = pcall(options.committed, result, job.paths)
            return finish(not ok or result.annotations == false or result.vocabulary == false)
        end
        local ok, choices = pcall(options.apply, result, job.paths)
        if not ok then return finish(true) end
        if not (choices and (choices.annotations or choices.vocabulary)) or job.cancelled or not options.is_current() then
            return finish()
        end
        job.writing = true
        if not launch(job, upload, job.paths.upload_result, { fetched = result, choices = choices }) then
            return finish(true)
        end
        UIManager:scheduleIn(POLL_INTERVAL, poll)
    end

    if not launch(job, fetch, job.paths.fetch_result) then return finish(true) end
    UIManager:scheduleIn(POLL_INTERVAL, poll)
end

return M
