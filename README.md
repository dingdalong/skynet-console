# skynet-console

纯 Lua 5.5 实现的轻量 Skynet 现场诊断控制台（零额外依赖），兼容 Skynet 原生 `debug_console` 文本行协议（`<CMD OK>` / `<CMD Error>`），仅绑定 `127.0.0.1`，不提供 `kill` 等破坏性命令。

## 目录结构

```text
service/skynet_console.lua       # 服务端：仅监听 127.0.0.1，支持文本行协议与 HTTP GET/POST
lualib/skynet_console/*.lua      # 纯函数格式化、采样差值、协议解析与命令实现
client/console.lua               # 基于 Lua 5.5 + luaposix 的客户端（单次/REPL/-w 刷新）
bin/skynet-console               # 客户端入口脚本
tests/unit/*_spec.lua            # Busted 单元测试
```

## 服务端启动

将 `service/?.lua` 加入 Skynet `luaservice`，将 `lualib/?.lua` 加入 `lua_path`，然后启动服务：

```lua
-- 仅传端口（服务名回退为 .launcher 启动命令行）
skynet.newservice("skynet_console", 18000)

-- 或传入注册表服务（调用其 list_services 解析友好服务名）
skynet.newservice("skynet_console", "127.0.0.1", 18000, "registry=.main")
```

## 客户端用法

```bash
# 端口默认取 SKYNET_DEBUG_CONSOLE_PORT
bin/skynet-console [-p 端口] [-w 秒] [-t 超时秒] [命令...]

# 单次执行
bin/skynet-console -p 18000 top cpu 1
bin/skynet-console -p 18000 diagnose
bin/skynet-console -p 18000 'call .main "status"'

# 持续刷新
bin/skynet-console -p 18000 -w 2 top mqlen 1

# 交互式 REPL
bin/skynet-console -p 18000
```

## 支持命令（v1）

- `help`：列出所有命令与用法
- `list`：列出全部服务（地址、注册名与启动命令行）
- `top [cpu|msg|mqlen|mem] [秒]`：两次 `STAT` 采样计算单服务 CPU%（上限 100%）与消息/秒，并展示 `mqlen`、协程数与 Lua 内存
- `stat` / `mem` / `gc`：查询全节点统计、Lua 内存占用与触发 GC
- `task <addr>` / `info <addr> ...` / `ping <addr>`：排查单个服务协程栈、自定义信息与响应延迟
- `netstat` / `cmem`：查看网络连接与进程内存（无 jemalloc 时回退展示 Linux `VmRSS`/`VmSize`）
- `call <addr> <lua参数...>` / `inject <addr> <file>`：调用服务 `lua` 命令或注入诊断脚本
- `dumpheap` / `profactive [on|off]`：jemalloc 堆采样控制
- `diagnose [秒]`：一次性输出可直接贴进工单的诊断报告（top 快照、积压/无响应服务协程栈、进程内存与网络摘要）
