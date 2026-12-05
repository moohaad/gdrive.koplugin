local json = require("json")
local ltn12 = require("ltn12")

local M = {}

local TOKEN_URL = "https://oauth2.googleapis.com/token"

function M.request(params)
    local ok, https = pcall(require, "ssl.https")
    if not ok then return nil, 0, "SSL module missing" end
    
    local response_body = {}
    local request_params = {
        url = params.url,
        method = params.method or "GET",
        headers = params.headers or {},
        sink = ltn12.sink.table(response_body),
        protocol = "tlsv1_2",
        verify = "none",
    }
    
    request_params.headers["User-Agent"] = "KOReader/GDrive"
    request_params.headers["Accept"] = "application/json"

    if params.body then
        request_params.source = ltn12.source.string(params.body)
        request_params.headers["Content-Length"] = #params.body
    end
    
    local ok_req, res, code, _, status = pcall(https.request, request_params)
    if not ok_req then return nil, 0, tostring(res) end
    
    return table.concat(response_body), code, status
end

function M.refreshToken(client_id, client_secret, refresh_token)
    local body = string.format(
        "client_id=%s&client_secret=%s&refresh_token=%s&grant_type=refresh_token", 
        client_id, client_secret, refresh_token
    )
    local res_body, _, status = M.request({
        url = TOKEN_URL,
        method = "POST",
        headers = { ["Content-Type"] = "application/x-www-form-urlencoded" },
        body = body
    })
    
    if not res_body or res_body == "" then return nil, "Conn Error: " .. tostring(status) end
    local ok, data = pcall(json.decode, res_body)
    if ok and data and data.access_token then return data end
    return nil, "Refresh Failed"
end

function M.getAccountEmail(access_token)
    local body, code = M.request({
        url = "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress)",
        headers = { ["Authorization"] = "Bearer " .. access_token },
    })
    if code ~= 200 or not body then return end
    local ok, data = pcall(json.decode, body)
    local user = ok and type(data) == "table" and data.user
    if type(user) == "table" and type(user.emailAddress) == "string" then return user.emailAddress end
end

function M.findFile(access_token, name, parent_id, mime_type)
    local q = string.format("name = '%s' and trashed = false", name)
    if parent_id then
        q = q .. string.format(" and '%s' in parents", parent_id)
    end
    if mime_type then
        q = q .. string.format(" and mimeType = '%s'", mime_type)
    end
    local q_enc = q:gsub(" ", "%%20"):gsub("'", "%%27"):gsub("=", "%%3D")
    local url = "https://www.googleapis.com/drive/v3/files?fields=files(id,name,mimeType,modifiedTime)&q=" .. q_enc

    local res_body, code = M.request({
        url = url,
        headers = { ["Authorization"] = "Bearer " .. access_token }
    })
    if code ~= 200 then return nil, "Drive lookup failed" end
    local ok, data = pcall(json.decode, res_body or "")
    local files = ok and type(data) == "table" and data.files
    if type(files) ~= "table" then return nil, "Invalid Drive lookup response" end
    local file = files[1]
    if next(files) ~= nil and (type(file) ~= "table" or type(file.id) ~= "string" or file.id == "") then
        return nil, "Invalid Drive lookup response"
    end
    return file
end

