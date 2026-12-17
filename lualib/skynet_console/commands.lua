local Format = require("skynet_console.format")
local Protocol = require("skynet_console.protocol")
local Sampler = require("skynet_console.sampler")

local Commands = {}

local DEFAULT_TIMEOUT_TICKS = 300 -- 3s
local DEFAULT_PROBE_TIMEOUT_TICKS = 150 -- 1.5s（全服务并行探测默认超时，与节点 metrics 采集一致）
local NAMES_TIMEOUT_TICKS = 50 -- 0.5s（注册名解析按尽力而为短超时，避免拖慢 list/netstat/cmem）
local DEFAULT_CALL_TIMEOUT_TICKS = 1000 -- 10s
local DEFAULT_TOP_INTERVAL_SEC = 1.0
local MIN_TOP_INTERVAL_SEC = 0.05
local MAX_TOP_INTERVAL_SEC = 30.0

local HELP_ENTRIES = {
    { "help", "显示全部命令与用法" },
    { "list", "列出全部服务（地址、注册名、启动命令行）" },
    { "top [cpu|msg|mqlen|mem] [秒]", "两次 STAT 采样计算 CPU%（单服务上限 100%）、MSG/s、mqlen、协程数与 Lua 内存" },
    { "stat [超时秒]", "查询全部服务累计 CPU、消息数、mqlen 与协程数" },
    { "mem [超时秒]", "按 Lua 内存降序展示全部服务内存占用" },
    { "gc [超时秒]", "向全部 Lua 服务触发一次完整 GC 并返回内存占用" },
    { "task <addr>", "查看指定服务当前挂起协程栈（带超时）" },
    { "info <addr> [args...]", "调用指定服务 skynet.info_func（带超时）" },
    { "ping <addr>", "探测指定服务响应延迟（带超时）" },
    { "netstat", "查看当前进程所有网络连接与缓冲统计" },
    { "cmem", "查看 C 内存分配统计（无 jemalloc 时回退展示 Linux VmRSS/VmSize）" },
    { "call <addr> <lua参数...>", "调用指定服务 lua 协议命令（带超时）" },
    { "inject <addr> <file> [args...]", "向指定服务注入并执行 Lua 脚本文件（带超时）" },
    { "dumpheap", "触发 jemalloc heap profile 转储" },
    { "profactive [on|off]", "查询或切换 jemalloc heap profiling" },
    { "diagnose [秒]", "输出完整工单诊断报告（top、异常服务协程栈、内存、网络摘要）" },
}

---@class skynet_console.Adapter
---@field launcher fun(timeout_ticks: integer, cmd: string, ...: any): boolean, any
---@field call_debug fun(addr: integer, timeout_ticks: integer, cmd: string, ...: any): boolean, any
---@field call_debug_many (fun(addrs: integer[], timeout_ticks: integer, cmd: string, ...: any): table<integer, { ok: boolean, res: any?, err: string? }>)?
---@field call_lua fun(addr: integer, timeout_ticks: integer, ...: any): boolean, any
---@field localname fun(name: string): integer?
---@field harbor fun(): integer
---@field now_sec fun(): number
---@field sleep_sec fun(sec: number)
---@field netstat fun(): table[]
---@field cmem fun(): { total: number, block: number, info: table<integer, number>, rss_bytes: number?, vmsize_bytes: number? }
---@field dumpheap fun()
---@field profactive fun(flag: boolean?): boolean
---@field list_registry_names fun(timeout_ticks: integer): table<string, string>
---@field read_file fun(path: string): string?, string?
---@field utc_timestamp fun(): string

---@param raw any
---@param default_ticks integer
---@return integer
local function parse_timeout_ticks(raw, default_ticks)
    if raw == nil then
        return default_ticks
    end
    local sec = tonumber(raw)
    assert(sec ~= nil and sec == sec and sec > 0 and sec <= 60, "超时秒数必须为 (0, 60] 的数字")
    return math.max(1, math.floor(sec * 100 + 0.5))
end

