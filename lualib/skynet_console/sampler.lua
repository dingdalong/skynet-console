local Format = require("skynet_console.format")

local Sampler = {}

local VALID_SORT_KEYS = {
    cpu = true,
    msg = true,
    mqlen = true,
    mem = true,
}

---@param sort_by string?
---@return boolean
function Sampler.is_valid_sort_key(sort_by)
    return sort_by ~= nil and VALID_SORT_KEYS[sort_by] == true
end

---@class skynet_console.MemEntry
---@field status "ok"|"no response"|"error"
---@field kb number?
---@field cmd string?

---@param raw any
---@return skynet_console.MemEntry
function Sampler.parse_mem_entry(raw)
    if type(raw) == "number" then
        return { status = "ok", kb = raw, cmd = nil }
    end
    if type(raw) ~= "string" then
        return { status = "no response", kb = nil, cmd = nil }
    end
    local num_str, cmd = raw:match("^([%d%.]+)%s+[Kk][Bb]%s*%((.*)%)$")
    if num_str then
        return { status = "ok", kb = tonumber(num_str), cmd = cmd }
    end
    local num_only = raw:match("^([%d%.]+)%s+[Kk][Bb]$")
    if num_only then
        return { status = "ok", kb = tonumber(num_only), cmd = nil }
    end
    local status_word, err_cmd = raw:match("^(%u+)%s*%((.*)%)$")
    if status_word == "TIMEOUT" then
        return { status = "no response", kb = nil, cmd = err_cmd }
    end
    if status_word == "ERROR" then
        return { status = "error", kb = nil, cmd = err_cmd }
    end
    if raw == "TIMEOUT" then
        return { status = "no response", kb = nil, cmd = nil }
    end
    return { status = "error", kb = nil, cmd = raw }
end

---@class skynet_console.StatEntry
---@field status "ok"|"no response"|"error"
---@field cpu number?
---@field message number?
---@field mqlen integer?
---@field task integer?

---@param raw any
---@return skynet_console.StatEntry
function Sampler.normalize_stat_entry(raw)
    if type(raw) == "table" then
        return {
            status = "ok",
            cpu = tonumber(raw.cpu) or 0,
            message = tonumber(raw.message) or 0,
            mqlen = math.tointeger(raw.mqlen) or tonumber(raw.mqlen) or 0,
            task = math.tointeger(raw.task) or tonumber(raw.task) or 0,
        }
    end
    if raw == "ERROR" then
        return { status = "error" }
    end
    return { status = "no response" }
end

---@class skynet_console.TopRow
---@field addr string
---@field name string
---@field cmd string
---@field status "ok"|"no response"|"error"
---@field cpu_pct number?
---@field msg_rate number?
---@field mqlen integer?
---@field task integer?
---@field mem_kb number?

---@class skynet_console.TopSummary
---@field total integer
---@field ok integer
---@field no_response integer
---@field error integer
---@field total_cpu_pct number
---@field total_msg_rate number
---@field total_mem_kb number
---@field max_mqlen integer

---@class skynet_console.ComputeTopOpts
---@field services table<string, string>?
---@field names table<string, string>?
---@field stat1 table<string, any>
---@field stat2 table<string, any>
---@field mem table<string, any>?
---@field dt number
---@field sort_by "cpu"|"msg"|"mqlen"|"mem"?

