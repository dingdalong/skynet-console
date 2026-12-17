local Format = require("skynet_console.format")

describe("skynet_console.format", function()
    it("正确格式化字节、KB、百分比与耗时", function()
        assert.are.equal("0 B", Format.bytes(0))
        assert.are.equal("512 B", Format.bytes(512))
        assert.are.equal("2.0 KB", Format.bytes(2048))
        assert.are.equal("1.50 MB", Format.bytes(1.5 * 1024 * 1024))
        assert.are.equal("2.00 GB", Format.bytes(2 * 1024 * 1024 * 1024))
        assert.are.equal("-", Format.bytes(nil))
        assert.are.equal("-", Format.bytes(math.huge))
        assert.are.equal("-", Format.number(math.huge, 0))
        assert.are.equal("-", Format.percent(-math.huge))

        assert.are.equal("512.0 KB", Format.kb(512))
        assert.are.equal("2.50 MB", Format.kb(2560))
        assert.are.equal("1.00 GB", Format.kb(1024 * 1024))

        assert.are.equal("12.5%", Format.percent(12.5))
        assert.are.equal("0.25ms", Format.duration_ms(0.00025))
        assert.are.equal("42.5ms", Format.duration_ms(0.0425))
        assert.are.equal("1.50s", Format.duration_ms(1.5))
    end)

    it("格式化对齐表格且不产生尾随空白", function()
        local out = Format.table(
            { "ADDR", "CPU%", "NAME" },
            {
                { ":0000000a", "12.5%", ".main" },
                { ":0000000b", "0.1%", ".database" },
            },
            { "left", "right", "left" }
        )
        local lines = {}
        for line in (out .. "\n"):gmatch("(.-)\n") do
            lines[#lines + 1] = line
            assert.is_nil(line:match("%s$"))
        end
        assert.are.equal(4, #lines)
        assert.are.equal("ADDR        CPU%  NAME", lines[1])
        assert.are.equal("---------  -----  ---------", lines[2])
        assert.are.equal(":0000000a  12.5%  .main", lines[3])
        assert.are.equal(":0000000b   0.1%  .database", lines[4])
    end)

    it("安全格式化嵌套表与循环引用", function()
        local t = { b = 2, a = { x = true } }
        t.self_ref = t
        local text = Format.value(t)
        assert.matches("a={x=true}", text, 1, true)
        assert.matches("b=2", text, 1, true)
        assert.matches("self_ref=<cycle>", text, 1, true)
    end)
end)
