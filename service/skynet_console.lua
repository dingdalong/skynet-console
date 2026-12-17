local skynet = require("skynet")
local socket = require("skynet.socket")
local memory = require("skynet.memory")
local httpd = require("http.httpd")
local sockethelper = require("http.sockethelper")
local Commands = require("skynet_console.commands")
local Protocol = require("skynet_console.protocol")

local raw_args = table.pack(...)
local bind_host = nil
local port = nil
local registry_service = nil

for i = 1, raw_args.n do
    local item = tostring(raw_args[i])
    local reg = item:match("^registry=(.+)$")
    if reg then
        assert(registry_service == nil, "skynet_console 重复指定 registry 参数: " .. item)
        registry_service = reg
    elseif item:match("^%d+$") then
        assert(port == nil, "skynet_console 重复指定端口参数: " .. item)
        port = math.tointeger(item)
    else
        assert(bind_host == nil, "skynet_console 未知多余参数: " .. item)
        bind_host = item
    end
end
bind_host = bind_host or "127.0.0.1"

assert(bind_host == "127.0.0.1", "skynet_console 仅允许绑定 127.0.0.1，拒绝: " .. tostring(bind_host))
assert(port ~= nil and port >= 1 and port <= 65535, "skynet_console 缺少有效监听端口")

local MAX_HTTP_BODY_BYTES = 8192

---@param addr integer|string
---@param proto string
---@param timeout_ticks integer
---@param ... any
---@return boolean ok
---@return any result
local function request_one(addr, proto, timeout_ticks, ...)
    local target = addr
    if type(target) == "string" then
        if target:sub(1, 1) == ":" and target:sub(2):match("^%x+$") then
            target = tonumber(target:sub(2), 16)
        else
            target = skynet.localname(target)
        end
        if not target then
            return false, "no response"
        end
    end
    local req = skynet.request()
    req:add(table.pack(target, proto, ...))
    for _, resp in req:select(timeout_ticks) do
        if type(resp) == "table" then
            return true, resp
        end
        return false, "error"
    end
    return false, "no response"
end

---@return number? rss_bytes
---@return number? vmsize_bytes
local function read_proc_memory()
    local file = io.open("/proc/self/status", "rb")
    if not file then
        return nil, nil
    end
    local ok, content = pcall(file.read, file, "a")
    file:close()
    if not ok or type(content) ~= "string" then
        return nil, nil
    end
    local rss_kb = tonumber(content:match("VmRSS:%s*(%d+)%s*kB") or "")
    local vm_kb = tonumber(content:match("VmSize:%s*(%d+)%s*kB") or "")
    return rss_kb and rss_kb * 1024 or nil, vm_kb and vm_kb * 1024 or nil
end

