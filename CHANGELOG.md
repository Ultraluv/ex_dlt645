# Changelog

All notable changes to `ex_dlt645` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.8] - 2026-12-28

### Added

- **Complete Data Block (`:block`) Encoding & Decoding (`ExDlt645.DataId`)**:
  - Implemented full `:block` encode/decode support across Table A.1 energy blocks (`0x00xxFF00`..`0x00xxFF0C`), Table A.2 demand blocks (`0x01xxFF00`..`0x01xxFF0C`, plus phase A/B/C demands), Table A.3 variable blocks (voltage `0x0201FF00`, current `0x0202FF00`, active/reactive/apparent power `0x0203FF00`..`0x0205FF00`, power factor `0x0206FF00`, phase angle `0x0207FF00`, waveform distortion `0x0208`..`0x0209`, harmonics `0x020A`..`0x020B`), and Table A.5 status word block (`0x040005FF`).
  - Added signed BCD support (`ExDlt645.BCD.decode_signed_integer/2`, `encode_signed_integer/3`, `decode_signed_float/3`, `encode_signed_float/4`) using MSB bit 7 (`0x80`) sign encoding and `signed: boolean()` metadata on `ExDlt645.DataId.Info` for bidirectional energy, current, power, power factor, and meter temperature.
- **Follow-Up Data Frames (`0x12`) & Multi-Frame Reassembly**:
  - Added `ExDlt645.Codec.pack_read_after_request/4`, `pack_read_after_response/5`, `has_next: true` support on `pack_read_response/4`, and `seq` on `ExDlt645.Frame`.
  - Added `ExDlt645.Master.read_after/5` and `ExDlt645.Master.read_all_data/4` (with top-level delegates in `ExDlt645`) to automatically follow `has_next: true` frames (`0x12`), reassemble fragmented payloads, decode, and apply scaling.
  - Added `:max_frame_data_bytes` (`1..196`, default `196`) auto-chunking for `0x11`/`0x12` responses on both `ExDlt645.Slave` and `ExDlt645.TcpServer`.
- **Extended Control Codes (`0x17`..`0x1C`) & Expanded DI Tables (A.4, A.5, A.6)**:
  - Implemented `0x17` modify baud rate (`modify_baud/4`, `Codec.baud_code/1`, `Codec.decode_baud_code/1`), `0x18` modify password (`modify_password/6`), `0x19` clear demand (`clear_demand/3`), `0x1A` clear meter (`clear_meter/3`), `0x1B` clear event (`clear_event/4`), and `0x1C` relay/alarm control (`control/4`) across `Codec`, `Master`, `Slave`, `TcpServer`, and `ExDlt645`.
  - Expanded `ExDlt645.DataId` coverage for Table A.4 events (loss/under/over voltage/current, phase break, power reversal, overload, power-down records, programming/clear/clock/cover-open counters), Table A.5 parameters (with `:nn`, `:nnnn`, `:yymmddhhmm`, `:ddhh` formats), and Table A.6 freeze quantities (timed/instant/tariff/hourly/daily freeze timestamps and energy/demand/variable blocks).
- **Ergonomic Writes, Exception Bitmask Decoding & Active Target Routing**:
  - `ExDlt645.Master.write_data/5` now accepts native Elixir terms (numbers, lists, maps, `%Time{}`, etc.) and automatically encodes them via `ExDlt645.DataId.encode_value/2`, while still accepting pre-encoded binaries.
  - Added `ExDlt645.Codec.error_reasons/1` (and `ExDlt645.error_reasons/1`) to decode all active bits in the DL/T 645-2007 Table 2 1-byte ERR bitmask.
  - Added `:d_pid` option on `ExDlt645.Master.start_link/2` to route active-mode notifications to a specified process, and `ignore_echo: true` on `custom_request/3`.
  - Added IPv6 bracket URL parsing (`tcp://[::1]:port`) in `ExDlt645.Transport.Tcp` and `"localhost"` / IPv6 binding in `ExDlt645.TcpServer`.
- **Fuzzing & Stress Testing Harness**:
  - Added 4-phase protocol decoder/framer fuzzing script (`fuzz/fuzz_decoders.exs`) and performance/concurrency stress benchmark (`benchmarks/stress_test.exs`).

