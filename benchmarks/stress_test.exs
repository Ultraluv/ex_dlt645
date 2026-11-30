# Performance & Concurrency Stress Test for ex_dlt645
# Run with: mix run benchmarks/stress_test.exs

alias ExDlt645.{Codec, Framer, Master, Slave, VirtualBus}

IO.puts("============================================================")
IO.puts("           ex_dlt645 Performance & Stress Test              ")
IO.puts("============================================================\n")

# ------------------------------------------------------------------
# 1. Pure Codec Pack + Parse Throughput
# ------------------------------------------------------------------
codec_iters = 100_000
addr = "123456789012"
di = 0x00010000
val_bytes = <<0x56, 0x34, 0x12, 0x00>>

{pack_us, sample_resp} =
  :timer.tc(fn ->
    Enum.reduce(1..codec_iters, nil, fn _, _ ->
      Codec.pack_read_response(addr, di, val_bytes, preamble_count: 4)
    end)
  end)

{parse_us, _} =
  :timer.tc(fn ->
    for _ <- 1..codec_iters do
      {:ok, _} = Codec.parse_frame(sample_resp)
    end
  end)

pack_ops = round(codec_iters / (pack_us / 1_000_000))
parse_ops = round(codec_iters / (parse_us / 1_000_000))

IO.puts("[1] Codec Throughput (#{codec_iters} iterations)")
IO.puts("    pack_read_response : #{pack_ops} frames/sec (#{Float.round(pack_us / 1000, 1)} ms)")
IO.puts("    parse_frame        : #{parse_ops} frames/sec (#{Float.round(parse_us / 1000, 1)} ms)\n")

# ------------------------------------------------------------------
# 2. Streaming Framer Coalesced + Noisy Throughput
# ------------------------------------------------------------------
framer_frames = 20_000
noise = <<0xAA, 0xBB, 0xCC>>
stream_blob = :binary.copy(noise <> sample_resp, framer_frames)

{framer_us, extracted_count} =
  :timer.tc(fn ->
    {:ok, state} = Framer.init([])
    {:ok, frames, _new_state} = Framer.remove_framing(stream_blob, state)
    length(frames)
  end)

if extracted_count != framer_frames do
  raise "Framer mismatch: expected #{framer_frames}, got #{extracted_count}"
end

framer_ops = round(framer_frames / (framer_us / 1_000_000))
mb_per_sec = Float.round(byte_size(stream_blob) / (1024 * 1024) / (framer_us / 1_000_000), 2)

IO.puts("[2] Streaming Framer Throughput (#{framer_frames} noisy frames)")
IO.puts("    remove_framing     : #{framer_ops} frames/sec (#{mb_per_sec} MB/s, #{Float.round(framer_us / 1000, 1)} ms)\n")

# ------------------------------------------------------------------
# 3. Single-Bus End-to-End Master <-> 10 Slaves Polling Stress
# ------------------------------------------------------------------
bus_multi = :stress_multi_slave_bus
{:ok, bus_pid} = VirtualBus.start_link(name: bus_multi)

slave_addrs =
  for i <- 1..10 do
    "20260000" <> String.pad_leading(Integer.to_string(i), 4, "0")
  end

slaves =
  for {s_addr, idx} <- Enum.with_index(slave_addrs, 1) do
    {:ok, pid} =
      Slave.start_link(
        address: s_addr,
        tty: "virtual",
        uart_opts: [virtual_bus: bus_multi],
        data: %{
          0x00010000 => Float.round(idx * 100.25, 2),
          0x02010100 => Float.round(220.0 + idx * 0.1, 1)
        }
      )

    pid
  end

{:ok, master} =
  Master.start_link(
    tty: "virtual",
    uart_opts: [virtual_bus: bus_multi],
    timeout: 2_000
  )

poll_iters = 2_000

{poll_us, latencies} =
  :timer.tc(fn ->
    for i <- 1..poll_iters do
      idx = rem(i - 1, 10)
      target = Enum.at(slave_addrs, idx)
      t0 = System.monotonic_time(:microsecond)
      {:ok, val} = ExDlt645.read_data(master, target, 0x00010000)
      expected = Float.round((idx + 1) * 100.25, 2)
      if val != expected, do: raise("Value mismatch for #{target}: #{val} != #{expected}")
      System.monotonic_time(:microsecond) - t0
    end
  end)

