defmodule ExDlt645.SlaveAndTcpEnhancementsTest do
  use ExUnit.Case, async: false

  alias ExDlt645.{Codec, DataId, Master, Slave, TcpServer, Telemetry}

  @doc false
  def handle_telemetry(event, measurements, metadata, parent) do
    send(parent, {:telemetry_event, event, measurements, metadata})
  end

  defp attach_telemetry(events) do
    handler_id = "test-handler-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        events,
        &__MODULE__.handle_telemetry/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    handler_id
  end

  defp collect_events(acc \\ []) do
    receive do
      {:telemetry_event, event, measurements, metadata} ->
        collect_events([{event, measurements, metadata} | acc])
    after
      50 ->
        Enum.reverse(acc)
    end
  end

  defp safe_stop(mod, pid) do
    if Process.alive?(pid), do: mod.stop(pid)
  end

  defp unique_bus(prefix), do: "virtual:#{prefix}_#{System.unique_integer([:positive])}"

  describe "ISSUE-08: Slave telemetry_context propagation" do
    test "propagates telemetry_context to lifecycle, decode, service, and framer events without overwriting native keys" do
      attach_telemetry([
        [:ex_dlt645, :link, :lifecycle],
        [:ex_dlt645, :frame, :decode],
        [:ex_dlt645, :slave, :service],
        [:ex_dlt645, :framer, :discard]
      ])

      bus = unique_bus("issue08")

      {:ok, slave} =
        Slave.start_link(
          tty: bus,
          address: "000000000008",
          telemetry_context: %{
            channel_id: "dlt_north_1",
            result: :spoofed,
            role: :spoofed,
            transport: :spoofed
          }
        )

      {:ok, master} = Master.start_link(tty: bus)

      on_exit(fn ->
        safe_stop(Master, master)
        safe_stop(Slave, slave)
      end)

      assert {:ok, 220.0} = Master.read_data(master, "000000000008", 0x02010100)
      Slave.stop(slave)

      events = collect_events()

      lifecycle_events =
        Enum.filter(events, fn {ev, _m, meta} ->
          ev == [:ex_dlt645, :link, :lifecycle] and meta.role == :slave
        end)

      assert Enum.any?(lifecycle_events, fn {_ev, _m, meta} ->
               meta.trigger == :initial_open and
                 meta.channel_id == "dlt_north_1" and
                 meta.result == :ok and
                 meta.transport == :virtual
             end)

      assert Enum.any?(lifecycle_events, fn {_ev, _m, meta} ->
               meta.trigger == :shutdown and
                 meta.channel_id == "dlt_north_1" and
                 meta.result == :ok
             end)

      decode_events =
        Enum.filter(events, fn {ev, _m, meta} ->
          ev == [:ex_dlt645, :frame, :decode] and meta.role == :slave
        end)

      assert Enum.any?(decode_events, fn {_ev, _m, meta} ->
               meta.channel_id == "dlt_north_1" and
                 meta.decode_status == :ok and
                 meta.transport == :virtual
             end)

      service_events =
        Enum.filter(events, fn {ev, _m, _meta} ->
          ev == [:ex_dlt645, :slave, :service]
        end)

      assert Enum.any?(service_events, fn {_ev, _m, meta} ->
               meta.channel_id == "dlt_north_1" and
                 meta.result == :ok and
                 meta.role == :slave and
                 meta.transport == :virtual
             end)
    end
  end

  describe "ISSUE-09: Slave security and write hooks" do
    test "allow_write_address: false rejects 0x15 with error 0x04 and preserves address" do
      bus = unique_bus("issue09_addr")

      {:ok, slave} =
        Slave.start_link(tty: bus, address: "000000000011", allow_write_address: false)

      {:ok, master} = Master.start_link(tty: bus)

      on_exit(fn ->
        safe_stop(Master, master)
        safe_stop(Slave, slave)
      end)

      assert {:error, {:meter_error, 0x04, :password_error}} =
               Master.write_address(master, "000000000011", "000000000099")

      assert Slave.address(slave) == "000000000011"
    end

    test "write_mode: :read_only rejects 0x14 with error 0x04 without mutating data" do
      bus = unique_bus("issue09_ro")
      {:ok, slave} = Slave.start_link(tty: bus, address: "000000000012", write_mode: :read_only)
      {:ok, master} = Master.start_link(tty: bus)

      on_exit(fn ->
        safe_stop(Master, master)
        safe_stop(Slave, slave)
      end)

      {:ok, payload} = DataId.encode_value(0x02010100, 235.5)

      assert {:error, {:meter_error, 0x04, :password_error}} =
               Master.write_data(master, "000000000012", 0x02010100, payload)

      assert {:ok, 220.0} = Slave.get_value(slave, 0x02010100)
    end

    test "write_mode: :callback invokes callback and handles :ok, {:ok, stored}, and {:error, code}" do
      bus = unique_bus("issue09_cb")
      parent = self()

      cb = fn req ->
        send(parent, {:write_cb, req})

        case req.value do
          230.0 -> :ok
          240.0 -> {:ok, 240.5}
          _ -> {:error, 0x04}
        end
      end

      {:ok, slave} =
        Slave.start_link(
          tty: bus,
          address: "000000000013",
          write_mode: :callback,
          write_callback: cb
        )

      {:ok, master} = Master.start_link(tty: bus)

      on_exit(fn ->
        safe_stop(Master, master)
        safe_stop(Slave, slave)
      end)

      {:ok, p1} = DataId.encode_value(0x02010100, 230.0)

      assert :ok =
               Master.write_data(master, "000000000013", 0x02010100, p1,
                 password: <<1, 2, 3, 4>>,
                 operator_code: <<5, 6, 7, 8>>
               )

      assert_receive {:write_cb,
                      %{
                        address: "000000000013",
                        di: 0x02010100,
                        password: <<1, 2, 3, 4>>,
                        operator_code: <<5, 6, 7, 8>>,
                        value: 230.0,
                        raw_value: ^p1
                      }}

      # :ok does not mutate memory
      assert {:ok, 220.0} = Slave.get_value(slave, 0x02010100)

      # {:ok, stored} mutates memory to stored value
      {:ok, p2} = DataId.encode_value(0x02010100, 240.0)
      assert :ok = Master.write_data(master, "000000000013", 0x02010100, p2)
      assert {:ok, 240.5} = Slave.get_value(slave, 0x02010100)

      # {:error, 0x04} returns error frame 0x04
      {:ok, p3} = DataId.encode_value(0x02010100, 250.0)

      assert {:error, {:meter_error, 0x04, :password_error}} =
               Master.write_data(master, "000000000013", 0x02010100, p3)
    end

    test "write_mode: :memory enforces optional password and operator_code" do
      bus = unique_bus("issue09_cred")

      {:ok, slave} =
        Slave.start_link(
          tty: bus,
          address: "000000000014",
          write_mode: :memory,
          password: <<0x11, 0x22, 0x33, 0x44>>,
          operator_code: <<0xAA, 0xBB, 0xCC, 0xDD>>
        )

      {:ok, master} = Master.start_link(tty: bus)

      on_exit(fn ->
        safe_stop(Master, master)
        safe_stop(Slave, slave)
      end)

      {:ok, payload} = DataId.encode_value(0x02010100, 225.0)

      assert {:error, {:meter_error, 0x04, :password_error}} =
               Master.write_data(master, "000000000014", 0x02010100, payload,
                 password: <<0, 0, 0, 0>>,
                 operator_code: <<0xAA, 0xBB, 0xCC, 0xDD>>
               )

      assert :ok =
               Master.write_data(master, "000000000014", 0x02010100, payload,
                 password: <<0x11, 0x22, 0x33, 0x44>>,
                 operator_code: <<0xAA, 0xBB, 0xCC, 0xDD>>
               )

      assert {:ok, 225.0} = Slave.get_value(slave, 0x02010100)
    end
  end

  describe "ISSUE-10: Slave.state/1 sanitized summary" do
    test "returns open status and excludes sensitive credentials" do
      bus = unique_bus("issue10")

      {:ok, slave} =
        Slave.start_link(
          tty: bus,
          address: "000000000020",
          preamble_count: 2,
          write_mode: :read_only,
          allow_write_address: false,
          password: <<1, 2, 3, 4>>,
          operator_code: <<5, 6, 7, 8>>
        )

      on_exit(fn -> safe_stop(Slave, slave) end)

      summary = Slave.state(slave)
      assert summary.status == :open
      assert summary.address == "000000000020"
      assert summary.tty == bus
      assert summary.transport == :virtual
      assert summary.preamble_count == 2
      assert summary.write_mode == :read_only
      assert summary.allow_write_address == false
      refute Map.has_key?(summary, :password)
      refute Map.has_key?(summary, :operator_code)
    end
  end

  describe "ISSUE-11: Configurable preamble_count on Slave responses" do
    test "emits 0 and 2 preamble bytes when configured" do
      Telemetry.set_raw_frame(true)
      on_exit(fn -> Telemetry.set_raw_frame(false) end)

      attach_telemetry([[:ex_dlt645, :raw_frame]])

      for expected_count <- [0, 2] do
        bus = unique_bus("issue11_#{expected_count}")

        {:ok, slave} =
          Slave.start_link(
            tty: bus,
            address: "000000000030",
            preamble_count: expected_count,
            telemetry_context: %{tag: :"pre_#{expected_count}"}
          )

        {:ok, master} = Master.start_link(tty: bus)

        assert {:ok, 220.0} = Master.read_data(master, "000000000030", 0x02010100)

        Master.stop(master)
        Slave.stop(slave)

        events = collect_events()

        tx_event =
          Enum.find(events, fn {ev, _m, meta} ->
            ev == [:ex_dlt645, :raw_frame] and
              meta.direction == :tx and
              Map.get(meta, :tag) == :"pre_#{expected_count}"
          end)

        assert {_ev, _m, %{bytes: frame}} = tx_event
        expected_prefix = :binary.copy(<<0xFE>>, expected_count) <> <<0x68>>
        assert binary_part(frame, 0, byte_size(expected_prefix)) == expected_prefix
      end
    end
  end

  describe "ISSUE-12: ExDlt645.TcpServer" do
    test "serves multiple concurrent TCP masters with telemetry_context and shared data" do
      attach_telemetry([
        [:ex_dlt645, :link, :lifecycle],
        [:ex_dlt645, :slave, :service]
      ])

      {:ok, server} =
        TcpServer.start_link(
          ip: {127, 0, 0, 1},
          port: 0,
          address: "000000000040",
          max_clients: 2,
          preamble_count: 2,
          telemetry_context: %{channel_id: "tcp_north_1", transport: :spoofed}
        )

      summary = TcpServer.state(server)
      assert summary.status == :open
      assert summary.transport == :tcp
      assert summary.port > 0

      tty = "tcp://127.0.0.1:#{summary.port}"
      {:ok, m1} = Master.start_link(tty: tty)
      {:ok, m2} = Master.start_link(tty: tty)

      on_exit(fn ->
        safe_stop(Master, m1)
        safe_stop(Master, m2)
        safe_stop(TcpServer, server)
      end)

      assert {:ok, 220.0} = Master.read_data(m1, "000000000040", 0x02010100)
      assert {:ok, 220.0} = Master.read_data(m2, "000000000040", 0x02010100)
      assert TcpServer.state(server).client_count == 2

      # Enforce max_clients: 3rd client should be rejected (closed by server)
      {:ok, extra_sock} = :gen_tcp.connect({127, 0, 0, 1}, summary.port, [:binary, active: false])
      assert {:error, :closed} = :gen_tcp.recv(extra_sock, 0, 500)
      :gen_tcp.close(extra_sock)

      # Write via m1, read updated value via m2
      {:ok, payload} = DataId.encode_value(0x02010100, 231.2)
      assert :ok = Master.write_data(m1, "000000000040", 0x02010100, payload)
      assert {:ok, 231.2} = Master.read_data(m2, "000000000040", 0x02010100)
      assert {:ok, 231.2} = TcpServer.get_value(server, 0x02010100)

      Master.stop(m1)
      Master.stop(m2)
      Process.sleep(50)
      assert TcpServer.state(server).client_count == 0

      events = collect_events()

      assert Enum.any?(events, fn {ev, _m, meta} ->
               ev == [:ex_dlt645, :slave, :service] and
                 meta.transport == :tcp and
                 meta.channel_id == "tcp_north_1" and
                 meta.result == :ok
             end)

      assert Enum.any?(events, fn {ev, _m, meta} ->
               ev == [:ex_dlt645, :link, :lifecycle] and
                 meta.trigger == :client_rejected and
                 meta.reason == :max_clients and
                 meta.channel_id == "tcp_north_1"
             end)
    end

    test "disconnects idle clients after idle_timeout_ms" do
      {:ok, server} =
        TcpServer.start_link(
          host: "127.0.0.1",
          port: 0,
          address: "000000000041",
          idle_timeout_ms: 80
        )

      on_exit(fn -> safe_stop(TcpServer, server) end)
      port = TcpServer.state(server).port

      {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      assert {:error, :closed} = :gen_tcp.recv(sock, 0, 500)
      :gen_tcp.close(sock)
      assert TcpServer.state(server).client_count == 0
    end
  end

  describe "ISSUE-13: Master per-request telemetry_context across all APIs" do
    test "propagates per-request telemetry_context on write_data, sync_time, write_address, freeze, read_address, and custom_request without overwriting native keys" do
      attach_telemetry([[:ex_dlt645, :request, :stop]])

      bus = unique_bus("issue13")
      {:ok, slave} = Slave.start_link(tty: bus, address: "000000000050")

      {:ok, master} =
        Master.start_link(
          tty: bus,
          telemetry_context: %{channel_id: "ch_base", trigger: "default"}
        )

      on_exit(fn ->
        safe_stop(Master, master)
        safe_stop(Slave, slave)
      end)

      assert {:ok, "000000000050"} =
               Master.read_address(master,
                 telemetry_context: %{trigger: "read_addr", func: :spoofed, role: :spoofed}
               )

      {:ok, payload} = DataId.encode_value(0x02010100, 222.2)

      assert :ok =
               Master.write_data(master, "000000000050", 0x02010100, payload,
                 telemetry_context: %{trigger: "write_pt", transport: :spoofed}
               )

      assert :ok =
               Master.sync_time(master, ~N[2026-01-01 12:00:00],
                 telemetry_context: %{trigger: "auto"}
               )

      assert :ok =
               Master.freeze(master, "000000000050", <<0x99, 0x99, 0x99, 0x99>>,
                 telemetry_context: %{trigger: "freeze_cmd"}
               )

      raw_packet = Codec.pack_read_request("000000000050", 0x02010100)

      assert {:ok, _frame} =
               Master.custom_request(master, raw_packet,
                 telemetry_context: %{trigger: "custom_cmd"}
               )

      assert :ok =
               Master.write_address(master, "000000000050", "000000000051",
                 telemetry_context: %{trigger: "readdr"}
               )

      events = collect_events()

      for {expected_trigger, expected_func} <- [
            {"read_addr", 0x13},
            {"write_pt", 0x14},
            {"auto", 0x08},
            {"freeze_cmd", 0x16},
            {"custom_cmd", nil},
            {"readdr", 0x15}
          ] do
        assert Enum.any?(events, fn {_ev, _m, meta} ->
                 meta.trigger == expected_trigger and
                   meta.channel_id == "ch_base" and
                   meta.func == expected_func and
                   meta.role == :master and
                   meta.transport == :virtual
               end),
               "expected telemetry event for trigger=#{expected_trigger}, func=#{inspect(expected_func)}"
      end
    end
  end
end