---@param opts skynet_console.ComputeTopOpts
---@return skynet_console.TopRow[] rows
---@return skynet_console.TopSummary summary
function Sampler.compute_top(opts)
    local services = opts.services or {}
    local names = opts.names or {}
    local stat1 = opts.stat1 or {}
    local stat2 = opts.stat2 or {}
    local mem = opts.mem or {}
    local dt = opts.dt
    if type(dt) ~= "number" or dt <= 0 then
        dt = 1
    end
    local sort_by = opts.sort_by or "cpu"

    local addr_set = {}
    for addr in pairs(stat2) do
        addr_set[addr] = true
    end

    ---@type skynet_console.TopRow[]
    local rows = {}
    ---@type skynet_console.TopSummary
    local summary = {
        total = 0,
        ok = 0,
        no_response = 0,
        error = 0,
        total_cpu_pct = 0,
        total_msg_rate = 0,
        total_mem_kb = 0,
        max_mqlen = 0,
    }

    for addr in pairs(addr_set) do
        local s1 = stat1[addr] ~= nil and Sampler.normalize_stat_entry(stat1[addr]) or nil
        local s2 = Sampler.normalize_stat_entry(stat2[addr])
        local m = mem[addr] ~= nil and Sampler.parse_mem_entry(mem[addr]) or { status = "no response" }
        local cmd = services[addr] or m.cmd or ""
        local name = names[addr] or (cmd ~= "" and cmd or addr)

        ---@type skynet_console.TopRow
        local row = {
            addr = addr,
            name = name,
            cmd = cmd,
            status = s2.status,
            cpu_pct = nil,
            msg_rate = nil,
            mqlen = nil,
            task = nil,
            mem_kb = m.status == "ok" and m.kb or nil,
        }

        if s2.status == "ok" then
            local cpu_pct = 0
            local msg_rate = 0
            if s1 and s1.status == "ok" then
                local d_cpu = (s2.cpu or 0) - (s1.cpu or 0)
                if d_cpu < 0 then
                    d_cpu = 0
                end
                cpu_pct = math.min(100, (d_cpu / dt) * 100)
                local d_msg = (s2.message or 0) - (s1.message or 0)
                if d_msg < 0 then
                    d_msg = 0
                end
                msg_rate = d_msg / dt
            end
            row.cpu_pct = cpu_pct
            row.msg_rate = msg_rate
            row.mqlen = s2.mqlen or 0
            row.task = s2.task or 0
            summary.ok = summary.ok + 1
            summary.total_cpu_pct = summary.total_cpu_pct + cpu_pct
            summary.total_msg_rate = summary.total_msg_rate + msg_rate
            if row.mqlen > summary.max_mqlen then
                summary.max_mqlen = row.mqlen
            end
        elseif s2.status == "error" then
            summary.error = summary.error + 1
        else
            summary.no_response = summary.no_response + 1
        end

        if row.mem_kb ~= nil then
            summary.total_mem_kb = summary.total_mem_kb + row.mem_kb
        end

        summary.total = summary.total + 1
        rows[#rows + 1] = row
    end

    local function primary_value(row)
        if sort_by == "msg" then
            return row.msg_rate or -1
        end
        if sort_by == "mqlen" then
            return row.mqlen or -1
        end
        if sort_by == "mem" then
            return row.mem_kb or -1
        end
        return row.cpu_pct or -1
    end

    table.sort(rows, function(a, b)
        local a_bad = a.status ~= "ok"
        local b_bad = b.status ~= "ok"
        if a_bad ~= b_bad then
            return a_bad
        end
        local va, vb = primary_value(a), primary_value(b)
        if va ~= vb then
            return va > vb
        end
        local ma, mb = a.mqlen or -1, b.mqlen or -1
        if ma ~= mb then
            return ma > mb
        end
        local ca, cb = a.cpu_pct or -1, b.cpu_pct or -1
        if ca ~= cb then
            return ca > cb
        end
        return a.addr < b.addr
    end)

    return rows, summary
end

---@param rows skynet_console.TopRow[]
---@param summary skynet_console.TopSummary
---@param sort_by string
---@param dt number
---@return string
function Sampler.render_top(rows, summary, sort_by, dt)
    local header = string.format(
        "services=%d ok=%d no_response=%d error=%d | window=%.2fs sort=%s | cpu_sum=%s msg_sum=%s/s mem_sum=%s max_mqlen=%d",
        summary.total,
        summary.ok,
        summary.no_response,
        summary.error,
        dt,
        sort_by,
        Format.percent(summary.total_cpu_pct),
        Format.number(summary.total_msg_rate, 1),
        Format.kb(summary.total_mem_kb),
        summary.max_mqlen
    )

    local table_rows = {}
    for i = 1, #rows do
        local r = rows[i]
        table_rows[i] = {
            r.addr,
            r.name,
            r.status == "ok" and Format.percent(r.cpu_pct) or "-",
            r.status == "ok" and Format.number(r.msg_rate, 1) or "-",
            r.status == "ok" and tostring(r.mqlen) or "-",
            r.status == "ok" and tostring(r.task) or "-",
            r.mem_kb ~= nil and Format.kb(r.mem_kb) or "-",
            r.status,
        }
    end
    local tbl = Format.table(
        { "ADDR", "NAME", "CPU%", "MSG/s", "MQLEN", "TASK", "LUA_MEM", "STATUS" },
        table_rows,
        { "left", "left", "right", "right", "right", "right", "right", "left" }
    )
    return header .. "\n" .. tbl
end

---@class skynet_console.SuspectOpts
---@field backlog_threshold integer?
---@field cpu_threshold number?
---@field max_suspects integer?

Sampler.DEFAULT_BACKLOG_THRESHOLD = 10
Sampler.DEFAULT_CPU_THRESHOLD = 80

---@param rows skynet_console.TopRow[]
---@param opts skynet_console.SuspectOpts?
---@return skynet_console.TopRow[]
function Sampler.select_suspects(rows, opts)
    local backlog_threshold = (opts and opts.backlog_threshold) or Sampler.DEFAULT_BACKLOG_THRESHOLD
    local cpu_threshold = (opts and opts.cpu_threshold) or Sampler.DEFAULT_CPU_THRESHOLD
    local max_suspects = (opts and opts.max_suspects) or 5

    local suspects = {}
    for i = 1, #rows do
        local r = rows[i]
        if
            r.status ~= "ok"
            or (r.mqlen ~= nil and r.mqlen >= backlog_threshold)
            or (r.cpu_pct ~= nil and r.cpu_pct >= cpu_threshold)
        then
            suspects[#suspects + 1] = r
        end
    end

    table.sort(suspects, function(a, b)
        local a_bad = a.status ~= "ok"
        local b_bad = b.status ~= "ok"
        if a_bad ~= b_bad then
            return a_bad
        end
        local ma, mb = a.mqlen or -1, b.mqlen or -1
        if ma ~= mb then
            return ma > mb
        end
        local ca, cb = a.cpu_pct or -1, b.cpu_pct or -1
        if ca ~= cb then
            return ca > cb
        end
        return a.addr < b.addr
    end)

    local limited = {}
    local limit = #suspects < max_suspects and #suspects or max_suspects
    for i = 1, limit do
        limited[i] = suspects[i]
    end
    return limited
end

---@class skynet_console.DiagnoseTaskDump
---@field addr string
---@field name string
---@field reason string
---@field status "ok"|"no response"|"error"
---@field tasks table<string, string>?
---@field err string?

---@class skynet_console.DiagnoseReport
---@field timestamp string
---@field top_text string
---@field suspects skynet_console.DiagnoseTaskDump[]
---@field cmem_text string
---@field netstat_text string

---@param report skynet_console.DiagnoseReport
---@return string
function Sampler.format_diagnose(report)
    local sections = {
        "========== SKYNET DIAGNOSE REPORT (" .. tostring(report.timestamp) .. ") ==========",
        "",
        "== 1. TOP SNAPSHOT ==",
        report.top_text,
        "",
        "== 2. SUSPECT SERVICES (BACKLOG / HIGH CPU / NO RESPONSE) ==",
    }

    if #report.suspects == 0 then
        sections[#sections + 1] = string.format(
            "(none: all services responsive, mqlen<%d, cpu<%d%%)",
            Sampler.DEFAULT_BACKLOG_THRESHOLD,
            Sampler.DEFAULT_CPU_THRESHOLD
        )
    else
        for i = 1, #report.suspects do
            local s = report.suspects[i]
            sections[#sections + 1] = string.format("--- %s (%s) [%s] ---", s.addr, s.name, s.reason)
            if s.status ~= "ok" then
                sections[#sections + 1] = s.status .. (s.err and (": " .. s.err) or "")
            elseif type(s.tasks) == "table" then
                local keys = {}
                for k in pairs(s.tasks) do
                    keys[#keys + 1] = k
                end
                table.sort(keys, function(a, b)
                    return tostring(a) < tostring(b)
                end)
                if #keys == 0 then
                    sections[#sections + 1] = "(no pending tasks)"
                else
                    local limit = #keys < 10 and #keys or 10
                    for j = 1, limit do
                        local k = keys[j]
                        sections[#sections + 1] = string.format("[%s]\n%s", tostring(k), tostring(s.tasks[k]))
                    end
                    if #keys > limit then
                        sections[#sections + 1] = string.format("... (%d more tasks omitted)", #keys - limit)
                    end
                end
            else
                sections[#sections + 1] = "(no task info)"
            end
        end
    end

    sections[#sections + 1] = ""
    sections[#sections + 1] = "== 3. PROCESS MEMORY (CMEM) =="
    sections[#sections + 1] = report.cmem_text
    sections[#sections + 1] = ""
    sections[#sections + 1] = "== 4. NETWORK SUMMARY (NETSTAT) =="
    sections[#sections + 1] = report.netstat_text
    sections[#sections + 1] = ""
    sections[#sections + 1] = "========== END DIAGNOSE REPORT =========="

    return table.concat(sections, "\n")
end

return Sampler