function M.listFiles(access_token, folder_id)
    local q = folder_id and ("'" .. folder_id .. "' in parents and trashed = false") or "'root' in parents and trashed = false"
    local q_enc = q:gsub(" ", "%%20"):gsub("'", "%%27"):gsub("=", "%%3D")
    local url = "https://www.googleapis.com/drive/v3/files?pageSize=1000&orderBy=name_natural"
        .. "&fields=nextPageToken,files(id,name,mimeType,size)&q=" .. q_enc

    local files, seen_files, seen_cursors = {}, {}, {}
    local next_url = url
    while true do
        local body, code = M.request({
            url = next_url,
            headers = { ["Authorization"] = "Bearer " .. access_token },
        })
        if code ~= 200 or not body then return nil, "Network Error" end
        local ok, page = pcall(json.decode, body)
        if not ok or type(page) ~= "table" or type(page.files) ~= "table" then return nil, "Parse Error" end
        for _, file in ipairs(page.files) do
            if type(file) ~= "table" or type(file.id) ~= "string" or type(file.name) ~= "string" then
                return nil, "Parse Error"
            end
            if not seen_files[file.id] then
                seen_files[file.id] = true
                files[#files + 1] = file
            end
        end
        local cursor = page.nextPageToken
        if cursor == nil or cursor == "" then break end
        if type(cursor) ~= "string" or seen_cursors[cursor] then return nil, "Invalid page token" end
        seen_cursors[cursor] = true
        local encoded = cursor:gsub("[^%w%-%._~]", function(char) return string.format("%%%02X", char:byte()) end)
        next_url = url .. "&pageToken=" .. encoded
    end
    return { files = files }
end

function M.uploadFile(access_token, local_path, name, parent_id)
    local f = io.open(local_path, "rb")
    if not f then return false end
    local file_content = f:read("*a")
    f:close()
    if not file_content then return false end

    local metadata = {
        name = name,
        parents = parent_id and {parent_id} or nil
    }
    local meta_json = json.encode(metadata)
    local boundary = "gdrive_boundary_" .. tostring(os.time())
    local body = "--" .. boundary .. "\r\n"
        .. "Content-Type: application/json; charset=UTF-8\r\n\r\n"
        .. meta_json .. "\r\n"
        .. "--" .. boundary .. "\r\n"
        .. "Content-Type: application/octet-stream\r\n\r\n"
        .. file_content .. "\r\n"
        .. "--" .. boundary .. "--"

    local url = "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart"
    local res_body = M.request({
        url = url,
        method = "POST",
        headers = {
            ["Authorization"] = "Bearer " .. access_token,
            ["Content-Type"] = "multipart/related; boundary=" .. boundary,
        },
        body = body,
    })

    local ok, data = pcall(json.decode, res_body or "")
    return ok and data and data.id ~= nil
end

function M.updateFile(access_token, file_id, local_path)
    local f = io.open(local_path, "rb")
    if not f then return false end
    local file_content = f:read("*a")
    f:close()
    if not file_content then return false end

    local url = string.format("https://www.googleapis.com/upload/drive/v3/files/%s?uploadType=media", file_id)
    local res_body = M.request({
        url = url,
        method = "PATCH",
        headers = {
            ["Authorization"] = "Bearer " .. access_token,
            ["Content-Type"] = "application/octet-stream",
        },
        body = file_content,
    })

    local ok, data = pcall(json.decode, res_body or "")
    return ok and data and data.id ~= nil
end

function M.createFolder(access_token, name, parent_id)
    local url = "https://www.googleapis.com/drive/v3/files"
    local metadata = {
        name = name,
        mimeType = "application/vnd.google-apps.folder",
        parents = parent_id and {parent_id} or nil
    }
    
    local res_body = M.request({
        url = url,
        method = "POST",
        headers = { 
            ["Authorization"] = "Bearer " .. access_token,
            ["Content-Type"] = "application/json"
        },
        body = json.encode(metadata)
    })
    
    local ok, data = pcall(json.decode, res_body or "")
    if ok and data and data.id then return data.id end
    return nil
end

-- Stream into a staging file. The download job owns cleanup and publication.
function M.downloadFileStream(access_token, file_id, staging_path, expected_size)
    local available, https = pcall(require, "ssl.https")
    if not available then return false end

    local file = io.open(staging_path, "wb")
    if not file then return false end

    local bytes_written, write_failed = 0, false
    local ok, response, code, headers = pcall(https.request, {
        url = string.format("https://www.googleapis.com/drive/v3/files/%s?alt=media", file_id),
        method = "GET",
        headers = {
            ["Authorization"] = "Bearer " .. access_token,
            ["User-Agent"] = "KOReader/GDrive",
        },
        protocol = "tlsv1_2",
        verify = "none",
        sink = function(chunk, err)
            if err then return nil, err end
            if not chunk then return 1 end
            local written, write_error = file:write(chunk)
            if not written then
                write_failed = true
                return nil, write_error
            end
            bytes_written = bytes_written + #chunk
            return 1
        end,
    })
    local closed = file:close()
    if not (ok and response and code == 200 and closed) or write_failed then return false end
    local content_length = type(headers) == "table" and tonumber(headers["content-length"])
    local expected = content_length or expected_size
    return not expected or expected == bytes_written
end

function M.downloadFileSync(access_token, file_id, dest_path)
    local url = string.format("https://www.googleapis.com/drive/v3/files/%s?alt=media", file_id)
    local res_body, code = M.request({
        url = url,
        headers = { ["Authorization"] = "Bearer " .. access_token }
    })
    if code == 200 and res_body then
        local f = io.open(dest_path, "wb")
        if f then
            f:write(res_body)
            f:close()
            return true
        end
    end
    return false
end

return M