---@param raw any
---@return number
local function parse_interval_sec(raw)
    if raw == nil then
        return DEFAULT_TOP_INTERVAL_SEC
    end
    local sec = tonumber(raw)
    assert(
        sec ~= nil and sec == sec and sec >= MIN_TOP_INTERVAL_SEC and sec <= MAX_TOP_INTERVAL_SEC,
        string.format("采样秒数必须为 [%.2f, %.0f] 范围内的数字", MIN_TOP_INTERVAL_SEC, MAX_TOP_INTERVAL_SEC)
    )
    return sec
end

---@param adapter skynet_console.Adapter
---@return table<string, string>
local function fetch_names(adapter)
    local names = {}
    if type(adapter.list_registry_names) ~= "function" then
        return names
    end
    local ok, raw = pcall(adapter.list_registry_names, NAMES_TIMEOUT_TICKS)
    if not ok or type(raw) ~= "table" then
        return names
    end
    for k, v in pairs(raw) do
        if type(v) == "string" and v ~= "" then
            names[Protocol.normalize_addr_hex(k)] = v
        end
    end
    return names
end

---@param adapter skynet_console.Adapter
---@param raw_addr string?
---@param names table<string, string>?
---@return integer handle
---@return string hex
local function resolve_address(adapter, raw_addr, names)
    assert(type(raw_addr) == "string" and raw_addr ~= "", "缺少目标服务地址")
    local prefix = raw_addr:sub(1, 1)
    if prefix == "." then
        local handle = adapter.localname(raw_addr)
        if handle then
            return handle, Protocol.normalize_addr_hex(handle)
        end
        local map = names or fetch_names(adapter)
        for hex, reg_name in pairs(map) do
            if reg_name == raw_addr then
                local num = tonumber(hex:sub(2), 16)
                if num then
                    return num, hex
                end
            end
        end
        error("找不到服务名: " .. raw_addr, 0)
    end
    if prefix == ":" then
        local hex_part = raw_addr:sub(2)
        assert(hex_part:match("^%x+$") ~= nil, "无效的服务地址: " .. raw_addr)
        local num = tonumber(hex_part, 16)
        assert(num ~= nil and num >= 1 and num <= 0xffffffff, "无效的服务地址: " .. raw_addr)
        return num, Protocol.normalize_addr_hex(num)
    end
    assert(raw_addr:match("^%x+$") ~= nil, "无效的服务地址: " .. raw_addr)
    local num = tonumber(raw_addr, 16)
    assert(num ~= nil and num >= 1 and num <= 0xffffff, "无效的服务地址: " .. raw_addr)
    local full = num | (adapter.harbor() << 24)
    return full, Protocol.normalize_addr_hex(full)
end

---@param adapter skynet_console.Adapter
---@param timeout_ticks integer
---@return table<string, string>
local function fetch_launcher_list(adapter, timeout_ticks)
    local ok, list = adapter.launcher(timeout_ticks, "LIST")
    if not ok then
        error("查询 .launcher LIST 失败: " .. tostring(list), 0)
    end
    return type(list) == "table" and list or {}
end

---@param adapter skynet_console.Adapter
---@param timeout_ticks integer
---@return table<string, string>
local function fetch_launcher_list_best_effort(adapter, timeout_ticks)
    local ok, list = adapter.launcher(timeout_ticks, "LIST")
    if ok and type(list) == "table" then
        return list
    end
    return {}
end

