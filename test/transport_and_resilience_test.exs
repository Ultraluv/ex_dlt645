defmodule ExDlt645.TransportAndResilienceTest do
  use ExUnit.Case, async: false

  alias ExDlt645.{BCD, Codec, Framer, Master, Slave, TcpServer, Telemetry, VirtualBus}
  alias ExDlt645.Transport.Virtual

  describe "Transport.Virtual resilience (parity with Transport.Tcp)" do
    test "close/1 immediately wakes a blocked read/2 with {:error, :closed}" do
      tty = "virtual:close_wake_#{System.unique_integer([:positive])}"
      {:ok, v} = Virtual.start_link()
      on_exit(fn -> if Process.alive?(v), do: Virtual.stop(v) end)

      assert :ok = Virtual.open(v, tty, [])
      reader = Task.async(fn -> Virtual.read(v, 5_000) end)

      # Wait until waiting_reader is registered
      Enum.reduce_while(1..50, nil, fn _, _ ->
        if :sys.get_state(v).waiting_reader,
          do: {:halt, :ok},
          else:
            (
              Process.sleep(5)
              {:cont, nil}
            )
      end)

      assert :ok = Virtual.close(v)
      assert {:ok, {:error, :closed}} = Task.yield(reader, 500)
      # Subsequent read on closed virtual transport returns {:error, :closed} immediately
      assert {:error, :closed} = Virtual.read(v, 5_000)
    end

    test "rejects concurrent read/2 with {:error, :busy} and cleans up dead reader via monitor" do
      tty = "virtual:busy_mon_#{System.unique_integer([:positive])}"
      {:ok, v} = Virtual.start_link()
      on_exit(fn -> if Process.alive?(v), do: Virtual.stop(v) end)
      assert :ok = Virtual.open(v, tty, [])

      reader = spawn(fn -> Virtual.read(v, 5_000) end)

      Enum.reduce_while(1..50, nil, fn _, _ ->
        if :sys.get_state(v).waiting_reader,
          do: {:halt, :ok},
          else:
            (
              Process.sleep(5)
              {:cont, nil}
            )
      end)

      assert {:error, :busy} = Virtual.read(v, 100)

      # Kill first reader; Transport.Virtual must clear waiting_reader via monitor
      Process.exit(reader, :kill)

      Enum.reduce_while(1..50, nil, fn _, _ ->
        if :sys.get_state(v).waiting_reader == nil,
          do: {:halt, :ok},
          else:
            (
              Process.sleep(5)
              {:cont, nil}
            )
      end)

      assert :sys.get_state(v).waiting_reader == nil
    end

    test "re-opening on a different virtual bus detaches from the old bus" do
      b1 = :"reopen_bus1_#{System.unique_integer([:positive])}"
      b2 = :"reopen_bus2_#{System.unique_integer([:positive])}"
      {:ok, p1} = VirtualBus.start_link(name: b1)
      {:ok, p2} = VirtualBus.start_link(name: b2)
      {:ok, v} = Virtual.start_link()

      on_exit(fn ->
        if Process.alive?(v), do: Virtual.stop(v)
        if Process.alive?(p1), do: GenServer.stop(p1)
        if Process.alive?(p2), do: GenServer.stop(p2)
      end)

      assert :ok = Virtual.open(v, "virtual:#{b1}", [])
      assert v in VirtualBus.peers(b1)

      assert :ok = Virtual.open(v, "virtual:#{b2}", [])
      refute v in VirtualBus.peers(b1)
      assert v in VirtualBus.peers(b2)
    end
  end

  describe "TcpServer framing timeout self-healing & host resolution" do
    test "TcpServer rescues a valid request trapped behind a fake L=200 header via rx_framing_timeout" do
      {:ok, server} =
        TcpServer.start_link(
          host: "localhost",
          port: 0,
          address: "000000000001",
          rx_framing_timeout: 60,
          data: %{0x02010100 => 224.8}
        )

      on_exit(fn -> if Process.alive?(server), do: TcpServer.stop(server) end)
      %{port: port} = TcpServer.state(server)

      {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1_000)
      on_exit(fn -> :gen_tcp.close(sock) end)

      fake_header = <<0x68, BCD.encode_address("000000000001")::binary, 0x68, 0x11, 200>>
      real_req = Codec.pack_read_request("000000000001", 0x02010100)
      assert :ok = :gen_tcp.send(sock, fake_header <> real_req)

      assert {:ok, reply} = :gen_tcp.recv(sock, 0, 1_000)
      assert {:ok, frame} = Codec.parse_frame(reply)
      assert frame.data_parsed == 224.8
    end
  end

  describe "Slave async write_callback resilience" do
    test "Slave executes slow write_callback asynchronously and survives throw/exit in callback" do
      tty = "virtual:slave_async_cb_#{System.unique_integer([:positive])}"
      parent = self()

      {:ok, slave} =
        Slave.start_link(
          tty: tty,
          address: "000000000010",
          write_mode: :callback,
          write_callback: fn req ->
            case req.value do
              231.0 ->
                send(parent, :slow_cb_started)
                Process.sleep(250)
                {:ok, 231.0}

              232.0 ->
                throw(:boom)

              _ ->
                exit(:crash)
            end
          end
        )

      {:ok, master} = Master.start_link(tty: tty, timeout: 1_500)

      on_exit(fn ->
        if Process.alive?(master), do: Master.stop(master)
        if Process.alive?(slave), do: Slave.stop(slave)
      end)

      # 1. Slow callback does not block Slave.get_value / Slave.set_values
      w_task = Task.async(fn -> Master.write_data(master, "000000000010", 0x02010100, 231.0) end)
      assert_receive :slow_cb_started, 500
      t0 = System.monotonic_time(:millisecond)
      assert :ok = Slave.set_values(slave, %{0x02020100 => 4.5})
      assert {:ok, 4.5} = Slave.get_value(slave, 0x02020100)
      assert System.monotonic_time(:millisecond) - t0 < 150
      assert :ok = Task.await(w_task, 1_500)
      assert {:ok, 231.0} = Slave.get_value(slave, 0x02010100)

      # 2. throw/1 and exit/1 in callback return error 0x01 and do not crash Slave
      assert {:error, {:meter_error, 0x01, :other_error}} =
               Master.write_data(master, "000000000010", 0x02010100, 232.0)

      assert {:error, {:meter_error, 0x01, :other_error}} =
               Master.write_data(master, "000000000010", 0x02010100, 233.0)

      assert Process.alive?(slave)
    end
  end

  describe "Telemetry keyword context, Master :d_pid, custom_request ignore_echo, Framer noise count" do
    test "Telemetry.normalize_context accepts keyword lists" do
      assert %{channel_id: "ch1", retries: 3} =
               Telemetry.normalize_context(channel_id: "ch1", retries: 3)
    end

    test "Master delivers active notifications to configured :d_pid" do
      tty = "virtual:dpid_#{System.unique_integer([:positive])}"
      parent = self()

      receiver =
        spawn_link(fn ->
          receive do
            msg -> send(parent, {:forwarded, msg})
          end
        end)

      {:ok, slave} = Slave.start_link(tty: tty, address: "000000000020")
      {:ok, master} = Master.start_link(tty: tty, active: true, d_pid: receiver, timeout: 1_000)

      on_exit(fn ->
        if Process.alive?(master), do: Master.stop(master)
        if Process.alive?(slave), do: Slave.stop(slave)
      end)

      assert :ok = Master.read_data(master, "000000000020", 0x02010100)

      assert_receive {:forwarded,
                      {:ex_dlt645, %{func: 0x11, address: "000000000020"} = meta,
                       {:ok, %{data_parsed: 220.0}}}},
                     1_000

      refute Map.has_key?(meta, :match_read)
    end

    test "Master.custom_request with ignore_echo: true skips master_to_slave echo frame" do
      bus_name = :"custom_echo_#{System.unique_integer([:positive])}"
      {:ok, bus} = VirtualBus.start_link(name: bus_name)
      :ok = VirtualBus.attach(bus, self())

      {:ok, master} = Master.start_link(tty: "virtual:#{bus_name}", timeout: 500)

      on_exit(fn ->
        VirtualBus.detach(bus, self())
        if Process.alive?(master), do: Master.stop(master)
        if Process.alive?(bus), do: GenServer.stop(bus)
      end)

      req = Codec.pack_read_request("000000000001", 0x02010100)
      reply = Codec.pack_read_response("000000000001", 0x02010100, <<0x00, 0x22>>)

      task = Task.async(fn -> Master.custom_request(master, req, ignore_echo: true) end)
      assert_receive {:virtual_bus_data, _, ^req}, 500
      VirtualBus.broadcast(bus, self(), req <> reply)

      assert {:ok, frame} = Task.await(task, 1_000)
      assert frame.dir == :slave_to_master
      assert frame.data_parsed == 220.0
    end

    test "Framer counts discarded 0xFE bytes followed by non-0x68 noise" do
      id = make_ref()
      parent = self()

      :ok =
        :telemetry.attach(
          id,
          [:ex_dlt645, :framer, :discard],
          fn _ev, meas, meta, _ -> send(parent, {:discard, meas, meta}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(id) end)

      {:ok, framer} = Framer.init(telemetry: %{id: id})
      {:in_frame, [], _} = Framer.remove_framing(<<0xFE, 0xFE, 0x99>>, framer)
      assert_receive {:discard, %{noise_bytes: 3}, %{id: ^id}}
    end
  end
end
