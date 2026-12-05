--- Annotation helpers for GDrive sync.
--- Mirrors AnnotationSync's annotations.lua exactly: keyed JSON map,
--- 3-way merge with intersection-based deleted-detection via cached snapshot.

local docsettings = require("frontend/docsettings")
local json = require("json")
local UIManager = require("ui/uimanager")
local Event = require("ui/event")
local utils = require("utils")

local M = {}

function M.flush_metadata(document)
    if document and document.file then
        local ds = docsettings:open(document.file)
        if ds and type(ds.flush) == "function" then
            pcall(function() ds:flush() end)
        end
        if ds and type(ds.close) == "function" then
            pcall(function() ds:close() end)
        end
    end
end

function M.write_annotations_json(document, stored_annotations, sdr_dir, annotation_filename, ui)
    if not document or not sdr_dir then
        return false
    end
    M.flush_metadata(document)
    local annotation_map = M.list_to_map(stored_annotations)
    local json_path = sdr_dir .. "/" .. annotation_filename
    local f = io.open(json_path, "w")
    if f then
        f:write(json.encode(annotation_map))
        f:close()
        return json_path
    end
    return false
end

function M.is_annotation(candidate)
    return candidate and candidate.pos0 and candidate.pos1
end

function M.is_bookmark(candidate)
    return candidate and candidate.page and not M.is_annotation(candidate)
end

function M.annotation_key(annotation)
    if M.is_annotation(annotation) then
        local p0 = ""
        local p1 = ""
        if type(annotation.pos0) == "table" then
            p0 = tostring(annotation.pos0.x / annotation.pos0.zoom)
            p1 = tostring(annotation.pos1.x / annotation.pos1.zoom)
        else
            p0 = annotation.pos0
            p1 = annotation.pos1
        end
        return p0 .. "|" .. p1
    elseif M.is_bookmark(annotation) then
        return "BOOKMARK|" .. tostring(annotation.page)
    end
end

function M.list_to_map(annotations)
    local map = {}
    if type(annotations) == "table" then
        for _, ann in ipairs(annotations) do
            local key = M.annotation_key(ann)
            if type(key) == "string" then
                map[key] = ann
            end
        end
    end
    return map
end

function M.map_to_list(map)
    local list = {}
    if type(map) == "table" then
        for _, ann in pairs(map) do
            if ann and not ann.deleted then
                if M.is_annotation(ann) or M.is_bookmark(ann) then
                    table.insert(list, ann)
                end
            end
        end
    end
    return list
end

local function compare_positions(a, b, document)
    if type(a) == "number" and type(b) == "number" then
        return b - a
    end
    if type(a) == "string" and type(b) == "string" then
        return document:compareXPointers(a, b)
    end
    if type(a) == "table" and type(b) == "table" then
        return document:comparePositions(a, b)
    end
end

local function positions_intersect(a, b, document)
    if not a or not b then
        return false
    end
    if M.annotation_key(a) == M.annotation_key(b) then
        return true
    end
    if not a.pos0 or not a.pos1 or not b.pos0 or not b.pos1 then
        return false
    end
    if compare_positions(a.pos0, b.pos0, document) >= 0 and compare_positions(b.pos0, a.pos1, document) >= 0 then
        return true
    end
    if compare_positions(b.pos0, a.pos0, document) >= 0 and compare_positions(a.pos0, b.pos1, document) >= 0 then
        return true
    end
    return false
end

function M.get_deleted_annotations(local_map, cached_map, document)
    if type(cached_map) == "table" and type(local_map) == "table" then
        for cached_k, cached_v in pairs(cached_map) do
            if cached_k ~= "__progress__" then
            local found = false
            for _, local_v in pairs(local_map) do
                if positions_intersect(cached_v, local_v, document) then
                    found = true
                    break
                end
            end
            if not found then
                cached_v.deleted = true
                local_map[cached_k] = cached_v
            end
            end
        end
    end
end

function M.sync_callback(widget, local_file, cached_file, income_file)
    return M.merge_and_apply(widget, utils.read_json(local_file), utils.read_json(cached_file),
        utils.read_json(income_file), local_file)
end

--- Merge a live annotation map and stage the exact bytes that will be uploaded.
function M.merge_and_apply(widget, local_map, cached_map, income_map, output_path)
    local document = widget.ui.document

    -- Mark deleted annotations in local_map
    M.get_deleted_annotations(local_map, cached_map, document)

    -- Merge logic: cached as base, then income, then local
    local merged = {}
    for k, v in pairs(cached_map) do
        merged[k] = v
    end

    local function resolve_intersections(map, new_ann)
        for key, ann in pairs(map) do
            if positions_intersect(ann, new_ann, document) then
                local ann_time = ann.datetime_updated or ann.datetime or 0
                local new_time = new_ann.datetime_updated or new_ann.datetime or 0
                if ann_time < new_time then
                    map[key] = nil
                else
                    return false
                end
            end
        end
        return true
    end

    for k, v in pairs(income_map) do
        if k ~= "__progress__" and resolve_intersections(merged, v) then
            merged[k] = v
        end
    end
    for k, v in pairs(local_map) do
        if k ~= "__progress__" and resolve_intersections(merged, v) then
            merged[k] = v
        end
    end

    -- Do not apply a result that could not be staged for upload.
    local content = json.encode(merged)
    local f = io.open(output_path, "w")
    if not f then return false end
    local written = f:write(content)
    local closed = f:close()
    if not written or not closed then return false end

    -- Write merged annotations back to memory
    if widget and widget.ui and widget.ui.annotation then
        local merged_list = M.map_to_list(merged)
        table.sort(merged_list, function(a, b)
            return compare_positions(a.page, b.page, widget.ui.document) > 0
        end)
        widget.ui.annotation.annotations = merged_list
        widget.ui.annotation:onSaveSettings()
        if #merged_list > 0 then
            UIManager:broadcastEvent(Event:new("AnnotationsModified", widget.ui.annotation.annotations))
        end
        if not widget.ui.document.is_pdf then
            widget.ui.document:render()
            widget.ui.view:recalculate()
            UIManager:setDirty(widget.ui.view.dialog, "partial")
        end
    end

    return true
end

return M