sorted_lat = Enum.sort(latencies)
p50 = Enum.at(sorted_lat, div(poll_iters * 50, 100))
p95 = Enum.at(sorted_lat, div(poll_iters * 95, 100))
p99 = Enum.at(sorted_lat, div(poll_iters * 99, 100))
poll_rps = round(poll_iters / (poll_us / 1_000_000))

IO.puts("[3] Single-Bus 1 Master <-> 10 Slaves End-to-End Polling (#{poll_iters} requests)")
IO.puts("    Throughput         : #{poll_rps} req/sec (#{Float.round(poll_us / 1000, 1)} ms)")
IO.puts("    Latency            : P50=#{p50}µs | P95=#{p95}µs | P99=#{p99}µs\n")

Master.stop(master)
Enum.each(slaves, &Slave.stop/1)
GenServer.stop(bus_pid)

# ------------------------------------------------------------------
# 4. Parallel Multi-Channel Stress (16 Buses x 500 Requests = 8,000 reqs)
# ------------------------------------------------------------------
channels = 16
reqs_per_channel = 500
total_parallel_reqs = channels * reqs_per_channel

{par_us, _} =
  :timer.tc(fn ->
    1..channels
    |> Task.async_stream(
      fn ch ->
        b_name = :"stress_parallel_bus_#{ch}"
        {:ok, b_pid} = VirtualBus.start_link(name: b_name)
        s_addr = "30000000" <> String.pad_leading(Integer.to_string(ch), 4, "0")

        {:ok, s_pid} =
          Slave.start_link(
            address: s_addr,
            tty: "virtual",
            uart_opts: [virtual_bus: b_name],
            data: %{0x02010100 => 220.5}
          )

        {:ok, m_pid} =
          Master.start_link(
            tty: "virtual",
            uart_opts: [virtual_bus: b_name],
            timeout: 2_000
          )

        for _ <- 1..reqs_per_channel do
          {:ok, 220.5} = ExDlt645.read_data(m_pid, s_addr, 0x02010100)
        end

        Master.stop(m_pid)
        Slave.stop(s_pid)
        GenServer.stop(b_pid)
        :ok
      end,
      max_concurrency: channels,
      timeout: 30_000
    )
    |> Enum.each(fn {:ok, :ok} -> :ok end)
  end)

par_rps = round(total_parallel_reqs / (par_us / 1_000_000))

IO.puts("[4] Parallel Multi-Channel Stress (#{channels} concurrent channels x #{reqs_per_channel} reqs = #{total_parallel_reqs} reqs)")
IO.puts("    Aggregate          : #{par_rps} req/sec (#{Float.round(par_us / 1000, 1)} ms)\n")

# ------------------------------------------------------------------
# 5. Active-Mode Concurrent :busy Guard Stress
# ------------------------------------------------------------------
bus_busy = :stress_busy_bus
{:ok, b_busy_pid} = VirtualBus.start_link(name: bus_busy)

{:ok, s_busy} =
  Slave.start_link(address: addr, tty: "virtual", uart_opts: [virtual_bus: bus_busy])

{:ok, m_busy} =
  Master.start_link(tty: "virtual", active: true, uart_opts: [virtual_bus: bus_busy])

busy_results =
  1..50
  |> Task.async_stream(
    fn _ -> ExDlt645.read_data(m_busy, addr, 0x00010000) end,
    max_concurrency: 50
  )
  |> Enum.map(fn {:ok, res} -> res end)

ok_count = Enum.count(busy_results, &(&1 == :ok))
busy_count = Enum.count(busy_results, &(&1 == {:error, :busy}))
other_count = length(busy_results) - ok_count - busy_count

if other_count != 0 do
  raise "Unexpected results under concurrent active load: #{inspect(busy_results)}"
end

Master.stop(m_busy)
Slave.stop(s_busy)
GenServer.stop(b_busy_pid)

IO.puts("[5] Active-Mode Concurrent :busy Guard (50 simultaneous callers)")
IO.puts("    Accepted (:ok)     : #{ok_count}")
IO.puts("    Protected (:busy)  : #{busy_count}")
IO.puts("    Errors/Crashes     : #{other_count}")
IO.puts("\nAll stress tests passed cleanly!")
