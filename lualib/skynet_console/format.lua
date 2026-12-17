local Format = {}

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---@param value number?
---@return string
function Format.bytes(value)
    if not is_finite_number(value) then
        return "-"
    end
    local abs_v = math.abs(value)
    if abs_v < 1024 then
        return string.format("%d B", math.floor(value + 0.5))
    end
    if abs_v < 1024 * 1024 then
        return string.format("%.1f KB", value / 1024)
    end
    if abs_v < 1024 * 1024 * 1024 then
        return string.format("%.2f MB", value / (1024 * 1024))
    end
    return string.format("%.2f GB", value / (1024 * 1024 * 1024))
end

---@param kb number?
---@return string
function Format.kb(kb)
    if not is_finite_number(kb) then
        return "-"
    end
    if math.abs(kb) < 1024 then
        return string.format("%.1f KB", kb)
    end
    if math.abs(kb) < 1024 * 1024 then
        return string.format("%.2f MB", kb / 1024)
    end
    return string.format("%.2f GB", kb / (1024 * 1024))
end

---@param value number?
---@return string
function Format.percent(value)
    if not is_finite_number(value) then
        return "-"
    end
    return string.format("%.1f%%", value)
end

---@param value number?
---@param decimals integer?
---@return string
function Format.number(value, decimals)
    if not is_finite_number(value) then
        return "-"
    end
    local d = decimals or 1
    if d <= 0 then
        return string.format("%d", math.floor(value + 0.5))
    end
    return string.format("%." .. tostring(d) .. "f", value)
end

---@param sec number?
---@return string
function Format.duration_ms(sec)
    if not is_finite_number(sec) then
        return "-"
    end
    local ms = sec * 1000
    if ms < 10 then
        return string.format("%.2fms", ms)
    end
    if ms < 1000 then
        return string.format("%.1fms", ms)
    end
    return string.format("%.2fs", sec)
end

---@param str string
---@param width integer
---@param align "left"|"right"?
---@return string
local function pad_cell(str, width, align)
    local len = #str
    if len >= width then
        return str
    end
    local pad = string.rep(" ", width - len)
    if align == "right" then
        return pad .. str
    end
    return str .. pad
end

---@param headers string[]
---@param rows string[][]
---@param aligns ("left"|"right")[]?
---@return string
function Format.table(headers, rows, aligns)
    local col_count = #headers
    local widths = {}
    for c = 1, col_count do
        widths[c] = #tostring(headers[c])
    end
    for r = 1, #rows do
        local row = rows[r]
        for c = 1, col_count do
            local cell = tostring(row[c] ~= nil and row[c] or "")
            if #cell > widths[c] then
                widths[c] = #cell
            end
        end
    end

    local lines = {}
    local header_parts = {}
    local sep_parts = {}
    for c = 1, col_count do
        local a = aligns and aligns[c] or "left"
        header_parts[c] = pad_cell(tostring(headers[c]), widths[c], a)
        sep_parts[c] = string.rep("-", widths[c])
    end
    lines[1] = table.concat(header_parts, "  "):gsub("%s+$", "")
    lines[2] = table.concat(sep_parts, "  ")

    for r = 1, #rows do
        local row = rows[r]
        local parts = {}
        for c = 1, col_count do
            local a = aligns and aligns[c] or "left"
            local cell = tostring(row[c] ~= nil and row[c] or "")
            parts[c] = pad_cell(cell, widths[c], a)
        end
        lines[#lines + 1] = table.concat(parts, "  "):gsub("%s+$", "")
    end
    return table.concat(lines, "\n")
end

---@param value any
---@param depth integer
---@param max_depth integer
---@param seen table<table, boolean>
---@return string
local function format_value_inner(value, depth, max_depth, seen)
    local t = type(value)
    if t ~= "table" then
        return tostring(value)
    end
    if seen[value] then
        return "<cycle>"
    end
    if depth >= max_depth then
        return "{...}"
    end
    seen[value] = true
    local keys = {}
    for k in pairs(value) do
        keys[#keys + 1] = k
    end
    table.sort(keys, function(a, b)
        local ta, tb = type(a), type(b)
        if ta == tb and (ta == "number" or ta == "string") then
            return a < b
        end
        return tostring(a) < tostring(b)
    end)
    local parts = {}
    for i = 1, #keys do
        local k = keys[i]
        local v = format_value_inner(value[k], depth + 1, max_depth, seen)
        parts[i] = string.format("%s=%s", tostring(k), v)
    end
    seen[value] = nil
    return "{" .. table.concat(parts, ", ") .. "}"
end

---@param value any
---@param max_depth integer?
---@return string
function Format.value(value, max_depth)
    return format_value_inner(value, 0, max_depth or 4, {})
end

return Format
