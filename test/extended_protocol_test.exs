defmodule ExDlt645.ExtendedProtocolTest do
  use ExUnit.Case, async: false

  alias ExDlt645.{Codec, DataId, Master, Slave, VirtualBus}

  describe "Extended control codes 0x17..0x1C (Master <-> Slave)" do
    setup do
      bus_name = :"ext_ctrl_bus_#{System.unique_integer([:positive])}"
      {:ok, bus_pid} = VirtualBus.start_link(name: bus_name)
      addr = "202600000088"

      {:ok, slave} =
        Slave.start_link(
          address: addr,
          tty: "virtual:#{bus_name}",
          password: <<1, 2, 3, 4>>,
          operator_code: <<5, 6, 7, 8>>
        )

      {:ok, master} = Master.start_link(tty: "virtual:#{bus_name}", timeout: 1_000)

      on_exit(fn ->
        if Process.alive?(master), do: Master.stop(master)
        if Process.alive?(slave), do: Slave.stop(slave)
        if Process.alive?(bus_pid), do: GenServer.stop(bus_pid)
      end)

      %{master: master, slave: slave, address: addr}
    end

    test "0x17 modify_baud validates standard baud rates and rejects invalid feature byte", %{
      master: master,
      address: addr
    } do
      assert {:ok, 9600} = ExDlt645.modify_baud(master, addr, 9600)
      assert {:ok, 2400} = ExDlt645.modify_baud(master, addr, 0x08)

      assert {:error, {:meter_error, 0x08, :baud_rate_cannot_change}} =
               ExDlt645.modify_baud(master, addr, 0xFF)
    end

    test "0x18 modify_password verifies old password and updates credential", %{
      master: master,
      address: addr
    } do
      # Wrong old password -> 0x04
      assert {:error, {:meter_error, 0x04, :password_error}} =
               ExDlt645.modify_password(master, addr, 0x04000C01, <<9, 9, 9, 9>>, <<4, 3, 2, 1>>)

      # Correct old password succeeds and rotates password
      assert {:ok, <<4, 3, 2, 1>>} =
               ExDlt645.modify_password(master, addr, 0x04000C01, <<1, 2, 3, 4>>, <<4, 3, 2, 1>>)

      # Old password now fails on clear_demand, new password succeeds
      assert {:error, {:meter_error, 0x04, :password_error}} =
               ExDlt645.clear_demand(master, addr,
                 password: <<1, 2, 3, 4>>,
                 operator_code: <<5, 6, 7, 8>>
               )

      assert :ok =
               ExDlt645.clear_demand(master, addr,
                 password: <<4, 3, 2, 1>>,
                 operator_code: <<5, 6, 7, 8>>
               )
    end

    test "0x19 clear_demand, 0x1A clear_meter, 0x1B clear_event, and 0x1C control", %{
      master: master,
      address: addr
    } do
      creds = [password: <<1, 2, 3, 4>>, operator_code: <<5, 6, 7, 8>>]

      assert :ok = ExDlt645.clear_demand(master, addr, creds)
      assert :ok = ExDlt645.clear_meter(master, addr, creds)
      assert :ok = ExDlt645.clear_event(master, addr, 0xFFFFFFFF, creds)
      assert :ok = ExDlt645.control(master, addr, <<0x1A, 0x00, 0, 0, 0, 1, 1, 26>>, creds)

      # Unauthorized request rejected with 0x04
      assert {:error, {:meter_error, 0x04, :password_error}} =
               ExDlt645.clear_meter(master, addr, password: <<0, 0, 0, 0>>)
    end
  end

  describe "Expanded Tables A.4, A.5, and A.6 structured DIs" do
    test "Table A.4 event counters and power-down timestamps encode/decode" do
      assert {:ok, %{name: "掉电总次数", format: :xxxxxx, length: 3}} = DataId.lookup(0x03110000)
      assert {:ok, bin} = DataId.encode_value(0x03110000, 42)
      assert {:ok, 42} = DataId.decode_value(0x03110000, bin)

      # 1st power-down start & end timestamps (2 x 6 bytes)
      times = [~N[2026-12-20 08:15:30], ~N[2026-12-20 09:00:00]]
      assert {:ok, t_bin} = DataId.encode_value(0x03110001, times)
      assert byte_size(t_bin) == 12
      assert {:ok, ^times} = DataId.decode_value(0x03110001, t_bin)

      # Phase loss-voltage summary (6 x 3 bytes = 18 bytes)
      summary = [3, 120, 1, 45, 0, 0]
      assert {:ok, s_bin} = DataId.encode_value(0x03010000, summary)
      assert byte_size(s_bin) == 18
      assert {:ok, ^summary} = DataId.decode_value(0x03010000, s_bin)
    end

    test "Table A.5 parameters (:nn, :nnnn, :yymmddhhmm, :ddhh, :ascii, :hex)" do
      assert {:ok, %{name: "最大需量周期", format: :nn, length: 1}} = DataId.lookup(0x04000103)
      assert {:ok, <<0x15>>} = DataId.encode_value(0x04000103, 15)
      assert {:ok, 15} = DataId.decode_value(0x04000103, <<0x15>>)

      assert {:ok, %{name: "校表脉冲宽度", format: :nnnn, length: 2}} = DataId.lookup(0x04000105)
      assert {:ok, <<0x80, 0x00>>} = DataId.encode_value(0x04000105, 80)
      assert {:ok, 80} = DataId.decode_value(0x04000105, <<0x80, 0x00>>)

      switch_dt = ~N[2026-12-31 23:59:00]
      assert {:ok, sw_bin} = DataId.encode_value(0x04000106, switch_dt)
      assert {:ok, ^switch_dt} = DataId.decode_value(0x04000106, sw_bin)

      payday = %{day: 15, hour: 0}
      assert {:ok, pd_bin} = DataId.encode_value(0x04000B01, payday)
      assert {:ok, ^payday} = DataId.decode_value(0x04000B01, pd_bin)
    end

    test "Table A.6 freeze time and freeze energy/demand/variable blocks" do
      # Last 1st daily freeze time (0x05060001)
      ft = ~N[2026-12-27 00:00:00]
      assert {:ok, %{name: "上1次日冻结时间", format: :yymmddhhmm}} = DataId.lookup(0x05060001)
      assert {:ok, ft_bin} = DataId.encode_value(0x05060001, ft)
      assert {:ok, ^ft} = DataId.decode_value(0x05060001, ft_bin)

      # Last 1st daily freeze forward active energy block (0x05060101)
      vals = [2000.0, 500.0, 600.0, 450.0, 450.0]
      assert {:ok, fe_bin} = DataId.encode_value(0x05060101, vals)
      assert {:ok, ^vals} = DataId.decode_value(0x05060101, fe_bin)

      # Last 1st instant freeze variable block (0x05011001, 8 signed powers)
      p_vals = [1.5, 0.5, 0.5, 0.5, -0.2, -0.1, -0.05, -0.05]
      assert {:ok, fp_bin} = DataId.encode_value(0x05011001, p_vals)
      assert byte_size(fp_bin) == 24
      assert {:ok, ^p_vals} = DataId.decode_value(0x05011001, fp_bin)
    end

    test "Codec baud helpers" do
      assert {:ok, 0x08} = Codec.baud_code(2400)
      assert {:ok, 9600} = Codec.decode_baud_code(0x20)
      assert {:error, :invalid_baud} = Codec.baud_code(115_200)
    end
  end
end
