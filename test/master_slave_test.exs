defmodule ExDlt645.MasterSlaveTest do
  use ExUnit.Case, async: false

  alias ExDlt645.{Frame, Master, Slave, VirtualBus}

  setup do
    bus_name = :"virtual_bus_#{System.unique_integer([:positive])}"
    {:ok, bus_pid} = VirtualBus.start_link(name: bus_name)

    addr = "123456789012"

    {:ok, slave_pid} =
      Slave.start_link(
        address: addr,
        tty: "virtual",
        uart_opts: [virtual_bus: bus_name],
        data: %{
          0x00010000 => 1234.56,
          0x0001FF00 => [1234.56, 400.0, 834.56],
          0x01010000 => %{demand: 1.25, timestamp: ~N[2026-12-01 10:00:00]},
          0x02010100 => 220.0,
          0x0201FF00 => [220.0, 221.0, 219.5],
          0x02020100 => 1.500,
          0x0202FF00 => [1.5, -2.0, 0.5],
          0x02030000 => 0.3300,
          0x02060000 => 0.985,
          0x02800001 => -0.25,
          0x02800002 => 50.00,
          0x02800007 => -5.5
        }
      )

    {:ok, master_pid} =
      Master.start_link(
        tty: "virtual",
        uart_opts: [virtual_bus: bus_name],
        timeout: 2_000
      )

    on_exit(fn ->
      if Process.alive?(master_pid), do: Master.stop(master_pid)
      if Process.alive?(slave_pid), do: Slave.stop(slave_pid)
      if Process.alive?(bus_pid), do: GenServer.stop(bus_pid)
    end)

    %{bus: bus_name, slave: slave_pid, master: master_pid, address: addr}
  end

  describe "Master-Slave communication in passive mode" do
    test "reads forward active energy successfully", %{master: master, address: addr} do
      assert {:ok, 1234.56} = ExDlt645.read_data(master, addr, 0x00010000)
    end

    test "reads instantaneous voltage and current", %{master: master, address: addr} do
      assert {:ok, 220.0} = ExDlt645.read_data(master, addr, 0x02010100)
      assert {:ok, 1.500} = ExDlt645.read_data(master, addr, 0x02020100)
      assert {:ok, 0.3300} = ExDlt645.read_data(master, addr, 0x02030000)
    end

    test "applies CT / PT and overall multiplier scaling factors", %{
      master: master,
      address: addr
    } do
      # Secondary reading is 1234.56 kWh, multiplier 20 -> 24691.2 kWh
      assert {:ok, 24691.2} = ExDlt645.read_data(master, addr, 0x00010000, multiplier: 20)

      # Secondary current reading is 1.500 A, CT ratio 20 (e.g. 100/5A) -> 30.0 A
      assert {:ok, 30.0} = ExDlt645.read_data(master, addr, 0x02020100, ct: 20)

      # Secondary voltage reading is 220.0 V, PT ratio 100 -> 22000.0 V
      assert {:ok, 22000.0} = ExDlt645.read_data(master, addr, 0x02010100, pt: 100)

      # Zero-line current (0x02800001) scales by CT only (not CT * PT)
      assert {:ok, -5.0} = ExDlt645.read_data(master, addr, 0x02800001, ct: 20, pt: 100)

      # Power factor, grid frequency, and temperature are NOT scaled by CT/PT
      assert {:ok, 0.985} = ExDlt645.read_data(master, addr, 0x02060000, ct: 20, pt: 100)
      assert {:ok, 50.0} = ExDlt645.read_data(master, addr, 0x02800002, ct: 20, pt: 100)
      assert {:ok, -5.5} = ExDlt645.read_data(master, addr, 0x02800007, ct: 20, pt: 100)

      # Demand map scales :demand by CT * PT
      assert {:ok, %{demand: 2500.0, timestamp: ~N[2026-12-01 10:00:00]}} =
               ExDlt645.read_data(master, addr, 0x01010000, ct: 20, pt: 100)
    end

    test "reads data blocks and applies scaling to block lists", %{
      master: master,
      address: addr
    } do
      assert {:ok, [220.0, 221.0, 219.5]} = ExDlt645.read_data(master, addr, 0x0201FF00)

      assert {:ok, [22000.0, 22100.0, 21950.0]} =
               ExDlt645.read_data(master, addr, 0x0201FF00, ct: 20, pt: 100)

      assert {:ok, [1.5, -2.0, 0.5]} = ExDlt645.read_data(master, addr, 0x0202FF00)

      assert {:ok, [30.0, -40.0, 10.0]} =
               ExDlt645.read_data(master, addr, 0x0202FF00, ct: 20, pt: 100)

      assert {:ok, [1234.56, 400.0, 834.56]} = ExDlt645.read_data(master, addr, 0x0001FF00)

      assert {:ok, [24691.2, 8000.0, 16691.2]} =
               ExDlt645.read_data(master, addr, 0x0001FF00, multiplier: 20)
    end

    test "reads raw frame when raw: true is passed", %{master: master, address: addr} do
      {:ok, %Frame{} = frame} = ExDlt645.read_data(master, addr, 0x02010100, raw: true)
      assert frame.address == addr
      assert frame.func == 0x11
      assert frame.di == 0x02010100
      assert frame.data_parsed == 220.0
    end

    test "broadcast reads meter communication address (0x13)", %{master: master, address: addr} do
      assert {:ok, ^addr} = ExDlt645.read_address(master)
    end

    test "returns structured meter error when requesting non-existent DI", %{
      master: master,
      address: addr
    } do
      # 0x00090000 does not exist in slave
      assert {:error, {:meter_error, 0x02, :no_requested_data}} =
               ExDlt645.read_data(master, addr, 0x00090000)
    end

    test "writes new address to meter and verifies", %{
      master: master,
      slave: slave,
      address: old_addr
    } do
      new_addr = "000000000088"
      assert :ok = ExDlt645.write_address(master, old_addr, new_addr)
      assert Slave.address(slave) == new_addr

      # Now reading with new address succeeds
      assert {:ok, 220.0} = ExDlt645.read_data(master, new_addr, 0x02010100)
    end

    test "broadcast time synchronization", %{master: master} do
      now = NaiveDateTime.utc_now()
      assert :ok = ExDlt645.sync_time(master, now)
    end

    test "broadcast freeze (999999999999) does not reply and non-broadcast to 999999999999 is ignored",
         %{master: master} do
      assert :ok = ExDlt645.freeze(master, "999999999999", <<0x99, 0x99, 0x99, 0x99>>)

      # Non-broadcast read to 999999999999 must be ignored by slaves (no collision reply)
      assert {:error, :timeout} =
               ExDlt645.read_data(master, "999999999999", 0x02010100, timeout: 100)
    end

    test "write_data auto-encodes Elixir values without manual DataId.encode_value", %{
      master: master,
      address: addr
    } do
      assert :ok = ExDlt645.write_data(master, addr, 0x02010100, 234.5)
      assert {:ok, 234.5} = ExDlt645.read_data(master, addr, 0x02010100)
    end

    test "read_all_data automatically fetches 0x12 follow-up frames and reassembles multi-frame blocks" do
      bus_name = :"multi_frame_bus_#{System.unique_integer([:positive])}"
      {:ok, bus_pid} = VirtualBus.start_link(name: bus_name)
      addr = "202600000055"
      energies = [1000.0, 100.1, 200.2, 300.3, 399.4]

      {:ok, slave} =
        Slave.start_link(
          address: addr,
          tty: "virtual",
          uart_opts: [virtual_bus: bus_name],
          max_frame_data_bytes: 8,
          data: %{
            0x0001FF00 => energies,
            0x0201FF00 => [220.1, 221.2, 219.3]
          }
        )

      {:ok, master} =
        Master.start_link(
          tty: "virtual",
          uart_opts: [virtual_bus: bus_name],
          timeout: 1_000
        )

      on_exit(fn ->
        if Process.alive?(master), do: Master.stop(master)
        if Process.alive?(slave), do: Slave.stop(slave)
        if Process.alive?(bus_pid), do: GenServer.stop(bus_pid)
      end)

      # Single 0x11 returns first 8 bytes with has_next: true
      assert {:ok, %Frame{has_next: true, data: first_chunk}} =
               ExDlt645.read_data(master, addr, 0x0001FF00, raw: true)

      assert byte_size(first_chunk) == 8

      # Manual 0x12 follow-up frame (seq=1) has_next: true, (seq=2) has_next: false
      assert {:ok, %Frame{func: 0x12, seq: 1, has_next: true}} =
               ExDlt645.read_after(master, addr, 0x0001FF00, 1, raw: true)

      assert {:ok, %Frame{func: 0x12, seq: 2, has_next: false}} =
               ExDlt645.read_after(master, addr, 0x0001FF00, 2, raw: true)

      # Out-of-range seq returns meter error 0x02
      assert {:error, {:meter_error, 0x02, :no_requested_data}} =
               ExDlt645.read_after(master, addr, 0x0001FF00, 3)

      # Automatic read_all_data reassembles all 3 frames and applies scaling
      assert {:ok, ^energies} = ExDlt645.read_all_data(master, addr, 0x0001FF00)

      assert {:ok, [2000.0, 200.2, 400.4, 600.6, 798.8]} =
               ExDlt645.read_all_data(master, addr, 0x0001FF00, multiplier: 2)

      # Single-frame response also works transparently via read_all_data
      assert {:ok, [220.1, 221.2, 219.3]} = ExDlt645.read_all_data(master, addr, 0x0201FF00)
    end
  end

  describe "Master-Slave communication in active mode" do
    test "delivers asynchronous result message to caller", %{bus: bus_name, address: addr} do
      {:ok, active_master} =
        Master.start_link(
          tty: "virtual",
          active: true,
          uart_opts: [virtual_bus: bus_name],
          timeout: 2_000
        )

      assert :ok = ExDlt645.read_data(active_master, addr, 0x02010100)

      assert_receive {:ex_dlt645, %{func: 0x11, address: ^addr},
                      {:ok, %Frame{data_parsed: 220.0}}},
                     2_000

      Master.stop(active_master)
    end
  end
end
