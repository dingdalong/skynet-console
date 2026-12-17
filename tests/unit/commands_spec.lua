local Commands = require("skynet_console.commands")

describe("skynet_console.commands", function()
    local adapter, handlers, clock_sec, stat_seq, prof_active, heap_dumped, registry_calls, last_registry_timeout
    local batch_calls, batch_log, launcher_log

    before_each(function()
        clock_sec = 100.0
        stat_seq = 0
        prof_active = false
        heap_dumped = false
        registry_calls = 0
        last_registry_timeout = nil
        batch_calls = 0
        batch_log = {}
        launcher_log = {}

        adapter = {
            launcher = function(_, cmd)
                launcher_log[#launcher_log + 1] = cmd
                if cmd == "LIST" then
                    return true, {
                        [":0000000a"] = "snlua main",
                        [":0000000b"] = "snlua worker",
                        [":0000000c"] = "snlua slow_svc",
                    }
                end
                if cmd == "STAT" then
                    stat_seq = stat_seq + 1
                    if stat_seq == 1 then
                        return true, {
                            [":0000000a"] = { cpu = 1.0, message = 10, mqlen = 0, task = 1 },
                            [":0000000b"] = { cpu = 2.0, message = 100, mqlen = 4, task = 2 },
                            [":0000000c"] = "TIMEOUT",
                        }
                    end
                    return true, {
                        [":0000000a"] = { cpu = 1.1, message = 20, mqlen = 0, task = 1 },
                        [":0000000b"] = { cpu = 2.5, message = 200, mqlen = 16, task = 3 },
                        [":0000000c"] = "TIMEOUT",
                    }
                end
                if cmd == "MEM" or cmd == "GC" then
                    return true, {
                        [":0000000a"] = "100.00 Kb (snlua main)",
                        [":0000000b"] = "512.00 Kb (snlua worker)",
                        [":0000000c"] = "TIMEOUT (snlua slow_svc)",
                    }
                end
                return false, "unknown"
            end,
            call_debug = function(addr, _, cmd, ...)
                if addr == 0x0c then
                    return false, "no response"
                end
                if cmd == "STAT" then
                    if stat_seq <= 1 then
                        if addr == 0x0a then
                            return true, { { cpu = 1.0, message = 10, mqlen = 0, task = 1 } }
                        end
                        return true, { { cpu = 2.0, message = 100, mqlen = 4, task = 2 } }
                    end
                    if addr == 0x0a then
                        return true, { { cpu = 1.1, message = 20, mqlen = 0, task = 1 } }
                    end
                    return true, { { cpu = 2.5, message = 200, mqlen = 16, task = 3 } }
                end
                if cmd == "MEM" then
                    if addr == 0x0a then
                        return true, { 100.0 }
                    end
                    return true, { 512.0 }
                end
                if cmd == "TASK" then
                    return true, { { ["session:1"] = "stack traceback:\n\tworker.lua:42" } }
                end
                if cmd == "INFO" then
                    return true, { { state = "ready", arg = (...) } }
                end
                if cmd == "PING" then
                    clock_sec = clock_sec + 0.002
                    return true, {}
                end
                if cmd == "RUN" then
                    return true, { true, "injected_ok" }
                end
                return false, "error"
            end,
            call_debug_many = function(addrs, timeout_ticks, cmd, ...)
                batch_calls = batch_calls + 1
                if cmd == "STAT" then
                    stat_seq = stat_seq + 1
                end
                local copy = {}
                for i = 1, #addrs do
                    copy[i] = addrs[i]
                end
                batch_log[#batch_log + 1] = { cmd = cmd, addrs = copy, timeout_ticks = timeout_ticks }
                local out = {}
                for i = 1, #addrs do
                    local a = addrs[i]
                    local ok_d, res_d = adapter.call_debug(a, timeout_ticks, cmd, ...)
                    out[a] = ok_d and { ok = true, res = res_d } or { ok = false, err = res_d }
                end
                return out
            end,
            call_lua = function(addr, _, ...)
                if addr == 0x0c then
                    return false, "no response"
                end
                local args = table.pack(...)
                if addr == 0x0a and args[1] == "status" then
                    return true, table.pack(0, ".worker :0000000b ready")
                end
                return true, table.pack("echo", args[1])
            end,
            localname = function(name)
                if name == ".main" then
                    return 0x0a
                end
                return nil
            end,
            harbor = function()
                return 0
            end,
            now_sec = function()
                return clock_sec
            end,
            sleep_sec = function(sec)
                clock_sec = clock_sec + sec
            end,
            netstat = function()
                return {
                    {
                        id = 1,
                        address = 0x0b,
                        type = "LISTEN",
                        read = 0,
                        write = 0,
                        wbuffer = 0,
                        sock = "127.0.0.1:8080",
                    },
                    {
                        id = 2,
                        address = 0x0b,
                        type = "TCP",
                        read = 4096,
                        write = 8192,
                        wbuffer = 1024,
                        peer = "127.0.0.1:50000",
                    },
                }
            end,
            cmem = function()
                return {
                    total = 0,
                    block = 0,
                    info = {},
                    rss_bytes = 32 * 1024 * 1024,
                    vmsize_bytes = 128 * 1024 * 1024,
                }
            end,
            dumpheap = function()
                heap_dumped = true
            end,
            profactive = function(flag)
                if flag ~= nil then
                    prof_active = flag
                end
                return prof_active
            end,
            list_registry_names = function(timeout_ticks)
                registry_calls = registry_calls + 1
                last_registry_timeout = timeout_ticks
                return {
                    [":0000000a"] = ".main",
                    [":0000000b"] = ".worker",
                    [":0000000c"] = ".slow_svc",
                }
            end,
            read_file = function(path)
                if path == "/tmp/ok.lua" then
                    return "print('hi')", nil
                end
                return nil, "No such file"
            end,
            utc_timestamp = function()
                return "2026-12-16T00:00:00Z"
            end,
        }
        handlers = Commands.create(adapter)
    end)

    it("不提供 kill/exit 命令，未知命令返回失败", function()
        assert.is_nil(handlers.kill)
        assert.is_nil(handlers.exit)
        local ok_kill, out_kill = Commands.execute(handlers, "kill :0000000b")
        assert.is_false(ok_kill)
        assert.matches("Unknown command", out_kill)
    end)

    it("覆盖 help/list/top/stat/mem/gc/task/info/ping/netstat/cmem/call/inject/dumpheap/profactive/diagnose", function()
        local ok, out

        ok, out = Commands.execute(handlers, "help")
        assert.is_true(ok)
        assert.matches("diagnose", out)
        assert.is_nil(out:match("\nkill%s"))

        ok, out = Commands.execute(handlers, "list")
        assert.is_true(ok)
        assert.matches("%.main", out)
        assert.matches("%.worker", out)

        ok, out = Commands.execute(handlers, "top cpu 1")
        assert.is_true(ok)
        assert.matches("50.0%%", out)
        assert.matches("no response", out)

        ok, out = Commands.execute(handlers, "stat")
        assert.is_true(ok)
        assert.matches("no response", out)

        ok, out = Commands.execute(handlers, "mem")
        assert.is_true(ok)
        assert.matches("total_lua_mem=612.0 KB", out, 1, true)

        ok, out = Commands.execute(handlers, "gc")
        assert.is_true(ok)
        assert.matches("512.0 KB", out, 1, true)

        -- 支持通过 registry 名称反查地址
        ok, out = Commands.execute(handlers, "task .worker")
        assert.is_true(ok)
        assert.matches("worker.lua:42", out, 1, true)

        ok, out = Commands.execute(handlers, "task .slow_svc")
        assert.is_true(ok)
        assert.matches("no response", out, 1, true)

        ok, out = Commands.execute(handlers, "info .worker detail")
        assert.is_true(ok)
        assert.matches("arg=detail", out, 1, true)

        ok, out = Commands.execute(handlers, "ping .worker")
        assert.is_true(ok)
        assert.matches("pong :0000000b", out, 1, true)
        assert.matches("2.00ms", out, 1, true)

        ok, out = Commands.execute(handlers, "ping .slow_svc")
        assert.is_true(ok)
        assert.matches("no response", out, 1, true)

        ok, out = Commands.execute(handlers, "netstat")
        assert.is_true(ok)
        assert.matches("sockets=2", out, 1, true)
        assert.matches("127.0.0.1:8080", out, 1, true)
        assert.matches("127.0.0.1:50000", out, 1, true)
        assert.matches("wbuffer=1.0 KB", out, 1, true)

        ok, out = Commands.execute(handlers, "cmem")
        assert.is_true(ok)
        assert.matches("process_rss=32.00 MB", out, 1, true)

        ok, out = Commands.execute(handlers, 'call .main "status"')
        assert.is_true(ok)
        assert.matches("%.worker :0000000b ready", out)

        ok, out = Commands.execute(handlers, 'call .slow_svc "ping"')
        assert.is_false(ok)
        assert.matches("no response", out, 1, true)

        ok, out = Commands.execute(handlers, "inject .worker /tmp/ok.lua")
        assert.is_true(ok)
        assert.are.equal("injected_ok", out)

        ok, out = Commands.execute(handlers, "inject .worker /tmp/missing.lua")
        assert.is_false(ok)

        ok, out = Commands.execute(handlers, "dumpheap")
        assert.is_true(ok)
        assert.is_true(heap_dumped)

        ok, out = Commands.execute(handlers, "profactive on")
        assert.is_true(ok)
        assert.matches("active", out)
        ok, out = Commands.execute(handlers, "profactive off")
        assert.is_true(ok)
        assert.matches("deactive", out)

        stat_seq = 0
        registry_calls = 0
        batch_calls = 0
        batch_log = {}
        launcher_log = {}
        ok, out = Commands.execute(handlers, "diagnose 0.5")
        assert.is_true(ok)
        assert.are.equal(1, registry_calls)
        -- 2x STAT + 1x MEM + 1x TASK，全走并行直连探测，不通过 .launcher STAT/MEM
        assert.are.equal(4, batch_calls)
        assert.are.same({ "LIST" }, launcher_log)
        assert.matches("1. TOP SNAPSHOT", out, 1, true)
        assert.matches("2. SUSPECT SERVICES", out, 1, true)
        assert.matches("worker.lua:42", out, 1, true)
        assert.matches("3. PROCESS MEMORY", out, 1, true)
        assert.matches("4. NETWORK SUMMARY", out, 1, true)
    end)

    it("过载服务隔离：list 仅短超时查注册名，top/MEM 跳过 stat2 已无响应服务且不占 .launcher STAT/MEM", function()
        launcher_log = {}
        batch_log = {}
        local ok_list = Commands.execute(handlers, "list")
        assert.is_true(ok_list)
        assert.are.same({ "LIST" }, launcher_log)
        assert.are.equal(50, last_registry_timeout)
        assert.are.equal(0, #batch_log)

        stat_seq = 0
        launcher_log = {}
        batch_log = {}
        local ok_top, out_top = Commands.execute(handlers, "top cpu 1")
        assert.is_true(ok_top)
        assert.matches("no response", out_top, 1, true)
        assert.are.same({ "LIST" }, launcher_log)
        assert.are.equal(3, #batch_log)
        assert.are.equal("STAT", batch_log[1].cmd)
        assert.are.equal(150, batch_log[1].timeout_ticks)
        assert.are.equal("STAT", batch_log[2].cmd)
        assert.are.equal("MEM", batch_log[3].cmd)
        -- 0x0c 在 stat2 中无响应，MEM 阶段应跳过它，仅探测 0x0a 与 0x0b
        assert.are.same({ 0x0a, 0x0b }, batch_log[3].addrs)

        -- 无 call_debug_many 时兼容回退到 .launcher STAT/MEM
        adapter.call_debug_many = nil
        stat_seq = 0
        launcher_log = {}
        local ok_fb, out_fb = Commands.execute(handlers, "top cpu 1")
        assert.is_true(ok_fb)
        assert.matches("50.0%%", out_fb)
        assert.are.same({ "LIST", "STAT", "STAT", "MEM" }, launcher_log)
    end)

    it("拒绝非法十六进制地址且无 registry 时 netstat/cmem 回退 launcher 命令行", function()
        local ok_bad1 = Commands.execute(handlers, "ping :-1")
        assert.is_false(ok_bad1)
        local ok_bad2 = Commands.execute(handlers, "ping :0")
        assert.is_false(ok_bad2)

        adapter.list_registry_names = function()
            return {}
        end
        adapter.cmem = function()
            return {
                total = 1024,
                block = 2,
                info = { [0x0b] = 1024 },
            }
        end
        local ok_ns, out_ns = Commands.execute(handlers, "netstat")
        assert.is_true(ok_ns)
        assert.matches("snlua worker", out_ns, 1, true)

        local ok_cm, out_cm = Commands.execute(handlers, "cmem")
        assert.is_true(ok_cm)
        assert.matches("snlua worker", out_cm, 1, true)
    end)
end)
