# Changelog

All notable changes to `ex_dlt645` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.7] - 2026-12-21

### Fixed

- **Serial Framer Resync & Deadline Frame Recovery (ISSUE-38)**:
  - Upgraded `ExDlt645.Framer` timeout handling (`frame_timeout/1`) to resynchronize past stalled/fake `0x68` headers (including leading `0xFE` preambles), rescue all trapped valid frames in order, and report resync discard counts while preserving `{:partial, buffer}` fallback when no valid frame is recovered.
  - Updated `ExDlt645.Master` timeout handling (both passive and active modes) to run final deadline resync via `ExDlt645.Framer` (`frame_timeout/1`) and accept rescued valid/error responses without prematurely discarding legitimately fragmented responses.
  - Added default `rx_framing_timeout: 500` on `ExDlt645.Slave` UART open and implemented `rx_framing_timeout` timer support in `ExDlt645.Transport.Virtual` so slaves automatically self-heal from fake high-length headers.
- **RS-485 Echo & Crosstalk Filtering for All Standard Commands (ISSUE-39)**:
  - Extended `ExDlt645.Master` response matching (`direction`, `address`, `function`, and `di` for `0x11`) to all standard requests (`0x11`, `0x13`, `0x14`, `0x15`, `0x16`), filtering half-duplex RS-485 local echoes and wrong-meter/wrong-function frames into `[:ex_dlt645, :request, :matching]` while preserving `custom_request/3` passthrough compatibility.

## [0.1.6] - 2026-12-14

### Added

- `ExDlt645.Slave.set_values/2` and `ExDlt645.TcpServer.set_values/2` for atomic batch updates of multiple `{di, value}` entries.

### Fixed

- Bounded consecutive leading `0xFE` preamble bytes in `ExDlt645.Framer` (`:max_preamble_bytes`, default `16`) to prevent unbounded buffer growth while still decoding subsequent valid frames.
- Added bounded backoff (`50ms..500ms`) on transient `:gen_tcp.accept/1` errors in `ExDlt645.TcpServer`.
- Executed `write_callback` asynchronously off the `ExDlt645.TcpServer` GenServer loop so slow callbacks do not block concurrent reads or `set_value`/`set_values`.

## [0.1.5] - 2026-12-11

### Added

- `ExDlt645.TcpServer` listener-mode TCP slave supporting multiple concurrent `ExDlt645.Master` clients with per-client `ExDlt645.Framer` state, `max_clients`, `idle_timeout_ms`, shared meter data model, and full telemetry (`transport: :tcp`).
- `ExDlt645.Slave` write-security & configurability options: `:allow_write_address` (default `true`), `:write_mode` (`:memory` | `:read_only` | `:callback`, default `:memory`), `:write_callback`, optional 4-byte `:password` / `:operator_code` verification, and configurable `:preamble_count` (`0..4`, default `4`).
- `ExDlt645.Slave.state/1` returning a sanitized runtime summary (excluding credentials).
- Unified per-request `:telemetry_context` support across all `ExDlt645.Master` request APIs (`read_data/4`, `read_address/2`, `write_data/5`, `write_address/4`, `sync_time/3`, `freeze/4`, `custom_request/3`).

### Fixed

- Propagated `:telemetry_context` to all `ExDlt645.Slave` telemetry events (`[:link, :lifecycle]`, `Framer`, `[:frame, :decode]`, `[:slave, :service]`) while preventing custom context keys from overwriting native library metadata in both `ExDlt645.Master` and `ExDlt645.Slave`.

## [0.1.4] - 2026-12-06

### Added

- Opt-in, default-off raw frame telemetry `[:ex_dlt645, :raw_frame]` controlled by `ExDlt645.Telemetry.set_raw_frame/1` and `ExDlt645.Telemetry.set_raw_frame_owner/1` across `ExDlt645.Master` and `ExDlt645.Slave`, automatically redacting non-public/credential-bearing frames (`bytes: :redacted, redacted?: true`).

## [0.1.3] - 2026-12-02

### Added

- Request correlation, terminal outcomes, timing breakdowns, and reply-matching counters.
- Link lifecycle, frame decoding and discard, TCP read interruption, and slave service events.
- Opt-in wire summaries and virtual bus broadcast counters.

### Fixed

- Passive TCP reads complete when the peer disconnects.
- Master data reads skip responses that do not match the direction, address, function, or DI.

## [0.1.0] - 2026-11-13

### Features
- **Standard Protocol Support**:
  - Full implementation of DL/T 645-2007 (and 1997) multi-function electricity meter communications protocol.
  - Comprehensive Data Identifier coverage across Tables A.1 to A.7 (Energy, Demand, Variables, Events, Parameters, Freeze, Load).
- **Pure Functional Codec (`ExDlt645.Codec`)**:
  - Stateless binary pattern matching for packet framing and deframing.
  - Automatic `+0x33` modulo-256 transformation and checksum (CS) verification.
- **Data Identifier Dictionary & Scalers (`ExDlt645.DataId`)**:
  - Extensive registry covering thousands of standard DIs with automated decimal formatting (`XXXXXX.XX`, `XXX.X`, `XXX.XXX`, `XX.XXXX`, `X.XXX`, `XX.XX`).
  - Unit annotations and read/write attribute validation.
- **Hardware-Free In-Memory Virtual Serial Bus (`ExDlt645.VirtualBus`)**:
  - In-memory multi-drop serial bus with process monitoring and lock-free broadcast.
  - Allows 100% closed-loop testing, CI/CD execution, and Phoenix LiveView UI simulation without real RS-485 hardware.
- **Pluggable Transports (`ExDlt645.Transport`)**:
  - `ExDlt645.Transport.UART`: Hardware serial port communication backed by `Circuits.UART`.
  - `ExDlt645.Transport.Virtual`: Memory bus adapter for tests and local simulation.
  - `ExDlt645.Transport.Tcp`: Direct socket connection for Ethernet and 4G DTU transparent serial gateways.
- **Streaming Framer (`ExDlt645.Framer`)**:
  - Implements `Circuits.UART.Framing` behaviour.
  - Automatic `0xFE` preamble stripping, dynamic frame length derivation, and sliding-window byte-by-byte resynchronization.
- **Dual Operating Modes for Master (`ExDlt645.Master`)**:
  - Passive (synchronous call) and Active (asynchronous streaming notification) modes.
  - Half-duplex serialization with `:busy` protection.
  - Built-in support for transformer scaling factors (`:multiplier`, `:ct`, `:pt`).
- **Slave Simulator (`ExDlt645.Slave`)**:
  - In-memory virtual electricity meter simulator responding to read, write, address discovery, broadcast time calibration, and freeze commands.
- **Diagnostics & Command Line Interface (`ExDlt645.Query` & `mix dlt645`)**:
  - Point inspection (`info`, `show_info`), fuzzy keyword search (`search`), and raw frame deep diagnostics (`inspect_frame`).
  - Mix task `mix dlt645` for CLI workflows (`-i`, `-s`, `-p`, `-u`).
- **Telemetry (`ExDlt645.Telemetry`)**:
  - Measurement of request round-trip time (RTT), function codes, and error tracking.

