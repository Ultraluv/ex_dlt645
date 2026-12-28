defmodule ExDlt645.DataIdTest do
  use ExUnit.Case, async: true
  alias ExDlt645.DataId

  describe "Data Identifier conversions and lookups" do
    test "to_integer and to_wire_bytes" do
      # 0x00010000: Total Forward Active Energy
      di = 0x00010000
      assert DataId.to_bytes(di) == <<0x00, 0x01, 0x00, 0x00>>
      # Wire order: DI0, DI1, DI2, DI3
      assert DataId.to_wire_bytes(di) == <<0x00, 0x00, 0x01, 0x00>>
      assert DataId.from_wire_bytes(<<0x00, 0x00, 0x01, 0x00>>) == di
    end

    test "Table A.1 - Electric Energy lookups" do
      # Forward Active Total Energy (Current)
      {:ok, info} = DataId.lookup(0x00010000)
      assert info.category == :energy
      assert info.format == :xxxxxx_xx
      assert info.unit == "kWh"
      assert info.name =~ "正向有功"
      assert info.name =~ "总"
      assert info.name =~ "当前"

      # Tariff 1 (Rate 1) Previous 1 Settlement Day
      {:ok, info_rate} = DataId.lookup(0x00010101)
      assert info_rate.name =~ "费率1"
      assert info_rate.name =~ "上1结算日"
    end

    test "Table A.3 - Instantaneous Variables lookups" do
      # Voltage Phase A: 0x02010100
      {:ok, info_ua} = DataId.lookup(0x02010100)
      assert info_ua.name == "A相电压"
      assert info_ua.format == :xxx_x
      assert info_ua.unit == "V"

      # Current Phase A: 0x02020100
      {:ok, info_ia} = DataId.lookup(0x02020100)
      assert info_ia.name == "A相电流"
      assert info_ia.format == :xxx_xxx
      assert info_ia.unit == "A"

      # Total Active Power: 0x02030000
      {:ok, info_p} = DataId.lookup(0x02030000)
      assert info_p.name == "瞬时总有功功率"
      assert info_p.format == :xx_xxxx
      assert info_p.unit == "kW"

      # Grid Frequency: 0x02800002
      {:ok, info_f} = DataId.lookup(0x02800002)
      assert info_f.name == "电网频率"
      assert info_f.format == :xx_xx
      assert info_f.unit == "Hz"
    end

    test "value decoding and encoding" do
      # Voltage: 220.0 V -> <<0x00, 0x22>>
      di_u = 0x02010100
      assert {:ok, <<0x00, 0x22>>} = DataId.encode_value(di_u, 220.0)
      assert {:ok, 220.0} = DataId.decode_value(di_u, <<0x00, 0x22>>)

      # Current: 1.500 A -> <<0x00, 0x15, 0x00>>
      di_i = 0x02020100
      assert {:ok, <<0x00, 0x15, 0x00>>} = DataId.encode_value(di_i, 1.500)
      assert {:ok, 1.500} = DataId.decode_value(di_i, <<0x00, 0x15, 0x00>>)

      # Energy: 1234.56 kWh -> <<0x56, 0x34, 0x12, 0x00>>
      di_e = 0x00010000
      assert {:ok, <<0x56, 0x34, 0x12, 0x00>>} = DataId.encode_value(di_e, 1234.56)
      assert {:ok, 1234.56} = DataId.decode_value(di_e, <<0x56, 0x34, 0x12, 0x00>>)
    end

    test "signed variable and energy values encode/decode negative numbers" do
      # Negative combined active energy (0x00000000)
      assert {:ok, <<0x56, 0x34, 0x12, 0x80>>} = DataId.encode_value(0x00000000, -1234.56)
      assert {:ok, -1234.56} = DataId.decode_value(0x00000000, <<0x56, 0x34, 0x12, 0x80>>)

      # Negative Phase A current (0x02020100)
      assert {:ok, <<0x00, 0x15, 0x80>>} = DataId.encode_value(0x02020100, -1.500)
      assert {:ok, -1.5} = DataId.decode_value(0x02020100, <<0x00, 0x15, 0x80>>)

      # Negative active power (0x02030000) and power factor (0x02060000)
      assert {:ok, p_bin} = DataId.encode_value(0x02030000, -1.2345)
      assert {:ok, -1.2345} = DataId.decode_value(0x02030000, p_bin)

      assert {:ok, pf_bin} = DataId.encode_value(0x02060000, -0.955)
      assert {:ok, -0.955} = DataId.decode_value(0x02060000, pf_bin)

      # Negative meter temperature (standard DI 0x02800007)
      assert {:ok, temp_bin} = DataId.encode_value(0x02800007, -12.5)
      assert {:ok, -12.5} = DataId.decode_value(0x02800007, temp_bin)

      # Unsigned energy rejects negative values
      assert {:error, {:negative_unsigned_value, -1.0}} = DataId.encode_value(0x00010000, -1.0)
    end

    test "standard 0x028000xx miscellaneous DIs match DL/T 645-2007 Table A.3" do
      assert {:ok, %{name: "零线电流", unit: "A", length: 3, signed: true}} =
               DataId.lookup(0x02800001)

      assert {:ok, %{name: "一分钟有功总平均功率", unit: "kW", length: 3, signed: true}} =
               DataId.lookup(0x02800003)

      assert {:ok, %{name: "当前有功需量", unit: "kW", length: 3, signed: true}} =
               DataId.lookup(0x02800004)

      assert {:ok, %{name: "表内温度", unit: "℃", length: 2, signed: true}} =
               DataId.lookup(0x02800007)

      assert {:ok, %{name: "时钟电池电压(内部)", unit: "V", length: 2}} =
               DataId.lookup(0x02800008)

      assert {:ok, %{name: "停电抄表电池电压(外部)", unit: "V", length: 2}} =
               DataId.lookup(0x02800009)

      assert {:ok, %{name: "内部电池工作时间", unit: "min", format: :xxxxxxxx, length: 4}} =
               DataId.lookup(0x0280000A)

      assert {:ok, bin} = DataId.encode_value(0x0280000A, 12_345_678)
      assert byte_size(bin) == 4
      assert {:ok, 12_345_678} = DataId.decode_value(0x0280000A, bin)

      # Old erroneous DIs are rejected as unknown
      assert {:error, :unknown_di} = DataId.lookup(0x02020400)
      assert {:error, :unknown_di} = DataId.lookup(0x02800040)
      assert {:error, :unknown_di} = DataId.lookup(0x02800060)
    end

    test "data blocks encode and decode completely across Tables A.1, A.2, A.3, A.5" do
      # Table A.1: Forward Active Energy Block (total + 4 tariffs)
      energies = [1000.50, 200.10, 300.20, 250.10, 250.10]
      assert {:ok, e_bin} = DataId.encode_value(0x0001FF00, energies)
      assert byte_size(e_bin) == 20
      assert {:ok, ^energies} = DataId.decode_value(0x0001FF00, e_bin)

      # Table A.1: Signed Combined Active Energy Block
      signed_energies = [-50.25, 10.0, -60.25]
      assert {:ok, se_bin} = DataId.encode_value(0x0000FF00, signed_energies)
      assert {:ok, ^signed_energies} = DataId.decode_value(0x0000FF00, se_bin)

      # Table A.2: Maximum Demand Block
      demands = [
        %{demand: 12.3456, timestamp: ~N[2026-12-01 10:30:00]},
        %{demand: 8.5, timestamp: ~N[2026-12-02 14:15:00]}
      ]

      assert {:ok, d_bin} = DataId.encode_value(0x0101FF00, demands)
      assert byte_size(d_bin) == 16
      assert {:ok, ^demands} = DataId.decode_value(0x0101FF00, d_bin)

      # Table A.3: Voltage Block (3 phases)
      volts = [220.1, 221.2, 219.8]
      assert {:ok, v_bin} = DataId.encode_value(0x0201FF00, volts)
      assert byte_size(v_bin) == 6
      assert {:ok, ^volts} = DataId.decode_value(0x0201FF00, v_bin)

      # Fixed-count block rejects wrong element count on encode
      assert {:error, {:invalid_block_length, expected: 3, got: 2}} =
               DataId.encode_value(0x0201FF00, [220.1, 221.2])

      # Table A.3: Current Block (signed, 3 phases)
      currents = [1.5, -2.25, 0.75]
      assert {:ok, c_bin} = DataId.encode_value(0x0202FF00, currents)
      assert byte_size(c_bin) == 9
      assert {:ok, ^currents} = DataId.decode_value(0x0202FF00, c_bin)

      # Table A.3: Active Power Block (total + A/B/C, signed)
      powers = [3.5, 1.2, -0.5, 2.8]
      assert {:ok, p_bin} = DataId.encode_value(0x0203FF00, powers)
      assert byte_size(p_bin) == 12
      assert {:ok, ^powers} = DataId.decode_value(0x0203FF00, p_bin)

      # Table A.3: Power Factor Block (total + A/B/C, signed)
      pfs = [0.985, 0.99, -0.95, 0.98]
      assert {:ok, pf_bin} = DataId.encode_value(0x0206FF00, pfs)
      assert byte_size(pf_bin) == 8
      assert {:ok, ^pfs} = DataId.decode_value(0x0206FF00, pf_bin)

      # Table A.3: Phase Angle Block (3 phases)
      angles = [0.0, 120.0, 240.0]
      assert {:ok, ang_bin} = DataId.encode_value(0x0207FF00, angles)
      assert byte_size(ang_bin) == 6
      assert {:ok, ^angles} = DataId.decode_value(0x0207FF00, ang_bin)

      # Table A.3: Harmonic Content Block (21 harmonics)
      harmonics = Enum.map(1..21, &Float.round(&1 * 0.15, 2))
      assert {:ok, h_bin} = DataId.encode_value(0x020A01FF, harmonics)
      assert byte_size(h_bin) == 42
      assert {:ok, ^harmonics} = DataId.decode_value(0x020A01FF, h_bin)

      # Table A.5: Meter Status Word Block (7 x 2 bytes)
      statuses = ["0001", "0002", "0003", "0004", "0005", "0006", "0007"]
      assert {:ok, st_bin} = DataId.encode_value(0x040005FF, statuses)
      assert byte_size(st_bin) == 14
      assert {:ok, ^statuses} = DataId.decode_value(0x040005FF, st_bin)
    end

    test "validates DI ranges in Tables A.1 & A.2 and weekday in yymmddww" do
      # Out-of-range settlement day / tariff / type -> :unknown_di
      assert {:error, :unknown_di} = DataId.lookup(0x000100FF)
      assert {:error, :unknown_di} = DataId.lookup(0x00014000)
      assert {:error, :unknown_di} = DataId.lookup(0x00990000)
      assert {:error, :unknown_di} = DataId.lookup(0x01990000)
      assert {:error, :unknown_di} = DataId.lookup(0x0101000D)

      # Phase A demand is supported
      assert {:ok, %{name: "(当前)A相正向有功最大需量及发生时间"}} =
               DataId.lookup(0x01150000)

      # yymmddww round-trip & weekday validation
      date_val = %{date: ~D[2026-12-28], weekday: 1}
      assert {:ok, d_bin} = DataId.encode_value(0x04000101, date_val)
      assert {:ok, ^date_val} = DataId.decode_value(0x04000101, d_bin)

      # Invalid weekday 0x09
      assert {:error, :invalid_weekday} =
               DataId.decode_value(0x04000101, <<0x09, 0x28, 0x12, 0x26>>)
    end
  end
end