---@type skynet_console.Adapter
local adapter = {
    launcher = function(timeout_ticks, cmd, ...)
        local ok, resp = request_one(".launcher", "lua", timeout_ticks + 200, cmd, ...)
        if not ok then
            return false, resp
        end
        return true, resp[1]
    end,
    call_debug = function(addr, timeout_ticks, cmd, ...)
        return request_one(addr, "debug", timeout_ticks, cmd, ...)
    end,
    call_debug_many = function(addrs, timeout_ticks, cmd, ...)
        local results = {}
        if #addrs == 0 then
            return results
        end
        local self_addr = skynet.self()
        local req = skynet.request()
        local token_to_addr = {}
        local pending = 0
        for i = 1, #addrs do
            local addr = addrs[i]
            if addr == self_addr and cmd == "STAT" then
                -- 本服务直接内联读取自身指标，避免扇出回包瞬间把自己误判为高 mqlen/tasks 嫌疑服务。
                results[addr] = {
                    ok = true,
                    res = {
                        {
                            task = skynet.task(),
                            mqlen = skynet.stat("mqlen"),
                            cpu = skynet.stat("cpu"),
                            message = skynet.stat("message"),
                        },
                    },
                }
            elseif addr == self_addr and cmd == "MEM" then
                results[addr] = { ok = true, res = { collectgarbage("count") } }
            else
                local token = table.pack(addr, "debug", cmd, ...)
                token_to_addr[token] = addr
                req:add(token)
                pending = pending + 1
            end
        end
        if pending > 0 then
            for token, resp in req:select(timeout_ticks) do
                local addr = token_to_addr[token]
                if addr ~= nil then
                    if type(resp) == "table" then
                        results[addr] = { ok = true, res = resp }
                    else
                        results[addr] = { ok = false, err = "error" }
                    end
                end
            end
        end
        for i = 1, #addrs do
            local addr = addrs[i]
            if results[addr] == nil then
                results[addr] = { ok = false, err = "no response" }
            end
        end
        return results
    end,
    call_lua = function(addr, timeout_ticks, ...)
        return request_one(addr, "lua", timeout_ticks, ...)
    end,
    localname = function(name)
        return skynet.localname(name)
    end,
    harbor = function()
        return skynet.harbor(skynet.self())
    end,
    now_sec = function()
        if type(skynet.hpc) == "function" then
            return skynet.hpc() / 1e9
        end
        return skynet.now() / 100
    end,
    sleep_sec = function(sec)
        local ticks = math.max(1, math.floor(sec * 100 + 0.5))
        skynet.sleep(ticks)
    end,
    netstat = function()
        return socket.netstat()
    end,
    cmem = function()
        local rss_bytes, vmsize_bytes = read_proc_memory()
        local ok_info, info = pcall(memory.info)
        local ok_total, total = pcall(memory.total)
        local ok_block, block = pcall(memory.block)
        return {
            total = ok_total and tonumber(total) or 0,
            block = ok_block and tonumber(block) or 0,
            info = ok_info and type(info) == "table" and info or {},
            rss_bytes = rss_bytes,
            vmsize_bytes = vmsize_bytes,
        }
    end,
    dumpheap = function()
        memory.dumpheap()
    end,
    profactive = function(flag)
        if flag ~= nil then
            memory.profactive(flag)
        end
        return memory.profactive() == true
    end,
    list_registry_names = function(timeout_ticks)
        if not registry_service then
            return {}
        end
        local ok, resp = request_one(registry_service, "lua", timeout_ticks, "list_services")
        if not ok or type(resp) ~= "table" then
            return {}
        end
        if type(resp[1]) == "table" then
            return resp[1]
        end
        if type(resp[2]) == "table" then
            return resp[2]
        end
        return {}
    end,
    read_file = function(path)
        local f, err = io.open(path, "rb")
        if not f then
            return nil, err
        end
        local content, read_err = f:read("a")
        f:close()
        return content, read_err
    end,
    utc_timestamp = function()
        return tostring(os.date("!%Y-%m-%dT%H:%M:%SZ"))
    end,
}

local handlers = Commands.create(adapter)

---@param id integer
---@param text string
local function write_line(id, text)
    socket.write(id, text .. "\n")
end

---@param id integer
---@param cmdline string
local function run_cmdline(id, cmdline)
    local ok, output = Commands.execute(handlers, cmdline)
    if output ~= "" then
        write_line(id, output)
    end
    write_line(id, ok and Protocol.CMD_OK or Protocol.CMD_ERROR)
end

local SOCKET_GUARD_MT = {
    __close = function(guard)
        if guard.id ~= nil then
            socket.close(guard.id)
            guard.id = nil
        end
    end,
}

---@param id integer
---@param addr string
local function console_main_loop(id, addr)
    local _guard <close> = setmetatable({ id = id }, SOCKET_GUARD_MT)
    local _ = _guard
    write_line(id, "Welcome to skynet console")
    skynet.error(addr, "connected")

    local ok, err = xpcall(function()
        while true do
            local raw_line = socket.readline(id, "\n")
            if not raw_line then
                break
            end
            if raw_line:sub(1, 4) == "GET " then
                local code, url = httpd.read_request(sockethelper.readfunc(id, raw_line .. "\n"), MAX_HTTP_BODY_BYTES)
                if code == 200 and type(url) == "string" then
                    local cmdline = url:sub(2):gsub("/", " ")
                    run_cmdline(id, cmdline)
                else
                    write_line(id, "Invalid HTTP GET request")
                    write_line(id, Protocol.CMD_ERROR)
                end
                break
            elseif raw_line:sub(1, 5) == "POST " then
                local code, _, _, _, body =
                    httpd.read_request(sockethelper.readfunc(id, raw_line .. "\n"), MAX_HTTP_BODY_BYTES)
                if code == 200 and type(body) == "string" then
                    run_cmdline(id, body)
                else
                    write_line(id, "Invalid HTTP POST request")
                    write_line(id, Protocol.CMD_ERROR)
                end
                break
            end

            local line = raw_line:gsub("\r$", "")
            if line:match("%S") then
                run_cmdline(id, line)
            end
        end
    end, debug.traceback)

    if not ok then
        skynet.error("skynet_console error", id, err)
    end
    skynet.error(addr, "disconnect")
end

skynet.start(function()
    local listen_id = socket.listen(bind_host, port)
    skynet.error(
        string.format(
            "Start skynet_console at %s:%d%s",
            bind_host,
            port,
            registry_service and (" registry=" .. registry_service) or ""
        )
    )
    socket.start(listen_id, function(id, addr)
        socket.start(id)
        skynet.fork(console_main_loop, id, addr)
    end)
end)
