local json = require("json")
local _ = require("gettext")

local M = {}

function M.isId(value)
    return type(value) == "string" and value:match("^[A-Za-z0-9_-]+$") ~= nil
end

local function readFile(path)
    local file, _, errno = io.open(path, "r")
    if not file then return nil, errno end
    local contents = file:read("*a")
    file:close()
    return contents
end

local function decodeObject(contents)
    local ok, data = pcall(json.decode, contents)
    if ok and type(data) == "table" then return data end
end

local function pathError(message, path)
    return nil, message .. "\n" .. path
end

function M.load(data_dir)
    local path = data_dir .. "/config.json"
    local contents, errno = readFile(path)
    if not contents then
        if errno == 2 then -- ENOENT
            return {
                implicit = true,
                names = { "Default" },
                profiles = { Default = { account = "default", sync_parent = "root" } },
            }
        end
        return pathError(_("Cannot read Google Drive configuration."), path)
    end
    local data = decodeObject(contents)
    if not data or type(data.profiles) ~= "table" or next(data.profiles) == nil then
        return pathError(_("Google Drive configuration must contain named profiles."), path)
    end

    local config = { names = {}, profiles = {} }
    for name, profile in pairs(data.profiles) do
        if type(name) ~= "string" or not name:match("%S") or name:find("%c")
                or type(profile) ~= "table" or profile[1] ~= nil then
            return pathError(_("Invalid profile in Google Drive configuration."), path)
        end
        local account = profile.account
        if account == nil then account = "default" end
        local folder_id = profile.folder_id
        local sync_here = profile.sync_in_profile_folder
        local error_text
        if not M.isId(account) then
            error_text = _("Invalid account name for profile:")
        elseif folder_id ~= nil and not M.isId(folder_id) then
            error_text = _("Invalid Google Drive folder ID for profile:")
        elseif sync_here ~= nil and type(sync_here) ~= "boolean" then
            error_text = _("sync_in_profile_folder must be true or false for profile:")
        end
        if error_text then return pathError(error_text .. " " .. name, path) end

        table.insert(config.names, name)
        config.profiles[name] = {
            account = account,
            folder_id = folder_id,
            sync_parent = (sync_here and folder_id) or "root",
        }
    end
    table.sort(config.names)
    return config
end

function M.loadCredentials(data_dir, account)
    if not M.isId(account) then return nil, _("Invalid Google Drive account name.") end
    local account_dir = data_dir .. "/accounts/" .. account
    local client_path = account_dir .. "/client_id.json"
    local token_path = account_dir .. "/refresh_token.txt"

    local contents = readFile(client_path)
    if not contents then return pathError(_("Cannot read OAuth client credentials."), client_path) end
    local data = decodeObject(contents)
    local client = data and (data.installed or data.web)
    if type(client) ~= "table" or type(client.client_id) ~= "string" or not client.client_id:match("%S")
            or type(client.client_secret) ~= "string" or not client.client_secret:match("%S") then
        return pathError(_("Invalid OAuth client credentials."), client_path)
    end

    local token = readFile(token_path)
    if not token then return pathError(_("Cannot read the OAuth refresh token."), token_path) end
    token = token:match("^%s*(%S+)%s*$")
    if not token or token:find('[%c"{}]') then
        return pathError(_("The refresh token file must contain only the token."), token_path)
    end
    return {
        client_id = client.client_id,
        client_secret = client.client_secret,
        refresh_token = token,
        sync_folders = {},
    }
end

return M