---@param services table<string, string>
---@return integer[] handles
---@return table<integer, string> handle_to_hex
local function extract_service_handles(services)
    local handles = {}
    local handle_to_hex = {}
    for addr in pairs(services) do
        local hex = Protocol.normalize_addr_hex(addr)
        local num = tonumber(hex:sub(2), 16)
        if num and not handle_to_hex[num] then
            handles[#handles + 1] = num
            handle_to_hex[num] = hex
        end
    end
    table.sort(handles)
    return handles, handle_to_hex
end

---@param adapter skynet_console.Adapter
---@param services table<string, string>
---@param probe_handles integer[]
---@param timeout_ticks integer
---@param cmd "STAT"|"MEM"
---@return boolean ok
---@return table<string, any>|string result
local function probe_debug_all(adapter, services, probe_handles, timeout_ticks, cmd)
    if type(adapter.call_debug_many) == "function" then
        local out = {}
        for addr in pairs(services) do
            out[Protocol.normalize_addr_hex(addr)] = "TIMEOUT"
        end
        if #probe_handles > 0 then
            local results = adapter.call_debug_many(probe_handles, timeout_ticks, cmd)
            for i = 1, #probe_handles do
                local handle = probe_handles[i]
                local hex = Protocol.normalize_addr_hex(handle)
                local item = results and results[handle]
                if item and item.ok then
                    local payload = type(item.res) == "table" and item.res[1] or item.res
                    out[hex] = payload ~= nil and payload or "ERROR"
                elseif item and item.err == "error" then
                    out[hex] = "ERROR"
                else
                    out[hex] = "TIMEOUT"
                end
            end
        end
        return true, out
    end
    return adapter.launcher(timeout_ticks, cmd, timeout_ticks)
end

---@param adapter skynet_console.Adapter
---@param sort_by "cpu"|"msg"|"mqlen"|"mem"
---@param interval_sec number
---@param shared_names table<string, string>?
---@return skynet_console.TopRow[] rows
---@return skynet_console.TopSummary summary
---@return number actual_dt
---@return table<string, string> services
---@return table<string, string> names
local function sample_top(adapter, sort_by, interval_sec, shared_names)
    local services = fetch_launcher_list(adapter, DEFAULT_PROBE_TIMEOUT_TICKS)
    local all_handles = extract_service_handles(services)

    local t1 = adapter.now_sec()
    local ok1, stat1 = probe_debug_all(adapter, services, all_handles, DEFAULT_PROBE_TIMEOUT_TICKS, "STAT")
    if not ok1 then
        error("首次 STAT 采样失败: " .. tostring(stat1), 0)
    end

    adapter.sleep_sec(interval_sec)

    local t2 = adapter.now_sec()
    local ok2, stat2 = probe_debug_all(adapter, services, all_handles, DEFAULT_PROBE_TIMEOUT_TICKS, "STAT")
    if not ok2 then
        error("二次 STAT 采样失败: " .. tostring(stat2), 0)
    end

    -- 仅向 stat2 正常响应的服务采集 MEM，避免对已过载/卡死服务再等一轮超时并追加无用 debug 消息。
    local ok_handles = {}
    if type(stat2) == "table" then
        for i = 1, #all_handles do
            local handle = all_handles[i]
            local hex = Protocol.normalize_addr_hex(handle)
            if type(stat2[hex]) == "table" then
                ok_handles[#ok_handles + 1] = handle
            end
        end
    end
    local ok_mem, mem = probe_debug_all(adapter, services, ok_handles, DEFAULT_PROBE_TIMEOUT_TICKS, "MEM")
    local names = shared_names or fetch_names(adapter)
    local dt = t2 - t1
    if dt <= 0 then
        dt = interval_sec
    end

    local rows, summary = Sampler.compute_top({
        services = services,
        names = names,
        stat1 = type(stat1) == "table" and stat1 or {},
        stat2 = type(stat2) == "table" and stat2 or {},
        mem = ok_mem and type(mem) == "table" and mem or {},
        dt = dt,
        sort_by = sort_by,
    })
    return rows, summary, dt, services, names
end

---@param adapter skynet_console.Adapter
---@param shared_names table<string, string>?
---@param shared_services table<string, string>?
---@return string
local function format_cmem(adapter, shared_names, shared_services)
    local info = adapter.cmem()
    local names = shared_names or fetch_names(adapter)
    local services = shared_services or fetch_launcher_list_best_effort(adapter, DEFAULT_TIMEOUT_TICKS)
    local lines = {}

    local total = tonumber(info.total) or 0
    local block = tonumber(info.block) or 0
    if total > 0 then
        lines[#lines + 1] = string.format(
            "jemalloc_total=%s (%d B) blocks=%d",
            Format.bytes(total),
            math.floor(total),
            math.floor(block)
        )
    elseif info.rss_bytes ~= nil then
        lines[#lines + 1] = "jemalloc_total=0 B (jemalloc 未启用，按进程 RSS 兜底)"
    else
        lines[#lines + 1] = "jemalloc_total=0 B (jemalloc 未启用，无法读取进程内存)"
    end
    if info.rss_bytes ~= nil then
        local vm_part = info.vmsize_bytes and (" vmsize=" .. Format.bytes(info.vmsize_bytes)) or ""
        lines[#lines + 1] = string.format("process_rss=%s%s", Format.bytes(info.rss_bytes), vm_part)
    end

    local per_svc = {}
    if type(info.info) == "table" then
        for handle, bytes in pairs(info.info) do
            local hex = Protocol.normalize_addr_hex(handle)
            per_svc[#per_svc + 1] = {
                addr = hex,
                name = names[hex] or services[hex] or hex,
                bytes = tonumber(bytes) or 0,
            }
        end
    end
    if #per_svc > 0 then
        table.sort(per_svc, function(a, b)
            if a.bytes ~= b.bytes then
                return a.bytes > b.bytes
            end
            return a.addr < b.addr
        end)
        local rows = {}
        local limit = #per_svc < 20 and #per_svc or 20
        for i = 1, limit do
            local item = per_svc[i]
            rows[i] = { item.addr, item.name, Format.bytes(item.bytes), tostring(math.floor(item.bytes)) }
        end
        lines[#lines + 1] = Format.table(
            { "ADDR", "NAME", "CMEM", "BYTES" },
            rows,
            { "left", "left", "right", "right" }
        )
        if #per_svc > limit then
            lines[#lines + 1] = string.format("... (%d more services omitted)", #per_svc - limit)
        end
    end

    return table.concat(lines, "\n")
end

---@param adapter skynet_console.Adapter
---@param max_rows integer?
---@param shared_names table<string, string>?
---@param shared_services table<string, string>?
---@return string
local function format_netstat(adapter, max_rows, shared_names, shared_services)
    local stat = adapter.netstat() or {}
    local names = shared_names or fetch_names(adapter)
    local services = shared_services or fetch_launcher_list_best_effort(adapter, DEFAULT_TIMEOUT_TICKS)
    local total_read = 0
    local total_write = 0
    local total_wbuf = 0
    local by_type = {}
    local entries = {}

    for i = 1, #stat do
        local item = stat[i]
        local hex = Protocol.normalize_addr_hex(item.address or 0)
        local read_b = tonumber(item.read) or 0
        local write_b = tonumber(item.write) or 0
        local wbuf_b = tonumber(item.wbuffer) or 0
        local stype = tostring(item.type or "UNKNOWN")
        total_read = total_read + read_b
        total_write = total_write + write_b
        total_wbuf = total_wbuf + wbuf_b
        by_type[stype] = (by_type[stype] or 0) + 1
        entries[#entries + 1] = {
            id = item.id or 0,
            addr = hex,
            name = names[hex] or services[hex] or hex,
            stype = stype,
            read_b = read_b,
            write_b = write_b,
            wbuf_b = wbuf_b,
            endpoint = tostring(item.peer or item.sock or item.listening or "-"),
        }
    end

    table.sort(entries, function(a, b)
        if a.wbuf_b ~= b.wbuf_b then
            return a.wbuf_b > b.wbuf_b
        end
        return a.id < b.id
    end)

    local type_keys = {}
    for k in pairs(by_type) do
        type_keys[#type_keys + 1] = k
    end
    table.sort(type_keys)
    local type_parts = {}
    for i = 1, #type_keys do
        type_parts[i] = string.format("%s=%d", type_keys[i], by_type[type_keys[i]])
    end

    local summary = string.format(
        "sockets=%d (%s) | read=%s write=%s wbuffer=%s",
        #entries,
        #type_parts > 0 and table.concat(type_parts, " ") or "none",
        Format.bytes(total_read),
        Format.bytes(total_write),
        Format.bytes(total_wbuf)
    )
    if #entries == 0 then
        return summary
    end

    local limit = max_rows and math.min(#entries, max_rows) or #entries
    local rows = {}
    for i = 1, limit do
        local e = entries[i]
        rows[i] = {
            tostring(e.id),
            e.addr,
            e.name,
            e.stype,
            Format.bytes(e.read_b),
            Format.bytes(e.write_b),
            Format.bytes(e.wbuf_b),
            e.endpoint,
        }
    end
    local tbl = Format.table(
        { "ID", "ADDR", "NAME", "TYPE", "READ", "WRITE", "WBUF", "ENDPOINT" },
        rows,
        { "right", "left", "left", "left", "right", "right", "right", "left" }
    )
    if #entries > limit then
        return summary .. "\n" .. tbl .. string.format("\n... (%d more sockets omitted)", #entries - limit)
    end
    return summary .. "\n" .. tbl
end

---@param adapter skynet_console.Adapter
---@param cmd "MEM"|"GC"
---@param timeout_raw string?
---@return string
local function run_mem_command(adapter, cmd, timeout_raw)
    local default_ticks = cmd == "GC" and DEFAULT_TIMEOUT_TICKS or DEFAULT_PROBE_TIMEOUT_TICKS
    local timeout_ticks = parse_timeout_ticks(timeout_raw, default_ticks)
    local services = fetch_launcher_list(adapter, timeout_ticks)
    local names = fetch_names(adapter)
    local ok, raw_mem
    if cmd == "MEM" then
        local all_handles = extract_service_handles(services)
        ok, raw_mem = probe_debug_all(adapter, services, all_handles, timeout_ticks, "MEM")
    else
        ok, raw_mem = adapter.launcher(timeout_ticks, cmd, timeout_ticks)
    end
    if not ok then
        error(cmd .. " 执行失败: " .. tostring(raw_mem), 0)
    end
    local items = {}
    local total_kb = 0
    for addr, raw in pairs(type(raw_mem) == "table" and raw_mem or {}) do
        local entry = Sampler.parse_mem_entry(raw)
        local cmdline = services[addr] or entry.cmd or ""
        if entry.status == "ok" and entry.kb then
            total_kb = total_kb + entry.kb
        end
        items[#items + 1] = {
            addr = addr,
            name = names[addr] or (cmdline ~= "" and cmdline or addr),
            kb = entry.kb,
            status = entry.status,
        }
    end
    table.sort(items, function(a, b)
        local a_bad = a.status ~= "ok"
        local b_bad = b.status ~= "ok"
        if a_bad ~= b_bad then
            return a_bad
        end
        local ka, kb = a.kb or -1, b.kb or -1
        if ka ~= kb then
            return ka > kb
        end
        return a.addr < b.addr
    end)

    local rows = {}
    for i = 1, #items do
        local it = items[i]
        rows[i] = {
            it.addr,
            it.name,
            it.kb ~= nil and Format.kb(it.kb) or "-",
            it.status,
        }
    end
    local header = string.format("services=%d total_lua_mem=%s", #items, Format.kb(total_kb))
    return header
        .. "\n"
        .. Format.table({ "ADDR", "NAME", "LUA_MEM", "STATUS" }, rows, { "left", "left", "right", "left" })
end

---@param adapter skynet_console.Adapter
---@return table<string, fun(args: string[], raw_cmdline: string): string>
function Commands.create(adapter)
    local handlers = {}

    function handlers.help()
        return Format.table({ "COMMAND", "DESCRIPTION" }, HELP_ENTRIES, { "left", "left" })
    end

    function handlers.list()
        local services = fetch_launcher_list(adapter, DEFAULT_PROBE_TIMEOUT_TICKS)
        local names = fetch_names(adapter)
        local addrs = {}
        for addr in pairs(services) do
            addrs[#addrs + 1] = addr
        end
        table.sort(addrs)
        local rows = {}
        for i = 1, #addrs do
            local addr = addrs[i]
            rows[i] = { addr, names[addr] or "-", services[addr] or "" }
        end
        return Format.table({ "ADDR", "NAME", "CMD" }, rows, { "left", "left", "left" })
    end

    function handlers.top(args)
        local sort_by = "cpu"
        local interval_raw = nil
        if args[1] ~= nil then
            if Sampler.is_valid_sort_key(args[1]) then
                sort_by = args[1]
                interval_raw = args[2]
            elseif tonumber(args[1]) ~= nil and args[2] == nil then
                interval_raw = args[1]
            else
                error("无效排序字段（仅支持 cpu|msg|mqlen|mem）: " .. tostring(args[1]), 0)
            end
        end
        local interval_sec = parse_interval_sec(interval_raw)
        local rows, summary, actual_dt = sample_top(adapter, sort_by, interval_sec)
        return Sampler.render_top(rows, summary, sort_by, actual_dt)
    end

    function handlers.stat(args)
        local timeout_ticks = parse_timeout_ticks(args[1], DEFAULT_PROBE_TIMEOUT_TICKS)
        local services = fetch_launcher_list(adapter, timeout_ticks)
        local names = fetch_names(adapter)
        local all_handles = extract_service_handles(services)
        local ok, raw_stat = probe_debug_all(adapter, services, all_handles, timeout_ticks, "STAT")
        if not ok then
            error("STAT 执行失败: " .. tostring(raw_stat), 0)
        end
        local addrs = {}
        for addr in pairs(type(raw_stat) == "table" and raw_stat or {}) do
            addrs[#addrs + 1] = addr
        end
        table.sort(addrs)
        local rows = {}
        for i = 1, #addrs do
            local addr = addrs[i]
            local entry = Sampler.normalize_stat_entry(raw_stat[addr])
            local name = names[addr] or services[addr] or addr
            rows[i] = {
                addr,
                name,
                entry.status == "ok" and Format.number(entry.cpu, 3) or "-",
                entry.status == "ok" and Format.number(entry.message, 0) or "-",
                entry.status == "ok" and tostring(entry.mqlen) or "-",
                entry.status == "ok" and tostring(entry.task) or "-",
                entry.status,
            }
        end
        return Format.table(
            { "ADDR", "NAME", "CPU(s)", "MSG", "MQLEN", "TASK", "STATUS" },
            rows,
            { "left", "left", "right", "right", "right", "right", "left" }
        )
    end

    function handlers.mem(args)
        return run_mem_command(adapter, "MEM", args[1])
    end

    function handlers.gc(args)
        return run_mem_command(adapter, "GC", args[1])
    end

    function handlers.task(args)
        local handle, hex = resolve_address(adapter, args[1], nil)
        local label = (type(args[1]) == "string" and args[1]:sub(1, 1) == ".") and args[1] or hex
        local ok, res = adapter.call_debug(handle, DEFAULT_TIMEOUT_TICKS, "TASK")
        if not ok then
            return string.format("%s (%s): %s", hex, label, tostring(res))
        end
        local tasks = type(res) == "table" and res[1] or res
        if type(tasks) ~= "table" then
            return tostring(tasks)
        end
        local keys = {}
        for k in pairs(tasks) do
            keys[#keys + 1] = k
        end
        table.sort(keys, function(a, b)
            return tostring(a) < tostring(b)
        end)
        if #keys == 0 then
            return string.format("%s (%s): (no pending tasks)", hex, label)
        end
        local lines = { string.format("%s (%s): %d task(s)", hex, label, #keys) }
        for i = 1, #keys do
            local k = keys[i]
            lines[#lines + 1] = string.format("[%s]\n%s", tostring(k), tostring(tasks[k]))
        end
        return table.concat(lines, "\n")
    end

    function handlers.info(args)
        local handle, hex = resolve_address(adapter, args[1], nil)
        local label = (type(args[1]) == "string" and args[1]:sub(1, 1) == ".") and args[1] or hex
        local ok, res = adapter.call_debug(handle, DEFAULT_TIMEOUT_TICKS, "INFO", table.unpack(args, 2))
        if not ok then
            return string.format("%s (%s): %s", hex, label, tostring(res))
        end
        local payload = type(res) == "table" and res[1] or res
        if payload == nil then
            return "(nil)"
        end
        if type(payload) == "string" then
            return payload
        end
        return Format.value(payload)
    end

    function handlers.ping(args)
        local handle, hex = resolve_address(adapter, args[1], nil)
        local label = (type(args[1]) == "string" and args[1]:sub(1, 1) == ".") and args[1] or hex
        local t1 = adapter.now_sec()
        local ok, res = adapter.call_debug(handle, DEFAULT_TIMEOUT_TICKS, "PING")
        local dt = adapter.now_sec() - t1
        if dt < 0 then
            dt = 0
        end
        if not ok then
            return string.format("%s (%s): %s", hex, label, tostring(res))
        end
        return string.format("pong %s (%s) %s", hex, label, Format.duration_ms(dt))
    end

    function handlers.netstat()
        return format_netstat(adapter, nil, nil, nil)
    end

    function handlers.cmem()
        return format_cmem(adapter, nil, nil)
    end

    function handlers.call(args, raw_cmdline)
        local handle = resolve_address(adapter, args[1], nil)
        local expr = assert(raw_cmdline:match("^%s*%S+%s+%S+%s+(.+)$"), "call 需要参数: call <addr> <lua参数...>")
        local chunk, load_err = load("return " .. expr, "skynet_console", "t", {})
        assert(chunk ~= nil, "无效的 Lua 参数表达式: " .. tostring(load_err))
        local packed = table.pack(pcall(chunk))
        if not packed[1] then
            error("参数求值失败: " .. tostring(packed[2]), 0)
        end
        local ok, rets = adapter.call_lua(handle, DEFAULT_CALL_TIMEOUT_TICKS, table.unpack(packed, 2, packed.n))
        if not ok then
            error("call 失败: " .. tostring(rets), 0)
        end
        if type(rets) ~= "table" then
            return tostring(rets)
        end
        local n = rets.n or #rets
        if n == 0 then
            return ""
        end
        local lines = {}
        for i = 1, n do
            local v = rets[i]
            local rendered = type(v) == "string" and v or Format.value(v)
            lines[#lines + 1] = string.format("%d\t%s", i, rendered)
        end
        return table.concat(lines, "\n")
    end

    function handlers.inject(args)
        local handle = resolve_address(adapter, args[1], nil)
        local filename = assert(args[2], "inject 需要脚本路径: inject <addr> <file> [args...]")
        local source, read_err = adapter.read_file(filename)
        if not source then
            error("无法读取脚本文件 " .. filename .. ": " .. tostring(read_err), 0)
        end
        local ok, res = adapter.call_debug(handle, DEFAULT_CALL_TIMEOUT_TICKS, "RUN", source, filename,
            table.unpack(args, 3))
        if not ok then
            error("inject 失败: " .. tostring(res), 0)
        end
        local run_ok = type(res) == "table" and res[1]
        local output = type(res) == "table" and res[2] or res
        if run_ok == false then
            error(tostring(output), 0)
        end
        return tostring(output or "")
    end

    function handlers.dumpheap()
        adapter.dumpheap()
        return "dumpheap triggered"
    end

    function handlers.profactive(args)
        local flag
        if args[1] ~= nil then
            if args[1] == "on" or args[1] == "true" then
                flag = true
            elseif args[1] == "off" or args[1] == "false" then
                flag = false
            else
                error("profactive 仅支持 on|off: " .. tostring(args[1]), 0)
            end
        end
        local active = adapter.profactive(flag)
        return "heap profiling is " .. (active and "active" or "deactive")
    end

    function handlers.diagnose(args)
        local interval_sec = parse_interval_sec(args[1])
        local rows, summary, actual_dt, services, names = sample_top(adapter, "cpu", interval_sec, nil)
        local top_text = Sampler.render_top(rows, summary, "cpu", actual_dt)
        local backlog_threshold = Sampler.DEFAULT_BACKLOG_THRESHOLD
        local cpu_threshold = Sampler.DEFAULT_CPU_THRESHOLD
        local suspects = Sampler.select_suspects(rows, {
            backlog_threshold = backlog_threshold,
            cpu_threshold = cpu_threshold,
            max_suspects = 5,
        })

        local probe_addrs = {}
        local suspect_handles = {}
        for i = 1, #suspects do
            local s = suspects[i]
            if s.status == "ok" then
                local handle = tonumber(s.addr:sub(2), 16)
                if handle then
                    probe_addrs[#probe_addrs + 1] = handle
                    suspect_handles[i] = handle
                end
            end
        end

        local batch_results = nil
        if #probe_addrs > 0 and type(adapter.call_debug_many) == "function" then
            batch_results = adapter.call_debug_many(probe_addrs, DEFAULT_TIMEOUT_TICKS, "TASK")
        end

        ---@type skynet_console.DiagnoseTaskDump[]
        local dumps = {}
        for i = 1, #suspects do
            local s = suspects[i]
            local reasons = {}
            if s.status ~= "ok" then
                reasons[#reasons + 1] = s.status
            end
            if s.mqlen and s.mqlen >= backlog_threshold then
                reasons[#reasons + 1] = "mqlen=" .. tostring(s.mqlen)
            end
            if s.cpu_pct and s.cpu_pct >= cpu_threshold then
                reasons[#reasons + 1] = "cpu=" .. Format.percent(s.cpu_pct)
            end
            local reason = table.concat(reasons, ",")
            if s.status ~= "ok" then
                dumps[#dumps + 1] = {
                    addr = s.addr,
                    name = s.name,
                    reason = reason,
                    status = s.status,
                }
            else
                local handle = suspect_handles[i]
                if handle then
                    local ok, res
                    if batch_results and batch_results[handle] then
                        ok = batch_results[handle].ok
                        res = ok and batch_results[handle].res or batch_results[handle].err
                    else
                        ok, res = adapter.call_debug(handle, DEFAULT_TIMEOUT_TICKS, "TASK")
                    end
                    if ok then
                        local tasks = type(res) == "table" and res[1] or nil
                        dumps[#dumps + 1] = {
                            addr = s.addr,
                            name = s.name,
                            reason = reason,
                            status = "ok",
                            tasks = type(tasks) == "table" and tasks or {},
                        }
                    else
                        dumps[#dumps + 1] = {
                            addr = s.addr,
                            name = s.name,
                            reason = reason,
                            status = res == "no response" and "no response" or "error",
                            err = res ~= "no response" and tostring(res) or nil,
                        }
                    end
                end
            end
        end

        return Sampler.format_diagnose({
            timestamp = adapter.utc_timestamp(),
            top_text = top_text,
            suspects = dumps,
            cmem_text = format_cmem(adapter, names, services),
            netstat_text = format_netstat(adapter, 20, names, services),
        })
    end

    return handlers
end

---@param handlers table<string, fun(args: string[], raw_cmdline: string): string>
---@param raw_cmdline string
---@return boolean ok
---@return string output
function Commands.execute(handlers, raw_cmdline)
    local tokens = Protocol.split_cmdline(raw_cmdline)
    local cmd = tokens[1]
    if not cmd then
        return true, ""
    end
    local fn = handlers[cmd]
    if not fn then
        return false, string.format("Unknown command: %s (type 'help' for command list)", cmd)
    end
    local args = {}
    for i = 2, #tokens do
        args[i - 1] = tokens[i]
    end
    local ok, result = pcall(fn, args, raw_cmdline)
    if not ok then
        return false, tostring(result)
    end
    return true, tostring(result or "")
end

return Commands
