-- skynet-console 客户端：基于 Lua 5.5 + luaposix 连接 127.0.0.1 控制台端口。
-- 用法: skynet-console [-p 端口] [-w 秒] [-t 超时秒] [命令...]

local script_dir = arg[0]:match("^(.*)/[^/]+$") or "."
local console_root = script_dir:match("^(.*)/client$") or (script_dir .. "/..")
package.path = console_root .. "/lualib/?.lua;" .. console_root .. "/lualib/?/init.lua;" .. package.path

local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")
local errno = require("posix.errno")
local ptime = require("posix.time")
local signal = require("posix.signal")
local Protocol = require("skynet_console.protocol")

local HOST = "127.0.0.1"

local USAGE = [[用法: skynet-console [-p 端口] [-w 秒] [-t 超时秒] [命令...]

选项:
  -p, --port <端口>      控制台端口（默认读取环境变量 SKYNET_DEBUG_CONSOLE_PORT）
  -w, --watch <秒>       按指定秒数持续刷新执行命令
  -t, --timeout <秒>     单次命令读写超时秒数（默认 30）
  -h, --help             显示本帮助

示例:
  skynet-console -p 18000 top cpu 1
  skynet-console -p 18000 -w 2 top mqlen 1
  skynet-console -p 18000 diagnose
  skynet-console -p 18000                  # 不带命令进入交互式 REPL]]

---@param sec number
---@return integer
---@return integer
local function split_sec_usec(sec)
    local whole = math.floor(sec)
    local usec = math.floor((sec - whole) * 1e6 + 0.5)
    if usec >= 1000000 then
        whole = whole + 1
        usec = 0
    elseif usec < 0 then
        usec = 0
    end
    if whole == 0 and usec < 1000 then
        usec = 1000
    end
    return whole, usec
end

---@param fd integer
---@param timeout_sec number
---@return boolean
---@return string?
local function apply_timeout(fd, timeout_sec)
    local sec, usec = split_sec_usec(timeout_sec)
    local ok_s, err_s = socket.setsockopt(fd, socket.SOL_SOCKET, socket.SO_SNDTIMEO, sec, usec)
    if not ok_s then
        return false, tostring(err_s)
    end
    local ok_r, err_r = socket.setsockopt(fd, socket.SOL_SOCKET, socket.SO_RCVTIMEO, sec, usec)
    if not ok_r then
        return false, tostring(err_r)
    end
    return true, nil
end

---@class skynet_console.ClientConn
---@field fd integer?
---@field buf string
---@field should_stop (fun(): boolean)?
local ClientConn = {}
ClientConn.__index = ClientConn

function ClientConn:close()
    if self.fd ~= nil then
        unistd.close(self.fd)
        self.fd = nil
    end
end

ClientConn.__close = ClientConn.close

---@param data string
---@return boolean
---@return string?
function ClientConn:send_all(data)
    local sent = 0
    while sent < #data do
        if self.should_stop and self.should_stop() then
            return false, "interrupted"
        end
        local n, err, code = socket.send(self.fd, data:sub(sent + 1))
        if not n then
            if code == errno.EINTR then
                if self.should_stop and self.should_stop() then
                    return false, "interrupted"
                end
            else
                return false, tostring(err)
            end
        elseif n == 0 then
            return false, "connection closed during send"
        else
            sent = sent + n
        end
    end
    return true, nil
end

---@return string? line
---@return string? err
function ClientConn:read_line()
    local nl = self.buf:find("\n", 1, true)
    if nl then
        local line = self.buf:sub(1, nl - 1):gsub("\r$", "")
        self.buf = self.buf:sub(nl + 1)
        return line, nil
    end

    local chunks = #self.buf > 0 and { self.buf } or {}
    self.buf = ""
    while true do
        if self.should_stop and self.should_stop() then
            self.buf = table.concat(chunks)
            return nil, "interrupted"
        end
        local chunk, err, code = socket.recv(self.fd, 4096)
        if not chunk then
            if code == errno.EINTR then
                if self.should_stop and self.should_stop() then
                    self.buf = table.concat(chunks)
                    return nil, "interrupted"
                end
            else
                self.buf = table.concat(chunks)
                return nil, tostring(err)
            end
        elseif chunk == "" then
            if #chunks > 0 then
                local rest = table.concat(chunks):gsub("\r$", "")
                return rest, nil
            end
            return nil, "eof"
        else
            local chunk_nl = chunk:find("\n", 1, true)
            if chunk_nl then
                chunks[#chunks + 1] = chunk:sub(1, chunk_nl - 1)
                self.buf = chunk:sub(chunk_nl + 1)
                local line = table.concat(chunks):gsub("\r$", "")
                return line, nil
            end
            chunks[#chunks + 1] = chunk
        end
    end
end

---@param cmdline string
---@return boolean ok
---@return string[] lines
---@return string? err
function ClientConn:exec(cmdline)
    if type(cmdline) ~= "string" or cmdline:find("[\r\n]") or not cmdline:match("%S") then
        return false, {}, "无效命令（不能为空或包含换行符）"
    end
    local ok_send, send_err = self:send_all(cmdline .. "\n")
    if not ok_send then
        return false, {}, "发送命令失败: " .. tostring(send_err)
    end
    local lines = {}
    while true do
        local line, read_err = self:read_line()
        if not line then
            return false, lines, "连接已断开或超时: " .. tostring(read_err)
        end
        local kind = Protocol.classify_line(line)
        if kind == "ok" then
            return true, lines, nil
        end
        if kind == "error" then
            return false, lines, nil
        end
        lines[#lines + 1] = line
    end
end

---@param port integer
---@param timeout_sec number
---@return skynet_console.ClientConn?
---@return string?
local function connect_console(port, timeout_sec)
    local fd, err = socket.socket(socket.AF_INET, socket.SOCK_STREAM, 0)
    if not fd then
        return nil, "创建 socket 失败: " .. tostring(err)
    end
    local conn = setmetatable({
        fd = fd,
        buf = "",
        should_stop = nil,
    }, ClientConn)

    local ok_t, err_t = apply_timeout(fd, timeout_sec)
    if not ok_t then
        conn:close()
        return nil, "设置 socket 超时失败: " .. tostring(err_t)
    end
    local ok_c, err_c = socket.connect(fd, {
        family = socket.AF_INET,
        addr = HOST,
        port = port,
    })
    if not ok_c then
        conn:close()
        return nil, string.format("连接 %s:%d 失败: %s", HOST, port, tostring(err_c))
    end
    local banner, banner_err = conn:read_line()
    if not banner then
        conn:close()
        return nil, "读取控制台欢迎信息失败: " .. tostring(banner_err)
    end
    return conn, nil
end

---@param sec number
local function sleep_sec(sec)
    local whole = math.floor(sec)
    local nsec = math.floor((sec - whole) * 1e9 + 0.5)
    if nsec >= 1000000000 then
        whole = whole + 1
        nsec = 0
    elseif nsec < 0 then
        nsec = 0
    end
    ptime.nanosleep({ tv_sec = whole, tv_nsec = nsec })
end

---@param lines string[]
---@param stream file*
local function print_lines(lines, stream)
    if #lines > 0 then
        stream:write(table.concat(lines, "\n") .. "\n")
        stream:flush()
    end
end

local parsed = Protocol.parse_args(arg, {
    SKYNET_DEBUG_CONSOLE_PORT = os.getenv("SKYNET_DEBUG_CONSOLE_PORT"),
})

if not parsed.ok then
    io.stderr:write("skynet-console: " .. tostring(parsed.err) .. "\n")
    os.exit(2)
end

if parsed.help then
    io.stdout:write(USAGE .. "\n")
    os.exit(0)
end

local conn, conn_err = connect_console(parsed.port, parsed.timeout_sec)
if not conn then
    io.stderr:write("skynet-console: " .. tostring(conn_err) .. "\n")
    os.exit(1)
end
local _conn_guard <close> = conn
local _ = _conn_guard

if parsed.command ~= nil and parsed.watch_sec == nil then
    local ok, lines, exec_err = conn:exec(parsed.command)
    if ok then
        print_lines(lines, io.stdout)
        os.exit(0, true)
    end
    print_lines(lines, io.stderr)
    if exec_err then
        io.stderr:write("skynet-console: " .. exec_err .. "\n")
    end
    os.exit(1, true)
end

if parsed.command ~= nil and parsed.watch_sec ~= nil then
    local interrupted = false
    signal.signal(signal.SIGINT, function()
        interrupted = true
    end)
    conn.should_stop = function()
        return interrupted
    end
    local is_tty = unistd.isatty(1) == 1
    while not interrupted do
        local ok, lines, exec_err = conn:exec(parsed.command)
        if interrupted then
            break
        end
        if is_tty then
            io.stdout:write("\027[2J\027[H")
        end
        io.stdout:write(
            string.format(
                "[%s] %s:%d | every %.2fs | %s\n",
                tostring(os.date("%H:%M:%S")),
                HOST,
                parsed.port,
                parsed.watch_sec,
                parsed.command
            )
        )
        io.stdout:flush()
        if not ok then
            print_lines(lines, io.stderr)
            if exec_err then
                io.stderr:write("skynet-console: " .. exec_err .. "\n")
            end
            os.exit(1, true)
        end
        print_lines(lines, io.stdout)
        if not is_tty then
            io.stdout:write("\n")
            io.stdout:flush()
        end
        sleep_sec(parsed.watch_sec)
    end
    os.exit(0, true)
end

-- REPL 模式
local is_tty = unistd.isatty(0) == 1 and unistd.isatty(1) == 1
if is_tty then
    io.stdout:write(string.format("Connected to %s:%d (type 'help' or 'quit')\n", HOST, parsed.port))
    io.stdout:flush()
end
local had_error = false
while true do
    if is_tty then
        io.stdout:write(string.format("skynet(%d)> ", parsed.port))
        io.stdout:flush()
    end
    local line = io.stdin:read("l")
    if not line then
        if is_tty then
            io.stdout:write("\n")
        end
        break
    end
    local trimmed = line:match("^%s*(.-)%s*$")
    if trimmed == "" then
        -- ignore blank line
    elseif trimmed == "quit" or trimmed == "exit" then
        break
    else
        local ok, lines, exec_err = conn:exec(trimmed)
        print_lines(lines, ok and io.stdout or io.stderr)
        if not ok then
            had_error = true
            if exec_err then
                io.stderr:write("skynet-console: " .. exec_err .. "\n")
                os.exit(1, true)
            end
        end
    end
end
os.exit((not is_tty and had_error) and 1 or 0, true)
