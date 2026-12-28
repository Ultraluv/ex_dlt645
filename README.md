# ex_dlt645

[![Hex.pm](https://img.shields.io/hexpm/v/ex_dlt645.svg)](https://hex.pm/packages/ex_dlt645)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

`ex_dlt645` 是一个纯 Elixir/OTP 实现的中国国家标准 **DL/T 645-2007** 多功能电能表通信规约库。

本项目全面遵循 DL/T 645-2007 协议规范，并深度融合现代工业协议架构设计理念：**传输层行为抽象解耦**、**纯函数式流式编解码**、**硬件无关的纯内存虚拟总线**以及**双模式（主动/被动）Master/Slave**。

---

## 核心特性 (Features)

- **完全对齐 DL/T 645-2007 标准规范**：
  - **表 A.1 电能量及数据块**：组合有功、正向/反向有功、组合无功 1/2、四象限无功、视在电能、分相（A/B/C）电能、基波/谐波/铜铁损补偿量、总及 1 至 63 费率、上 1 至 12 结算日及全费率数据块（`0xFF`），支持带符号 BCD 负值。
  - **表 A.2 最大需量及发生时间**：总、分相、1 至 63 费率及数据块需量数值（`XX.XXXX` kW）与发生时间戳（`YYMMDDhhmm`）。
  - **表 A.3 变量数据及数据块**：电压（`XXX.X` V）、带符号电流/零线电流（`0x02800001`，`XXX.XXX` A）、有功/无功/视在功率（`XX.XXXX`）、功率因数（`X.XXX`）、相角、波形失真度、1 至 21 次谐波含量、频率（`0x02800002`）、表内温度（`0x02800007`）、时钟/外部电池电压（`0x02800008`/`0x02800009`）与工作时间（`0x0280000A`）及各类数据块。
  - **表 A.4 事件记录**：失压/欠压/过压/断相/失流/过流/断流/潮流反向/过载总次数与累计时间、掉电记录、编程/清零/校时/开盖总次数等。
  - **表 A.5 参变量**：日期星期（`YYMMDDWW`）、时间（`hhmmss`）、CT/PT 变比、通信地址、表号、资产管理编码、电表常数、结算日、密码级、运行状态字及状态字数据块（`0x040005FF`）等。
  - **表 A.6 冻结量**（定时/瞬时/切换/整点/日冻结时间及电能/需量/变量数据块）与**表 A.7 负荷记录**。
  - **全套标准控制码与异常字**：覆盖 `0x08` 广播校时、`0x11` 读数据、`0x12` 读后续数据（含自动多帧重组 `read_all_data/4`）、`0x13` 读地址、`0x14` 写数据、`0x15` 写地址、`0x16` 冻结（支持单播与 `999999999999` 广播）、`0x17` 改波特率、`0x18` 改密码、`0x19` 需量清零、`0x1A` 电表清零、`0x1B` 事件清零、`0x1C` 控制命令，以及 DL/T 645-2007 表 2 全位掩码异常字（ERR）解析。
- **纯函数式编解码核心 (`ExDlt645.Codec`)**：
  - 纯函数处理字节级封包与解析，自动处理 `+0x33` 模 256 编解码与 CS 累加和校验。
  - 解耦于 OTP 进程状态，零副作用，执行速度极快。
- **健壮的流式分帧器 (`ExDlt645.Framer`)**：
  - 严格实现 `Circuits.UART.Framing` 行为规范。
  - 自动剥离前导唤醒符（`0xFE`），动态匹配双 `0x68` 起始符与数据域长度 `L`。
  - **滑动窗口逐字节重同步**：遇到串扰、总线噪声或坏包时自动逐字节滑动查找下一有效帧，绝不卡死。
- **无硬件纯内存虚拟仿真总线 (`ExDlt645.VirtualBus`)**：
  - 无需物理串口设备、无需外部操作系统虚拟伪终端（`socat` / `pty`），在纯内存中完美仿真多点挂载的 RS-485 串行总线。
  - 100% 闭环支持 GitHub Actions、Docker、CI/CD 自动化集成测试与 Phoenix LiveView 仿真面板。
- **可插拔传输层规范 (`ExDlt645.Transport`)**：
  - `Transport.UART`：对接真实物理串口硬件（`Circuits.UART`，默认 8 数据位、偶校验 `:even`、1 停止位）。
  - `Transport.Virtual`：挂接纯内存虚拟总线，支持帧超时自愈与并发保护。
  - `Transport.Tcp`：原生支持通过 IPv4 / IPv6（`tcp://[::1]:port`）或 4G DTU 透传网关采集远程电表。
- **双工作模式 Master 采集器 (`ExDlt645.Master`)**：
  - **被动模式（Passive）**：同步阻塞调用并等待电表响应，支持自动多帧重组（`read_all_data/4`）与按物理量自动生效的 CT/PT 倍率换算。
  - **主动模式（Active）**：异步请求投递，支持 `:d_pid` 自定义接收进程，将响应结果流式推送给目标进程。
  - **半双工并发保护与抗干扰**：严格保证同一时刻仅有一个请求处于传输态（`:busy` 保护），自动过滤 RS-485 本地回显与串扰，并在 `custom_request/3` 支持 `ignore_echo: true`。
- **电表从站仿真器与 TCP 监听从站 (`ExDlt645.Slave` / `ExDlt645.TcpServer`)**：
  - `ExDlt645.Slave` 支持串口/虚拟总线从站，`ExDlt645.TcpServer` 支持多客户端并发 TCP 监听从站（支持 IPv4、IPv6、`"localhost"`、`max_clients`、`idle_timeout_ms`、`rx_framing_timeout` 帧超时自愈及每客户端独立分帧）。
  - 支持 `max_frame_data_bytes`（`1..196`）自动分帧与 `0x12` 后续帧续读、写保护与异步非阻塞回调（`allow_write_address`、`write_mode: :memory | :read_only | :callback`、`write_callback`、`password`/`operator_code`）、可配置响应前导符数（`preamble_count: 0..4`）、批量原子更新 `set_values/2` 与脱敏状态查询 `state/1`。
- **全链路遥测打点 (`ExDlt645.Telemetry`)**：
  - 通过 `:telemetry` 观测请求终态、链路状态、应答匹配、解码、拆帧和从站服务，支持通道级与全接口单请求级 `:telemetry_context` 透传（不覆盖原生字段）。

---

## 安装 (Installation)

在 `mix.exs` 的 `deps` 中添加 `ex_dlt645`：

```elixir
def deps do
  [
    {:ex_dlt645, "~> 0.1.8"}
  ]
end
```

---

## 快速上手 (Quick Start)

### 1. 纯内存硬件无关仿真测试 (Hardware-free Loopback)

直接在内存总线上启动一个虚拟电表，并由 Master 发起读写指令：

```elixir
# 1. 启动一个虚拟电表从站 (地址: 123456789012)
{:ok, slave} = ExDlt645.Slave.start_link(
  address: "123456789012",
  tty: "virtual",
  data: %{
    # 正向有功总电能: 1234.56 kWh
    0x00010000 => 1234.56,
    # A相电压: 220.0 V
    0x02010100 => 220.0,
    # A相电流: 1.500 A
    0x02020100 => 1.500
  }
)

# 2. 启动主站采集器 (连接到 virtual 内存总线)
{:ok, master} = ExDlt645.Master.start_link(tty: "virtual")

# 3. 读取正向有功总电能 (0x00010000)
{:ok, 1234.56} = ExDlt645.read_data(master, "123456789012", 0x00010000)

# 4. 读取 A 相电压 (0x02010100)
{:ok, 220.0} = ExDlt645.read_data(master, "123456789012", 0x02010100)

# 5. 广播读取电表通信地址 (0x13 功能码)
{:ok, "123456789012"} = ExDlt645.read_address(master)
```

---

### 2. 连接物理 RS-485 硬件串口

```elixir
alias ExDlt645.Master

# 启动真实串口主站 (波特率 2400bps, 偶校验 Even, 数据位 8, 停止位 1)
{:ok, master} = Master.start_link(
  tty: "/dev/ttyUSB0",
  uart_opts: [speed: 2400, data_bits: 8, parity: :even, stop_bits: 1],
  timeout: 3_000
)

# 读取电能表正向有功电能 (默认返回表盘二次侧读数: 1234.56 kWh)
{:ok, energy} = ExDlt645.read_data(master, "001234567890", 0x00010000)
IO.puts("电能表当前读数: #{energy} kWh")

# 互感器倍率支持：
# 1) 传入显式 multiplier 时直接对读数生效
{:ok, actual_energy} = ExDlt645.read_data(master, "001234567890", 0x00010000, multiplier: 20)
# => 24691.2 kWh

# 2) 按物理量自动区分 CT/PT：
#    电压×PT、电流(含零线电流 0x02800001)×CT、电能/需量/功率×(CT×PT)
#    功率因数(0x02060000)、电网频率(0x02800002)、表内温度(0x02800007)等不参与倍率换算
{:ok, actual_current} = ExDlt645.read_data(master, "001234567890", 0x02020100, ct: 20)
{:ok, pf} = ExDlt645.read_data(master, "001234567890", 0x02060000, ct: 20, pt: 100)
```

---

### 3. 数据块读取、带符号 BCD 与多帧自动重组 (`0x11` / `0x12`)

对于三相电压块、全费率电能块等超长数据块，`read_all_data/4` 会在收到 `has_next: true` 响应时自动发起 `0x12` 读后续帧并拼接重组后统一解码（同样支持 `:ct` / `:pt` / `:multiplier`）：

```elixir
# 启动支持小帧自动分片的仿真从站（默认 max_frame_data_bytes: 196）
{:ok, _slave} = ExDlt645.Slave.start_link(
  address: "123456789012",
  tty: "virtual:block-demo",
  max_frame_data_bytes: 12,
  data: %{
    # 三相电压数据块 (A/B/C)
    0x0201FF00 => [220.1, 221.2, 219.8],
    # 正向有功总及费率 1..4 电能数据块
    0x0001FF00 => [1000.0, 200.5, 300.25, 250.0, 249.25],
    # 反向功率等带符号 BCD 负值
    0x02030000 => -1.2345
  }
)

{:ok, master} = ExDlt645.Master.start_link(tty: "virtual:block-demo")

# 单帧读取电压数据块并按 PT 换算
{:ok, [2201.0, 2212.0, 2198.0]} =
  ExDlt645.read_data(master, "123456789012", 0x0201FF00, pt: 10)

# 超出单帧上限的数据块，自动执行 0x11 + 0x12 续读并重组
{:ok, [1000.0, 200.5, 300.25, 250.0, 249.25]} =
  ExDlt645.read_all_data(master, "123456789012", 0x0001FF00)

# 亦可手动按帧序号读取后续帧 (0x12)
# {:ok, chunk_frame} = ExDlt645.read_after(master, "123456789012", 0x0001FF00, 1, raw: true)

# 读取带符号 BCD 负值
{:ok, -1.2345} = ExDlt645.read_data(master, "123456789012", 0x02030000)
```

---

### 4. 写数据自动编码、扩展控制码 (`0x17` 至 `0x1C`) 与异常字解析

`write_data/5` 支持直接传入 Elixir 数值/结构体自动按 DI 格式编码，也支持直接传入已编码的原始二进制；并完整覆盖校时、冻结、改波特率、改密码、清零与拉合闸控制：

```elixir
# 写数据（支持直接传 Elixir 值自动编码，如日期、时间、变比等）
:ok = ExDlt645.write_data(master, "123456789012", 0x04000102, ~T[12:30:45],
  password: <<0, 0, 0, 0>>,
  operator_code: <<1, 2, 3, 4>>
)

# 广播校时 (0x08) 与广播冻结 (0x16，地址为 "999999999999" 时不等待从站应答)
:ok = ExDlt645.sync_time(master, ~N[2026-12-28 12:00:00])
:ok = ExDlt645.freeze(master, "999999999999", <<0x99, 0x99, 0x99, 0x99>>)

# 更改通信波特率 (0x17)、修改密码 (0x18)
{:ok, 9600} = ExDlt645.modify_baud(master, "123456789012", 9600)
{:ok, <<0x02, 0x11, 0x22, 0x33>>} =
  ExDlt645.modify_password(master, "123456789012", 0x04000C03, <<0x02, 0, 0, 0>>, <<0x02, 0x11, 0x22, 0x33>>)

# 需量清零 (0x19)、电表清零 (0x1A)、事件清零 (0x1B)、控制命令 (0x1C)
:ok = ExDlt645.clear_demand(master, "123456789012")
:ok = ExDlt645.clear_meter(master, "123456789012")
:ok = ExDlt645.clear_event(master, "123456789012", 0xFFFFFFFF)
:ok = ExDlt645.control(master, "123456789012", <<0x1A, 0x00, 0x59, 0x59, 0x23, 0x31, 0x12, 0x26>>)

# DL/T 645-2007 表 2 异常应答位掩码 (ERR) 解析
ExDlt645.error_reason(0x02)   # => :no_requested_data
ExDlt645.error_reasons(0x06)  # => [:no_requested_data, :password_error]
```

---

### 5. TCP 监听从站 (`ExDlt645.TcpServer`) 与主动模式 (`Active Mode`)

```elixir
# 启动多客户端并发 TCP 监听从站（支持 IPv4 / IPv6 / "localhost"）
{:ok, server} = ExDlt645.TcpServer.start_link(
  host: "localhost",
  port: 0,
  address: "123456789012",
  max_clients: 32,
  idle_timeout_ms: 60_000,
  rx_framing_timeout: 500,
  write_mode: :callback,
  write_callback: fn %{di: _di, value: value} -> {:ok, value} end,
  data: %{0x00010000 => 888.88, 0x02010100 => 220.5}
)

# 原子批量更新寄存器并获取实际监听端口
:ok = ExDlt645.TcpServer.set_values(server, %{0x02010100 => 221.0, 0x02020100 => 2.5})
%{port: port} = ExDlt645.TcpServer.state(server)

# 启动主动模式 Master 连接到 TCP 从站，并通过 :d_pid 指定通知接收进程
{:ok, master} = ExDlt645.Master.start_link(
  tty: "tcp://127.0.0.1:#{port}",
  active: true,
  d_pid: self()
)

# 发起异步读取请求 (立即返回 :ok，不阻塞当前进程)
:ok = ExDlt645.read_data(master, "123456789012", 0x02010100)

receive do
  {:ex_dlt645, %{func: 0x11, di: 0x02010100}, {:ok, frame}} ->
    IO.puts("异步收到电压读数: #{frame.data_parsed} V")

  {:ex_dlt645, _meta, {:error, reason}} ->
    IO.puts("请求异常: #{inspect(reason)}")
end
```

---

### 6. 规约字典查询与纯函数编解码

```elixir
# 查询数据标识元数据
{:ok, info} = ExDlt645.lookup_di(0x02010100)
# => %ExDlt645.DataId.Info{
#      di: 33620224,
#      name: "A相电压",
#      category: :variable,
#      format: :xxx_x,
#      unit: "V",
#      length: 2
#    }

# 打包读数据报文 (自动加 0x33 与 CS 累加和)
packet = ExDlt645.pack_read_request("123456789012", 0x00010000, preamble_count: 4)

# 解析收到的二进制帧
{:ok, frame} = ExDlt645.parse_frame(packet)
```

---

## 规约查询与报文诊断接口 (Query & Diagnostics)

`ex_dlt645` 内置了规约元数据查询、点位关键字搜索与报文深度解析能力。

### 1. Elixir 代码接口

```elixir
# 1. 规约信息查询
{:ok, info} = ExDlt645.info(0x02010100)
# => %ExDlt645.DataId.Info{
#      di: 33620224,
#      name: "A相电压",
#      category: :variable,
#      format: :xxx_x,
#      unit: "V",
#      length: 2,
#      rdwr: :ro
#    }

# 格式化终端输出
ExDlt645.show_info(0x02010100)

# 2. 规约点位关键词搜索
results = ExDlt645.search("电压")
# => [
#      %{di: 0x02010100, di_hex: "0x02010100", name: "A相电压", unit: "V", format: :xxx_x},
#      %{di: 0x02010200, di_hex: "0x02010200", name: "B相电压", unit: "V", format: :xxx_x},
#      ...
#    ]

# 3. 原始报文深度解析
# 支持十六进制字符串、空格分隔文本或原生 binary
hex_str = "FE FE 68 12 90 78 56 34 12 68 11 04 33 34 34 35 6B 16"
{:ok, frame} = ExDlt645.inspect_frame(hex_str)
```

---

### 2. 命令行 Mix Task (`mix dlt645`)

在终端中可直接使用 `mix dlt645` 进行点位查询与报文测试：

```bash
# 查询数据标识信息 (-i / --info)
mix dlt645 -i 00010000
mix dlt645 -i 02010100

# 按关键词模糊搜索点位 (-s / --search)
mix dlt645 -s "电压"
mix dlt645 -s "有功"

# 自动生成指定点位的测试读报文 (-p / --pack)
mix dlt645 -p 02010100

# 深度拆解并分析十六进制报文 (-u / --unpack)
mix dlt645 -u "FE FE 68 12 90 78 56 34 12 68 11 04 33 34 34 35 6B 16"
```

---

## 遥测（Telemetry）

从 0.1.3 起，可用 `request_id` 关联请求的 `start`、`matching` 和 `stop`。启动主站时可传入 `master_id: "rs485-1"`，默认使用主站 PID。

```elixir
:telemetry.attach_many(
  "dlt645-diagnostics",
  [
    [:ex_dlt645, :request, :stop],
    [:ex_dlt645, :request, :matching],
    [:ex_dlt645, :link, :lifecycle]
  ],
  fn event, measurements, metadata, _config ->
    IO.inspect({event, measurements, metadata})
  end,
  nil
)

# 停止观察时解除绑定
# :telemetry.detach("dlt645-diagnostics")
```

- `request.stop` 的 `stage` 和 `reason` 可区分端口关闭、忙、清缓冲失败、写入失败、等待超时、表计异常与主动任务中断。耗时使用 Erlang native 单位，可用 `System.convert_time_unit/3` 转换。广播写入成功的 `outcome` 为 `:broadcast_written`。
- `request.matching` 汇总方向、地址、功能码和 DI 不匹配的帧，即使最终读取成功也能看到这些计数。`frame.decode` 可区分解码失败和未知 DI 字节串回退。
- `link.lifecycle` 记录打开、重开、主动关闭、TCP 对端断开与 I/O 错误。`Master.open/1` 保留 `:ok` 返回约定，打开失败的底层原因可从链路事件获取。TCP 对端关闭时，等待中的被动读取返回 `{:error, :closed}`。
- 主站可用 `frame_summary: true` 开启收发方向和字节数摘要，虚拟总线可用 `telemetry: true` 开启广播计数。常规事件省略报文载荷、解码值和写入凭据。请求 ID、地址和 DI 适合放在诊断元数据中。
- 按需抓包事件 `[:ex_dlt645, :raw_frame]` 默认关闭（零常态开销），可通过 `ExDlt645.Telemetry.set_raw_frame(true)` 或 `ExDlt645.Telemetry.set_raw_frame_owner(pid)`（抓包进程退出时自动关闭）动态开启；仅公开读/广播校时类功能码（`0x08`/`0x11`/`0x12`/`0x13`）输出原始字节，其余写操作/口令类或未知帧自动脱敏为 `bytes: :redacted, redacted?: true`，并自动合并 `telemetry_context`。

完整事件及字段见 [`ExDlt645.Telemetry`](lib/ex_dlt645/telemetry.ex)。

## 运行测试、模糊测试与压测 (Tests, Fuzzing & Benchmarks)

所有单元测试、集成测试、协议模糊测试与并发压测均可在无硬件环境下直接运行：

```bash
# 运行全部单元测试与集成测试
mix test

# 运行四阶段协议解码器与流式分帧器模糊测试（参数为每阶段迭代次数，默认 1000）
mix run fuzz/fuzz_decoders.exs 10000

# 运行编解码吞吐、虚拟总线与多客户端并发压测
mix run benchmarks/stress_test.exs
```

---

## 许可证 (License)

MIT License.
