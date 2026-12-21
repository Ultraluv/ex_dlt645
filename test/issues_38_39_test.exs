defmodule ExDlt645.Issues38To39Test do
  use ExUnit.Case, async: false

  alias ExDlt645.{BCD, Codec, DataId, Framer, Master, Slave, VirtualBus}

  defp start_bus do
    bus_name = :"issue38_39_bus_#{System.unique_integer([:positive])}"
    {:ok, _pid} = VirtualBus.start_link(name: bus_name)
    on_exit(fn -> if pid = Process.whereis(bus_name), do: GenServer.stop(pid) end)
    {bus_name, "virtual:#{bus_name}"}
  end

  defp fake_header(addr \\ "000000000001", ctrl \\ 0x91, len \\ 200) do
    <<0x68, BCD.encode_address(addr)::binary, 0x68, ctrl, len>>
  end

  # =========================================================================
  # ISSUE-38: Framer / Master / Slave resync & timeout recovery
  # =========================================================================

  test "ISSUE-38: Framer.frame_timeout rescues valid frames trapped behind fake L=200 header" do
    {:ok, state} = Framer.init([])
    {:ok, encoded} = DataId.encode_value(0x02010100, 220.5)
    valid = Codec.pack_read_response("000000000001", 0x02010100, encoded, preamble_count: 2)

    # Trapped behind fake L=200 header: remove_framing holds buffer waiting for 212 bytes
    {:in_frame, [], stalled} = Framer.remove_framing(fake_header() <> valid, state)
    assert byte_size(stalled.buffer) > 0

    # frame_timeout resyncs and rescues the valid frame
    {:ok, [rescued], empty} = Framer.frame_timeout(stalled)
    assert empty.buffer == <<>>
    assert {:ok, frame} = Codec.parse_frame(rescued)
    assert frame.func == 0x11
    assert frame.data_parsed == 220.5

    # Single truncated frame with no valid frame inside still returns {:partial, buf}
    truncated = <<0x68, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x68, 0x91, 0x08, 0x33>>
    {:in_frame, [], trunc_state} = Framer.remove_framing(truncated, state)

    assert {:ok, [{:partial, ^truncated}], %Framer{buffer: <<>>}} =
             Framer.frame_timeout(trunc_state)
  end

  test "ISSUE-38: Master passive and active modes rescue valid & error responses at deadline" do
    {bus, tty} = start_bus()
    :ok = VirtualBus.attach(bus, self())
    on_exit(fn -> VirtualBus.detach(bus, self()) end)

    {:ok, encoded} = DataId.encode_value(0x02010100, 220.5)
    valid_resp = Codec.pack_read_response("000000000001", 0x02010100, encoded)
    err_resp = Codec.pack_error_response("000000000001", 0x11, 0x20)

    # 1. Passive mode rescues valid response
    {:ok, passive} = Master.start_link(tty: tty, timeout: 120)
    on_exit(fn -> if Process.alive?(passive), do: Master.stop(passive) end)

    task1 = Task.async(fn -> Master.read_data(passive, "000000000001", 0x02010100) end)
    assert_receive {:virtual_bus_data, _, _req}, 500
    VirtualBus.broadcast(bus, self(), fake_header() <> valid_resp)
    assert {:ok, 220.5} = Task.await(task1, 1_000)

    # 2. Passive mode rescues meter error response
    task2 = Task.async(fn -> Master.read_data(passive, "000000000001", 0x02010100) end)
    assert_receive {:virtual_bus_data, _, _req}, 500
    VirtualBus.broadcast(bus, self(), fake_header() <> err_resp)
    assert {:error, {:meter_error, 0x20, _}} = Task.await(task2, 1_000)

    # 3. Active mode rescues valid response
    {:ok, active} = Master.start_link(tty: tty, active: true, timeout: 120)
    on_exit(fn -> if Process.alive?(active), do: Master.stop(active) end)

    assert :ok = Master.read_data(active, "000000000001", 0x02010100)
    assert_receive {:virtual_bus_data, _, _req}, 500
    VirtualBus.broadcast(bus, self(), fake_header() <> valid_resp)
    assert_receive {:ex_dlt645, _, {:ok, frame}}, 1_000
    assert frame.data_parsed == 220.5
  end

  test "ISSUE-38: Master does not prematurely discard legitimately fragmented responses" do
    {bus, tty} = start_bus()
    :ok = VirtualBus.attach(bus, self())
    on_exit(fn -> VirtualBus.detach(bus, self()) end)

    {:ok, encoded} = DataId.encode_value(0x02010100, 221.3)
    valid_resp = Codec.pack_read_response("000000000001", 0x02010100, encoded)
    <<p1::bytes-size(5), p2::bytes-size(7), p3::binary>> = valid_resp

    {:ok, master} = Master.start_link(tty: tty, timeout: 500)
    on_exit(fn -> if Process.alive?(master), do: Master.stop(master) end)

    task = Task.async(fn -> Master.read_data(master, "000000000001", 0x02010100) end)
    assert_receive {:virtual_bus_data, _, _req}, 500

    VirtualBus.broadcast(bus, self(), p1)
    Process.sleep(30)
    VirtualBus.broadcast(bus, self(), p2)
    Process.sleep(30)
    VirtualBus.broadcast(bus, self(), p3)

    assert {:ok, 221.3} = Task.await(task, 1_000)
  end

  test "ISSUE-38: Slave self-heals from fake L=200 header via rx_framing_timeout and replies to trapped request" do
    {bus, tty} = start_bus()

    {:ok, slave} =
      Slave.start_link(
        tty: tty,
        address: "000000000001",
        data: %{0x02010100 => 223.4},
        uart_opts: [rx_framing_timeout: 60]
      )

    on_exit(fn -> if Process.alive?(slave), do: Slave.stop(slave) end)

    {:ok, master} = Master.start_link(tty: tty, timeout: 800)
    on_exit(fn -> if Process.alive?(master), do: Master.stop(master) end)

    # Inject a fake L=200 header right before Master sends its real 0x11 read request
    VirtualBus.broadcast(bus, self(), fake_header("000000000001", 0x11, 200))
    assert {:ok, 223.4} = Master.read_data(master, "000000000001", 0x02010100)
  end

  # =========================================================================
  # ISSUE-39: Master response matching for non-read commands (RS-485 echo & crosstalk)
  # =========================================================================

  test "ISSUE-39: Master filters RS-485 echo frames on write_data, write_address, freeze, and read_address" do
    {bus, tty} = start_bus()
    :ok = VirtualBus.attach(bus, self())
    on_exit(fn -> VirtualBus.detach(bus, self()) end)

    test_pid = self()
    handler_id = "issue39-matching-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:ex_dlt645, :request, :matching],
      fn _event, meas, meta, _ -> send(test_pid, {:matching, meas, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, master} = Master.start_link(tty: tty, timeout: 150)
    on_exit(fn -> if Process.alive?(master), do: Master.stop(master) end)

    {:ok, encoded} = DataId.encode_value(0x02010100, 225.0)

    # 1. Echo-only on write_data must timeout (NOT falsely return :ok)
    t_echo_only =
      Task.async(fn ->
        Master.write_data(master, "000000000001", 0x02010100, encoded)
      end)

    assert_receive {:virtual_bus_data, _, req_echo}, 500
    VirtualBus.broadcast(bus, self(), req_echo)
    assert {:error, :timeout} = Task.await(t_echo_only, 1_000)
    assert_receive {:matching, %{direction: 1}, %{func: 0x14}}, 500

    # 2. Echo + real reply on write_data succeeds
    t_write =
      Task.async(fn ->
        Master.write_data(master, "000000000001", 0x02010100, encoded)
      end)

    assert_receive {:virtual_bus_data, _, req_w}, 500
    real_write_ack = Codec.pack_frame("000000000001", 0x94, <<>>)
    VirtualBus.broadcast(bus, self(), req_w <> real_write_ack)
    assert :ok = Task.await(t_write, 1_000)
    assert_receive {:matching, %{direction: 1}, %{func: 0x14}}, 500

    # 3. Echo + real reply on write_address (reply carries new address)
    t_waddr =
      Task.async(fn ->
        Master.write_address(master, "000000000001", "000000000099")
      end)

    assert_receive {:virtual_bus_data, _, req_wa}, 500
    real_wa_ack = Codec.pack_frame("000000000099", 0x95, <<>>)
    VirtualBus.broadcast(bus, self(), req_wa <> real_wa_ack)
    assert :ok = Task.await(t_waddr, 1_000)
    assert_receive {:matching, %{direction: 1}, %{func: 0x15}}, 500

    # 4. Echo + real reply on freeze
    t_freeze =
      Task.async(fn ->
        Master.freeze(master, "000000000001", <<0x99, 0x99, 0x99, 0x99>>)
      end)

    assert_receive {:virtual_bus_data, _, req_frz}, 500
    real_frz_ack = Codec.pack_frame("000000000001", 0x96, <<>>)
    VirtualBus.broadcast(bus, self(), req_frz <> real_frz_ack)
    assert :ok = Task.await(t_freeze, 1_000)
    assert_receive {:matching, %{direction: 1}, %{func: 0x16}}, 500

    # 5. Echo + real reply on read_address
    t_raddr = Task.async(fn -> Master.read_address(master) end)
    assert_receive {:virtual_bus_data, _, req_ra}, 500
    real_ra_resp = Codec.pack_read_address_response("000000000077")
    VirtualBus.broadcast(bus, self(), req_ra <> real_ra_resp)
    assert {:ok, "000000000077"} = Task.await(t_raddr, 1_000)
    assert_receive {:matching, %{direction: 1}, %{func: 0x13}}, 500
  end

  test "ISSUE-39: Master filters wrong-address and wrong-function crosstalk frames on write_data" do
    {bus, tty} = start_bus()
    :ok = VirtualBus.attach(bus, self())
    on_exit(fn -> VirtualBus.detach(bus, self()) end)

    test_pid = self()
    handler_id = "issue39-crosstalk-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:ex_dlt645, :request, :matching],
      fn _event, meas, meta, _ -> send(test_pid, {:matching, meas, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, master} = Master.start_link(tty: tty, timeout: 300)
    on_exit(fn -> if Process.alive?(master), do: Master.stop(master) end)

    {:ok, encoded} = DataId.encode_value(0x02010100, 225.0)

    task =
      Task.async(fn ->
        Master.write_data(master, "000000000001", 0x02010100, encoded)
      end)

    assert_receive {:virtual_bus_data, _, _req}, 500

    wrong_meter = Codec.pack_frame("000000000002", 0x94, <<>>)
    wrong_func = Codec.pack_read_response("000000000001", 0x02010100, encoded)
    right_ack = Codec.pack_frame("000000000001", 0x94, <<>>)

    VirtualBus.broadcast(bus, self(), wrong_meter <> wrong_func <> right_ack)
    assert :ok = Task.await(task, 1_000)

    assert_receive {:matching, %{address: 1, function: 1}, %{func: 0x14}}, 500
  end
end
