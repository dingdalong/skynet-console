local Sampler = require("skynet_console.sampler")

describe("skynet_console.sampler", function()
    it("正确解析 .launcher MEM 返回值（含正常、TIMEOUT 与 ERROR）", function()
        local ok = Sampler.parse_mem_entry("123.45 Kb (snlua main)")
        assert.are.equal("ok", ok.status)
        assert.are.equal(123.45, ok.kb)
        assert.are.equal("snlua main", ok.cmd)

        local to = Sampler.parse_mem_entry("TIMEOUT (snlua busy)")
        assert.are.equal("no response", to.status)
        assert.is_nil(to.kb)
        assert.are.equal("snlua busy", to.cmd)

        local er = Sampler.parse_mem_entry("ERROR (snlua broken)")
        assert.are.equal("error", er.status)
        assert.is_nil(er.kb)
    end)

    it("计算 top 差值 CPU%（单服务上限 100%）、MSG/s、排序并将无响应服务置顶", function()
        local services = {
            [":0000000a"] = "snlua main",
            [":0000000b"] = "snlua agent",
            [":0000000c"] = "snlua hung",
            [":0000000d"] = "snlua db",
        }
        local names = {
            [":0000000a"] = ".main",
            [":0000000b"] = ".agent_1",
            [":0000000c"] = ".hung",
            [":0000000d"] = ".database",
        }
        local stat1 = {
            [":0000000a"] = { cpu = 1.0, message = 100, mqlen = 0, task = 1 },
            [":0000000b"] = { cpu = 2.0, message = 200, mqlen = 0, task = 2 },
            [":0000000c"] = "TIMEOUT",
            [":0000000d"] = { cpu = 0.5, message = 50, mqlen = 3, task = 4 },
        }
        local stat2 = {
            [":0000000a"] = { cpu = 1.2, message = 120, mqlen = 0, task = 1 },
            -- cpu 差值超过窗口，须封顶 100%
            [":0000000b"] = { cpu = 4.5, message = 700, mqlen = 5, task = 8 },
            [":0000000c"] = "TIMEOUT",
            [":0000000d"] = { cpu = 0.6, message = 60, mqlen = 12, task = 6 },
        }
        local mem = {
            [":0000000a"] = "100.00 Kb (snlua main)",
            [":0000000b"] = "2048.00 Kb (snlua agent)",
            [":0000000c"] = "TIMEOUT (snlua hung)",
            [":0000000d"] = "512.00 Kb (snlua db)",
        }

        local rows, summary = Sampler.compute_top({
            services = services,
            names = names,
            stat1 = stat1,
            stat2 = stat2,
            mem = mem,
            dt = 2.0,
            sort_by = "cpu",
        })

        assert.are.equal(4, summary.total)
        assert.are.equal(3, summary.ok)
        assert.are.equal(1, summary.no_response)
        assert.are.equal(12, summary.max_mqlen)

        -- 无响应服务置顶，其余按 CPU% 降序
        assert.are.equal(".hung", rows[1].name)
        assert.are.equal("no response", rows[1].status)
        assert.are.equal(".agent_1", rows[2].name)
        assert.are.equal(100, rows[2].cpu_pct)
        assert.are.equal(250, rows[2].msg_rate)
        assert.are.equal(".main", rows[3].name)
        assert.is_true(math.abs(rows[3].cpu_pct - 10) < 1e-6)
        assert.are.equal(".database", rows[4].name)

        -- 按 mqlen 排序
        local by_mq = Sampler.compute_top({
            services = services,
            names = names,
            stat1 = stat1,
            stat2 = stat2,
            mem = mem,
            dt = 2.0,
            sort_by = "mqlen",
        })
        assert.are.equal(".hung", by_mq[1].name)
        assert.are.equal(".database", by_mq[2].name)
        assert.are.equal(".agent_1", by_mq[3].name)

        -- select_suspects 选中无响应、真实积压（>=10）和高 CPU 服务，忽略瞬时小排队（如 mqlen=5 且无高 CPU）
        local suspects = Sampler.select_suspects(rows)
        assert.are.equal(3, #suspects)
        assert.are.equal(".hung", suspects[1].name)
        assert.are.equal(".database", suspects[2].name)
        assert.are.equal(".agent_1", suspects[3].name)

        local small_backlog = Sampler.select_suspects({
            { addr = ":0000000a", name = ".main", cmd = "", status = "ok", cpu_pct = 5, mqlen = 3 },
            { addr = ":0000000b", name = ".busy", cmd = "", status = "ok", cpu_pct = 5, mqlen = 10 },
        })
        assert.are.equal(1, #small_backlog)
        assert.are.equal(".busy", small_backlog[1].name)

        -- render_top 与 format_diagnose 正常产出文本
        local top_text = Sampler.render_top(rows, summary, "cpu", 2.0)
        assert.matches("no_response=1", top_text, 1, true)
        assert.matches("100.0%", top_text, 1, true)
        local diag = Sampler.format_diagnose({
            timestamp = "2026-12-16T00:00:00Z",
            top_text = top_text,
            suspects = {
                { addr = ":0000000c", name = ".hung", reason = "no response", status = "no response" },
                {
                    addr = ":0000000d",
                    name = ".database",
                    reason = "mqlen=12",
                    status = "ok",
                    tasks = { ["1"] = "stack traceback:\n\tdb.lua:10" },
                },
            },
            cmem_text = "process_rss=10.00 MB",
            netstat_text = "sockets=1",
        })
        assert.matches("SKYNET DIAGNOSE REPORT", diag, 1, true)
        assert.matches(".hung", diag, 1, true)
        assert.matches("db.lua:10", diag, 1, true)
    end)

    it("采样窗口内正常退出或新启动的服务不误报为 no response", function()
        local rows, summary = Sampler.compute_top({
            services = {
                [":0000000a"] = "snlua main",
                [":0000000e"] = "snlua exited_cleanly",
            },
            names = { [":0000000a"] = ".main" },
            stat1 = {
                [":0000000a"] = { cpu = 1.0, message = 10, mqlen = 0, task = 1 },
                [":0000000e"] = { cpu = 0.2, message = 5, mqlen = 0, task = 0 },
            },
            stat2 = {
                [":0000000a"] = { cpu = 1.1, message = 20, mqlen = 0, task = 1 },
            },
            mem = {
                [":0000000a"] = "100.00 Kb (snlua main)",
                [":0000000f"] = "64.00 Kb (snlua spawned_after_stat2)",
            },
            dt = 1.0,
            sort_by = "cpu",
        })
        assert.are.equal(1, summary.total)
        assert.are.equal(1, summary.ok)
        assert.are.equal(0, summary.no_response)
        assert.are.equal(":0000000a", rows[1].addr)
    end)
end)