### Changed

- **Standard DL/T 645-2007 ERR Bitmask Alignment**:
  - Aligned `ExDlt645.Codec.error_reason/1` and `error_reasons/1` with DL/T 645-2007 Table 2 (`0x01` `:other_error`, `0x02` `:no_requested_data`, `0x04` `:password_error`, `0x08` `:cannot_change_baud`, `0x10` `:annual_time_zone_over`, `0x20` `:daily_time_period_over`, `0x40` `:tariff_over`).
  - `ExDlt645.Slave` and `ExDlt645.TcpServer` now return standard error code `0x02` (`:no_requested_data`) instead of `0x20` when a requested DI does not exist.
- **Table A.3 `0x028000xx` Data Identifiers Corrected to Standard**:
  - Corrected zero-line current to `0x02800001` (signed), meter temperature to `0x02800007` (signed), internal clock battery voltage to `0x02800008`, external battery voltage to `0x02800009`, and internal battery working time to `0x0280000A` (4-byte `:xxxxxxxx`), and added `0x02800003`..`0x02800006` (demand/power estimates).
- **Physics-Aware CT/PT Scaling (`ExDlt645.Master`)**:
  - `:ct` and `:pt` options now scale only physically matching DIs (voltage × PT, current including `0x02800001` × CT, energy/demand/power × CT × PT) and properly scale `:block` lists and demand maps; dimensionless or unrelated quantities (power factor, frequency, temperature, phase angle) are left unscaled. Explicit `:multiplier` continues to apply directly.
- **Standard Broadcast (`999999999999`) Semantics**:
  - Restricted `999999999999` broadcast acceptance in `ExDlt645.Slave` and `ExDlt645.TcpServer` strictly to no-reply broadcast commands (`0x08` sync time, `0x16` broadcast freeze), and updated `ExDlt645.Master.freeze/4` to dispatch without waiting for a reply when targeting `"999999999999"`.
- **DL/T 645 Serial Port Defaults**:
  - `ExDlt645.Master` and `ExDlt645.Slave` now default UART framing options to `data_bits: 8, parity: :even, stop_bits: 1` (overridable via `:uart_opts`).

### Fixed

- **Framer & Codec Hardening**:
  - Fixed a `MatchError` in `ExDlt645.Framer` when random stream noise contained a valid `0x68..0x68` header whose trailing end delimiter was not `0x16` (discovered via fuzzing).
  - Counted leading `0xFE` bytes before non-`0x68` noise in `Framer` `:noise_bytes` telemetry.
  - Enforced the 255-byte DL/T 645 payload limit in `ExDlt645.Codec.pack_frame/4` (raising `ArgumentError` on overflow), strict DI range validation in Tables A.1/A.2 (returning `{:error, :unknown_di}`), `weekday in 0..6` validation for `:yymmddww`, and accurate `0x11`/`0x12`/`0x14`/`0x15`/`0x08` frame parsing.
- **Transport, Concurrency & Server Resilience**:
  - Brought `ExDlt645.Transport.Virtual` to parity with `Transport.Tcp`: closing or terminating wakes pending readers with `{:error, :closed}`, closed reads return `{:error, :closed}`, concurrent reads return `{:error, :busy}`, dead readers are cleaned up via `Process.monitor`, re-opening detaches any prior bus, and `flush/2` cancels active framing timers.
  - Added per-client `rx_framing_timeout` (default `500` ms) self-healing to `ExDlt645.TcpServer`, monitored/cleaned up async `write_callback` workers via `spawn_monitor`, and made `ExDlt645.Slave` `write_callback` execution non-blocking and crash-isolated (`rescue` + `catch`).
  - Propagated `:max_preamble_bytes` from `Master` `:uart_opts` into passive/active `Framer` instances and stripped internal metadata keys (`:match_read`, `:ignore_echo`) from active-mode notifications.
  - Updated `ExDlt645.Telemetry` context normalization to accept keyword lists as well as maps, and enriched `:raw_frame` telemetry metadata on `ExDlt645.Slave` and `ExDlt645.TcpServer`.
  - Removed inaccurate DL/T 645-1997 claims from package description and documentation.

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

