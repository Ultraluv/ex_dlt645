defmodule ExDlt645.TelemetryTest do
  use ExUnit.Case, async: false

  alias ExDlt645.{Codec, Framer, Master, Slave}
  alias ExDlt645.Transport.Virtual

  @address "123456789012"
  @di 0x02010100

  defmodule FaultTransport do
    def start_link, do: Agent.start_link(fn -> %{open: {:error, :enoent}} end)
    def open(pid, _target, _opts), do: result(pid, :open, :ok)
    def flush(pid), do: result(pid, :flush, :ok)
    def write(pid, _bytes), do: result(pid, :write, :ok)
    def read(pid, _timeout), do: result(pid, :read, {:ok, <<>>})
    def close(_pid), do: :ok
    def stop(pid), do: Agent.stop(pid)
    defp result(pid, key, default), do: Agent.get(pid, &Map.get(&1, key, default))
  end

  setup do
    id = make_ref()

    events =
      Enum.map(
        [
          [:raw_frame],
          [:request, :start],
          [:request, :stop],
          [:request, :matching],
          [:link, :lifecycle],
          [:frame, :decode],
          [:framer, :discard],
          [:slave, :service]
        ],
        &[:ex_dlt645 | &1]
      )

    :ok = :telemetry.attach_many(id, events, &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    %{id: id}
  end

  def forward(event, measurements, metadata, pid), do: send(pid, {event, measurements, metadata})

  test "reports lifecycle and distinguishes rejection, flush, write and read failures", %{id: id} do
    master = start_supervised!({Master, [tty: "test", transport: FaultTransport, master_id: id]})

    assert_receive {[:ex_dlt645, :link, :lifecycle], %{duration: duration},
                    %{master_id: ^id, trigger: :initial_open, result: :error, reason: :enoent}}

    assert duration >= 0
    assert {:error, :closed} = Master.read_data(master, @address, @di)
    assert_terminal(id, :admission, :closed)

    transport = Master.state(master).uart_pid
    Agent.update(transport, fn _ -> %{flush: {:error, :eio}} end)
    assert :ok = Master.open(master)

    assert_receive {[:ex_dlt645, :link, :lifecycle], _,
                    %{master_id: ^id, trigger: :reopen, result: :ok}}

    assert {:error, :eio} = Master.read_data(master, @address, @di)
    assert_terminal(id, :flush, :eio)

    Agent.update(transport, fn _ -> %{write: {:error, :epipe}} end)
    assert {:error, :epipe} = Master.read_data(master, @address, @di)
    assert_terminal(id, :write, :epipe)

    Agent.update(transport, fn _ -> %{read: {:error, :enodev}} end)
    assert {:error, :enodev} = Master.read_data(master, @address, @di)
    assert_terminal(id, :transport_read, :enodev)

    assert :ok = Master.close(master)
    assert_receive {[:ex_dlt645, :link, :lifecycle], _, %{master_id: ^id, trigger: :local_close}}
  end

  test "wire capture is opt-in and redacts a write request", %{id: id} do
    {master, wire} = virtual_pair(id)
    write = Codec.pack_write_request(@address, @di, <<9>>, <<1, 2, 3, 4>>, <<5, 6, 7, 8>>)

    run_write = fn ->
      pending = Task.async(fn -> Master.custom_request(master, write, timeout: 500) end)
      assert {:ok, _} = Virtual.read(wire, 500)
      assert :ok = Virtual.write(wire, Codec.pack_error_response(@address, 0x14, 2))
      assert {:error, {:meter_error, 2, _}} = Task.await(pending)
    end

    run_write.()
    refute_receive {[:ex_dlt645, :raw_frame], _, _}

    ExDlt645.Telemetry.set_raw_frame_owner(self())
    on_exit(fn -> ExDlt645.Telemetry.set_raw_frame_owner(nil) end)
    run_write.()

    assert_receive {[:ex_dlt645, :raw_frame], %{byte_size: size},
                    %{
                      master_id: ^id,
                      direction: :tx,
                      transport: :virtual,
                      bytes: :redacted,
                      redacted?: true
                    }}

    assert size == byte_size(write)

    assert_receive {[:ex_dlt645, :raw_frame], _,
                    %{master_id: ^id, direction: :rx, redacted?: true}}
  end

  test "successful reply reports skipped address and DI", %{id: id} do
    {master, wire} = virtual_pair(id)
    pending = Task.async(fn -> Master.read_data(master, @address, "02010100") end)
    assert {:ok, request} = Virtual.read(wire, 500)
    assert byte_size(request) > 0

    wrong_address = Codec.pack_error_response("123456789013", 0x11, 2)
    wrong_di = Codec.pack_read_response(@address, 0x00010000, <<0, 0, 0, 0>>)
    response = Codec.pack_read_response(@address, @di, <<0, 0x22>>)
    assert :ok = Virtual.write(wire, wrong_address <> wrong_di <> response)
    assert {:ok, 220.0} = Task.await(pending)

    assert_receive {[:ex_dlt645, :request, :start], _,
                    %{master_id: ^id, request_id: ref, normalized_di: @di}}

    assert_receive {[:ex_dlt645, :request, :matching],
                    %{address: 1, di: 1, direction: 0, function: 0}, %{request_id: ^ref}}

    assert_receive {[:ex_dlt645, :request, :stop],
                    %{reply_wait_duration: _, write_duration: _, queue_duration: _},
                    %{request_id: ^ref, result: :ok, outcome: :reply_received}}
  end

  test "wrong frames and bus silence both time out with distinct observations", %{id: id} do
    {master, wire} = virtual_pair(id)
    pending = Task.async(fn -> Master.read_data(master, @address, @di, timeout: 150) end)
    assert {:ok, _} = Virtual.read(wire, 500)
    assert :ok = Virtual.write(wire, Codec.pack_read_request(@address, @di))
    assert {:error, :timeout} = Task.await(pending)
    wrong = assert_terminal(id, :wait_timeout, :timeout)

    assert_receive {[:ex_dlt645, :request, :matching], %{direction: 1, rx_bytes: bytes},
                    %{request_id: ^wrong}}

    assert bytes > 0

    assert {:error, :timeout} = Master.read_data(master, @address, @di, timeout: 20)
    silent = assert_terminal(id, :wait_timeout, :timeout)

    assert_receive {[:ex_dlt645, :request, :matching], %{direction: 0, rx_bytes: 0},
                    %{request_id: ^silent}}
  end

  test "rejects busy and ends an interrupted active request once", %{id: id} do
    {:ok, master} = Master.start_link(tty: virtual_tty(), active: true, master_id: id)
    assert :ok = Master.read_data(master, @address, @di)
    assert_receive {[:ex_dlt645, :request, :start], _, %{master_id: ^id, request_id: pending}}

    assert {:error, :busy} = Master.sync_time(master, ~N[2026-12-02 00:00:00])
    assert_terminal(id, :admission, :busy)
    assert :ok = Master.close(master)
    assert_receive {:ex_dlt645, _, {:error, {:task_interrupted, :local_close}}}

    assert_receive {[:ex_dlt645, :request, :stop], _,
                    %{request_id: ^pending, stage: :interrupted}}

    refute_receive {[:ex_dlt645, :request, :stop], _, %{request_id: ^pending}}, 30

    assert :ok = Master.open(master)
    assert :ok = Master.sync_time(master, ~N[2026-12-02 00:00:00])

    assert_receive {[:ex_dlt645, :request, :stop], measurements,
                    %{master_id: ^id, result: :ok, outcome: :broadcast_written}}

    refute Map.has_key?(measurements, :reply_wait_duration)
  end

  test "reports invalid BCD, short values and unknown DI without raw data", %{id: id} do
    meta = %{master_id: id}

    assert {:error, :invalid_bcd} =
             Codec.parse_frame(Codec.pack_read_response(@address, @di, <<0xFF, 0>>), meta)

    assert_receive {[:ex_dlt645, :frame, :decode], _,
                    %{master_id: ^id, decode_status: :error, reason: :invalid_bcd}}

    assert {:ok, _} = Codec.parse_frame(Codec.pack_read_response(@address, @di, <<0>>), meta)

    assert_receive {[:ex_dlt645, :frame, :decode], _,
                    %{master_id: ^id, decode_status: :error, reason: :short_value}}

    di = 0xFE000000

    assert {:ok, %{data_parsed: <<0xFF>>}} =
             Codec.parse_frame(Codec.pack_read_response(@address, di, <<0xFF>>), meta)

    assert_receive {[:ex_dlt645, :frame, :decode], _,
                    %{
                      master_id: ^id,
                      decode_status: :unknown_di,
                      value_kind: :binary,
                      frame_di: ^di
                    } = event}

    refute Map.has_key?(event, :data)
  end

  test "framer aggregates bad checksum, end delimiter, noise and incomplete frames", %{id: id} do
    {:ok, framer} = Framer.init(telemetry: %{master_id: id})
    clean = Codec.pack_read_address_request(preamble_count: 0)
    body_length = byte_size(clean) - 2
    <<body::bytes-size(^body_length), checksum, 0x16>> = clean
    bad_checksum = <<body::binary, Bitwise.bxor(checksum, 1), 0x16>>
    bad_end = <<body::binary, checksum, 0x15>>

    assert {:ok, [^clean], framer} =
             Framer.remove_framing(<<0x00>> <> bad_checksum <> bad_end <> clean, framer)

    assert_receive {[:ex_dlt645, :framer, :discard],
                    %{
                      bad_checksum: checksum_count,
                      bad_end_delimiter: end_count,
                      noise_bytes: noise
                    }, %{master_id: ^id}}

    assert noise > 0 and checksum_count > 0 and end_count > 0
    assert {:in_frame, [], framer} = Framer.remove_framing(<<0x68>>, framer)
    assert {:ok, [{:partial, <<0x68>>}], _} = Framer.frame_timeout(framer)

    assert_receive {[:ex_dlt645, :framer, :discard],
                    %{partial_timeout: 1, partial_timeout_bytes: 1}, %{master_id: ^id}}

    Framer.flush(:receive, framer)
    assert_receive {[:ex_dlt645, :framer, :discard], %{flush_bytes: 1}, %{master_id: ^id}}
  end

  test "slave service distinguishes exception responses and broadcasts", %{id: id} do
    tty = virtual_tty()
    slave = start_supervised!({Slave, [tty: tty, address: @address]})
    master = start_supervised!({Master, [tty: tty, master_id: id]})
    unknown = 0xFE000000

    assert {:error, {:meter_error, 0x02, :no_requested_data}} =
             Master.read_data(master, @address, unknown)

    assert_receive {[:ex_dlt645, :slave, :service], _,
                    %{
                      slave_pid: ^slave,
                      di: ^unknown,
                      result: :unknown_di,
                      meter_error_code: 0x02,
                      write_result: :ok
                    }}

    assert_receive {[:ex_dlt645, :request, :stop], _,
                    %{master_id: ^id, stage: :meter, reason: {:meter_error, 0x02, _}}}

    assert :ok = Master.sync_time(master, ~N[2026-12-02 00:00:00])

    assert_receive {[:ex_dlt645, :slave, :service], _,
                    %{slave_pid: ^slave, result: :broadcast, responded: false}}
  end

  defp assert_terminal(id, stage, reason) do
    assert_receive {[:ex_dlt645, :request, :start], _, %{master_id: ^id, request_id: ref}}

    assert_receive {[:ex_dlt645, :request, :stop], _,
                    %{request_id: ^ref, stage: ^stage, reason: ^reason}}

    ref
  end

  defp virtual_pair(id) do
    tty = virtual_tty()
    wire = start_supervised!({Virtual, []})
    :ok = Virtual.open(wire, tty, [])
    master = start_supervised!({Master, [tty: tty, timeout: 1000, master_id: id]})
    {master, wire}
  end

  defp virtual_tty, do: "virtual:telemetry_#{System.unique_integer([:positive])}"
end
