local Protocol = {}

Protocol.CMD_OK = "<CMD OK>"
Protocol.CMD_ERROR = "<CMD Error>"
Protocol.DEFAULT_TIMEOUT_SEC = 30
Protocol.MAX_DURATION_SEC = 86400

---@param cmdline string
---@return string[]
function Protocol.split_cmdline(cmdline)
    local tokens = {}
    if type(cmdline) ~= "string" then
        return tokens
    end
    for token in cmdline:gmatch("%S+") do
        tokens[#tokens + 1] = token
    end
    return tokens
end

---@param line string
---@return "ok"|"error"|"data"
function Protocol.classify_line(line)
    if line == Protocol.CMD_OK then
        return "ok"
    end
    if line == Protocol.CMD_ERROR then
        return "error"
    end
    return "data"
end

---@param addr integer|string
---@return string
function Protocol.normalize_addr_hex(addr)
    if type(addr) == "number" then
        return string.format(":%08x", math.tointeger(addr) or 0)
    end
    local s = tostring(addr)
    if s:sub(1, 1) == ":" then
        local num = tonumber(s:sub(2), 16)
        if num then
            return string.format(":%08x", num)
        end
    end
    return s
end

---@param raw any
---@return integer?
local function parse_port(raw)
    if type(raw) == "number" then
        local n = math.tointeger(raw)
        if n and n >= 1 and n <= 65535 then
            return n
        end
        return nil
    end
    if type(raw) ~= "string" or not raw:match("^%d+$") then
        return nil
    end
    local n = math.tointeger(raw)
    if n and n >= 1 and n <= 65535 then
        return n
    end
    return nil
end

---@param raw any
---@return number?
local function parse_positive_number(raw)
    local n = tonumber(raw)
    if n == nil or n ~= n or n <= 0 or n == math.huge or n > Protocol.MAX_DURATION_SEC then
        return nil
    end
    return n
end

---@class skynet_console.ParsedArgs
---@field ok boolean
---@field help boolean?
---@field err string?
---@field port integer?
---@field watch_sec number?
---@field timeout_sec number?
---@field command string?

---@param argv string[]
---@param env table<string, string?>?
---@return skynet_console.ParsedArgs
function Protocol.parse_args(argv, env)
    local port_raw = env and env.SKYNET_DEBUG_CONSOLE_PORT or nil
    local watch_sec = nil
    local timeout_sec = Protocol.DEFAULT_TIMEOUT_SEC
    local cmd_parts = {}
    local stop_opts = false

    local i = 1
    while i <= #argv do
        local token = argv[i]
        if not stop_opts and token == "--" then
            stop_opts = true
        elseif not stop_opts and (token == "-h" or token == "--help") then
            return { ok = true, help = true }
        elseif not stop_opts and (token == "-p" or token == "--port") then
            i = i + 1
            if i > #argv then
                return { ok = false, err = "选项 " .. token .. " 缺少端口参数" }
            end
            port_raw = argv[i]
        elseif not stop_opts and token:match("^%-p%d+$") then
            port_raw = token:sub(3)
        elseif not stop_opts and (token == "-w" or token == "--watch") then
            i = i + 1
            if i > #argv then
                return { ok = false, err = "选项 " .. token .. " 缺少刷新间隔秒数" }
            end
            watch_sec = parse_positive_number(argv[i])
            if not watch_sec then
                return { ok = false, err = "无效的刷新间隔秒数: " .. tostring(argv[i]) }
            end
        elseif not stop_opts and (token == "-t" or token == "--timeout") then
            i = i + 1
            if i > #argv then
                return { ok = false, err = "选项 " .. token .. " 缺少超时秒数" }
            end
            timeout_sec = parse_positive_number(argv[i])
            if not timeout_sec then
                return { ok = false, err = "无效的超时秒数: " .. tostring(argv[i]) }
            end
        elseif not stop_opts and token:sub(1, 1) == "-" and #cmd_parts == 0 then
            return { ok = false, err = "未知选项: " .. token }
        else
            stop_opts = true
            cmd_parts[#cmd_parts + 1] = token
        end
        i = i + 1
    end

    if port_raw == nil or port_raw == "" then
        return {
            ok = false,
            err = "缺少控制台端口：请通过 -p <端口> 指定或设置环境变量 SKYNET_DEBUG_CONSOLE_PORT",
        }
    end
    local port = parse_port(port_raw)
    if not port then
        return { ok = false, err = "无效的端口（须为 1..65535 整数）: " .. tostring(port_raw) }
    end

    local command = nil
    if #cmd_parts > 0 then
        local raw_cmd = table.concat(cmd_parts, " ")
        if raw_cmd:find("[\r\n]") then
            return { ok = false, err = "命令不能包含换行符" }
        end
        local trimmed = raw_cmd:match("^%s*(.-)%s*$")
        if trimmed == "" then
            return { ok = false, err = "命令不能为空" }
        end
        command = trimmed
    end
    if watch_sec ~= nil and command == nil then
        return { ok = false, err = "使用 -w 刷新模式时必须指定要执行的命令" }
    end

    return {
        ok = true,
        port = port,
        watch_sec = watch_sec,
        timeout_sec = timeout_sec,
        command = command,
    }
end

return Protocol
