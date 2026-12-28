defmodule ExDlt645.DataId do
  @moduledoc """
  DL/T 645-2007 Data Identifier (DI) specifications and value decoders/encoders.

  A Data Identifier consists of 4 bytes: `DI3, DI2, DI1, DI0`.
  In wire transmissions, it is transmitted in reverse order (`DI0, DI1, DI2, DI3`)
  with each byte offset by `+ 0x33`.

  This module recognizes categories from Tables A.1 to A.7 of DL/T 645-2007:
  - Table A.1 (DI3 = 0x00): Electric Energy (电能量及数据块)
  - Table A.2 (DI3 = 0x01): Maximum Demand and Occurrence Time (最大需量、发生时间及数据块)
  - Table A.3 (DI3 = 0x02): Instantaneous Variables (变量: 电压/电流/功率/功率因数/相角/失真度/谐波/频率/温度/电池及数据块)
  - Table A.4 (DI3 = 0x03): Event Records (事件记录)
  - Table A.5 (DI3 = 0x04): Parameters (参变量: 时间/日期/变比/地址/常数/状态字及数据块)
  - Table A.6 (DI3 = 0x05): Freeze Data (冻结数据)
  - Table A.7 (DI3 = 0x06): Load Profiles (负荷记录)
  """

  alias ExDlt645.BCD

  defmodule Info do
    @moduledoc "Metadata for a DL/T 645-2007 Data Identifier."
    defstruct [
      :di,
      :name,
      :category,
      :format,
      :length,
      :unit,
      :rdwr,
      signed: false,
      params: %{}
    ]

    @type t :: %__MODULE__{
            di: non_neg_integer(),
            name: String.t(),
            category: atom(),
            format: atom(),
            length: non_neg_integer(),
            unit: String.t() | nil,
            rdwr: :ro | :rw | :wo,
            signed: boolean(),
            params: map()
          }
  end

  @doc """
  Normalizes a Data Identifier into a 32-bit unsigned integer `0xDI3_DI2_DI1_DI0`.
  Accepts integers, 4-byte binaries `<<di3, di2, di1, di0>>`, or hex strings.
  """
  @spec to_integer(integer() | binary() | String.t()) :: non_neg_integer()
  def to_integer(di) when is_integer(di) and di in 0..0xFFFFFFFF, do: di
  def to_integer(<<di3, di2, di1, di0>>), do: di3 * 0x1000000 + di2 * 0x10000 + di1 * 0x100 + di0

  def to_integer(str) when is_binary(str) and byte_size(str) in [8, 10] do
    clean = if String.starts_with?(str, ["0x", "0X"]), do: String.slice(str, 2..-1//1), else: str
    String.to_integer(clean, 16)
  end

  @doc """
  Converts a 32-bit Data Identifier integer into 4 bytes `<<di3, di2, di1, di0>>`.
  """
  @spec to_bytes(non_neg_integer() | binary() | String.t()) :: binary()
  def to_bytes(di) do
    val = to_integer(di)
    <<val::32>>
  end

  @doc """
  Converts a 32-bit Data Identifier to the wire representation:
  low-order byte first `<<di0, di1, di2, di3>>`.
  """
  @spec to_wire_bytes(non_neg_integer() | binary() | String.t()) :: binary()
  def to_wire_bytes(di) do
    <<di3, di2, di1, di0>> = to_bytes(di)
    <<di0, di1, di2, di3>>
  end

  @doc """
  Parses wire representation `<<di0, di1, di2, di3>>` back into a 32-bit Data Identifier integer.
  """
  @spec from_wire_bytes(binary()) :: non_neg_integer()
  def from_wire_bytes(<<di0, di1, di2, di3>>) do
    di3 * 0x1000000 + di2 * 0x10000 + di1 * 0x100 + di0
  end

  @doc """
  Looks up metadata and parser information for the given Data Identifier.
  """
  @spec lookup(non_neg_integer() | binary() | String.t()) ::
          {:ok, Info.t()} | {:error, :unknown_di}
  def lookup(di) do
    di_int = to_integer(di)
    <<di3, di2, di1, di0>> = <<di_int::32>>

    case di3 do
      0x00 -> lookup_energy(di_int, di2, di1, di0)
      0x01 -> lookup_demand(di_int, di2, di1, di0)
      0x02 -> lookup_variable(di_int, di2, di1, di0)
      0x03 -> lookup_event(di_int, di2, di1, di0)
      0x04 -> lookup_param(di_int, di2, di1, di0)
      0x05 -> lookup_freeze(di_int, di2, di1, di0)
      0x06 -> lookup_load(di_int, di2, di1, di0)
      _ -> {:error, :unknown_di}
    end
  end

  @doc """
  Decodes raw response payload bytes (after -0x33 subtraction) according to the DI's format.
  Returns `{:ok, decoded_value}` or `{:error, reason}`.
  """
  @spec decode_value(non_neg_integer() | binary() | String.t(), binary()) ::
          {:ok, term()} | {:error, term()}
  def decode_value(di, payload) when is_binary(payload) do
    case lookup(di) do
      {:ok, %Info{format: :block, signed: signed, params: params}} ->
        decode_block(payload, params.item_format, params.item_length, signed, params[:count])

      {:ok, %Info{format: format, signed: signed}} ->
        decode_by_format(format, payload, signed)

      {:error, :unknown_di} ->
        # Fallback to returning raw payload if unknown DI
        {:ok, payload}
    end
  end

  @doc """
  Encodes user value into raw payload bytes (before +0x33 addition) according to the DI's format.
  """
  @spec encode_value(non_neg_integer() | binary() | String.t(), term()) ::
          {:ok, binary()} | {:error, term()}
  def encode_value(di, value) do
    case lookup(di) do
      {:ok, %Info{format: :block, signed: signed, params: params}} ->
        encode_block(value, params.item_format, params.item_length, signed, params[:count])

      {:ok, %Info{format: format, length: len, signed: signed}} ->
        encode_by_format(format, len, value, signed)

      {:error, :unknown_di} ->
        if is_binary(value), do: {:ok, value}, else: {:error, :unknown_di}
    end
  end

  # =========================================================================
  # Table A.1 - Electric Energy (DI3 = 0x00)
  # =========================================================================

  @a1_tariff_types %{
    0x00 => {"组合有功", "kWh", true},
    0x01 => {"正向有功", "kWh", false},
    0x02 => {"反向有功", "kWh", false},
    0x03 => {"组合无功1", "kvarh", true},
    0x04 => {"组合无功2", "kvarh", true},
    0x05 => {"第一象限无功", "kvarh", false},
    0x06 => {"第二象限无功", "kvarh", false},
    0x07 => {"第三象限无功", "kvarh", false},
    0x08 => {"第四象限无功", "kvarh", false},
    0x09 => {"正向视在", "kVAh", false},
    0x0A => {"反向视在", "kVAh", false}
  }

  @a1_single_types %{
    # Phase A
    0x15 => {"A相正向有功", "kWh", false},
    0x16 => {"A相反向有功", "kWh", false},
    0x17 => {"A相组合无功1", "kvarh", true},
    0x18 => {"A相组合无功2", "kvarh", true},
    0x19 => {"A相第一象限无功", "kvarh", false},
    0x1A => {"A相第二象限无功", "kvarh", false},
    0x1B => {"A相第三象限无功", "kvarh", false},
    0x1C => {"A相第四象限无功", "kvarh", false},
    0x1D => {"A相正向视在", "kVAh", false},
    0x1E => {"A相反向视在", "kVAh", false},
    0x1F => {"A相关联", "kWh", false},
    0x20 => {"A相正向有功基波", "kWh", false},
    0x21 => {"A相反向有功基波", "kWh", false},
    0x22 => {"A相正向有功谐波", "kWh", false},
    0x23 => {"A相反向有功谐波", "kWh", false},
    0x24 => {"A相铜损有功电能补偿量", "kWh", false},
    0x25 => {"A相铁损有功电能补偿量", "kWh", false},
    # Phase B
    0x29 => {"B相正向有功", "kWh", false},
    0x2A => {"B相反向有功", "kWh", false},
    0x2B => {"B相组合无功1", "kvarh", true},
    0x2C => {"B相组合无功2", "kvarh", true},
    0x2D => {"B相第一象限无功", "kvarh", false},
    0x2E => {"B相第二象限无功", "kvarh", false},
    0x2F => {"B相第三象限无功", "kvarh", false},
    0x30 => {"B相第四象限无功", "kvarh", false},
    0x31 => {"B相正向视在", "kVAh", false},
    0x32 => {"B相反向视在", "kVAh", false},
    0x33 => {"B相关联", "kWh", false},
    0x34 => {"B相正向有功基波", "kWh", false},
    0x35 => {"B相反向有功基波", "kWh", false},
    0x36 => {"B相正向有功谐波", "kWh", false},
    0x37 => {"B相反向有功谐波", "kWh", false},
    0x38 => {"B相铜损有功电能补偿量", "kWh", false},
    0x39 => {"B相铁损有功电能补偿量", "kWh", false},
    # Phase C
    0x3D => {"C相正向有功", "kWh", false},
    0x3E => {"C相反向有功", "kWh", false},
    0x3F => {"C相组合无功1", "kvarh", true},
    0x40 => {"C相组合无功2", "kvarh", true},
    0x41 => {"C相第一象限无功", "kvarh", false},
    0x42 => {"C相第二象限无功", "kvarh", false},
    0x43 => {"C相第三象限无功", "kvarh", false},
    0x44 => {"C相第四象限无功", "kvarh", false},
    0x45 => {"C相正向视在", "kVAh", false},
    0x46 => {"C相反向视在", "kVAh", false},
    0x47 => {"C相关联", "kWh", false},
    0x48 => {"C相正向有功基波", "kWh", false},
    0x49 => {"C相反向有功基波", "kWh", false},
    0x4A => {"C相正向有功谐波", "kWh", false},
    0x4B => {"C相反向有功谐波", "kWh", false},
    0x4C => {"C相铜损有功电能补偿量", "kWh", false},
    0x4D => {"C相铁损有功电能补偿量", "kWh", false},
    # Total special energies
    0x80 => {"关联总", "kWh", false},
    0x81 => {"正向有功基波总", "kWh", false},
    0x82 => {"反向有功基波总", "kWh", false},
    0x83 => {"正向有功谐波总", "kWh", false},
    0x84 => {"反向有功谐波总", "kWh", false},
    0x85 => {"铜损有功电能总补偿量", "kWh", false},
    0x86 => {"铁损有功电能总补偿量", "kWh", false}
  }

  defp lookup_energy(_di_int, _di2, _di1, di0) when di0 > 0x0C, do: {:error, :unknown_di}

  defp lookup_energy(di_int, di2, di1, di0) do
    settlement = settlement_name(di0)

    cond do
      Map.has_key?(@a1_tariff_types, di2) and (di1 in 0x00..0x3F or di1 == 0xFF) ->
        {energy_type, unit, signed} = @a1_tariff_types[di2]
        tariff = tariff_name(di1)
        name = "#{settlement}#{energy_type}#{tariff}电能"

        if di1 == 0xFF do
          {:ok,
           %Info{
             di: di_int,
             name: name,
             category: :energy,
             format: :block,
             length: 0,
             unit: unit,
             rdwr: :ro,
             signed: signed,
             params: %{
               settlement: di0,
               tariff: di1,
               type: di2,
               item_format: :xxxxxx_xx,
               item_length: 4,
               count: :variable
             }
           }}
        else
          {:ok,
           %Info{
             di: di_int,
             name: name,
             category: :energy,
             format: :xxxxxx_xx,
             length: 4,
             unit: unit,
             rdwr: :ro,
             signed: signed,
             params: %{settlement: di0, tariff: di1, type: di2}
           }}
        end

      Map.has_key?(@a1_single_types, di2) and di1 == 0x00 ->
        {energy_type, unit, signed} = @a1_single_types[di2]

        suffix =
          if String.ends_with?(energy_type, "补偿量"), do: "", else: "电能"

        {:ok,
         %Info{
           di: di_int,
           name: "#{settlement}#{energy_type}#{suffix}",
           category: :energy,
           format: :xxxxxx_xx,
           length: 4,
           unit: unit,
           rdwr: :ro,
           signed: signed,
           params: %{settlement: di0, tariff: 0, type: di2}
         }}

      true ->
        {:error, :unknown_di}
    end
  end

  # =========================================================================
  # Table A.2 - Maximum Demand (DI3 = 0x01)
  # =========================================================================

  @a2_tariff_types %{
    0x01 => {"正向有功", "kW"},
    0x02 => {"反向有功", "kW"},
    0x03 => {"组合无功1", "kvar"},
    0x04 => {"组合无功2", "kvar"},
    0x05 => {"第一象限无功", "kvar"},
    0x06 => {"第二象限无功", "kvar"},
    0x07 => {"第三象限无功", "kvar"},
    0x08 => {"第四象限无功", "kvar"},
    0x09 => {"正向视在", "kVA"},
    0x0A => {"反向视在", "kVA"}
  }

  @a2_phase_types %{
    # Phase A
    0x15 => {"A相正向有功", "kW"},
    0x16 => {"A相反向有功", "kW"},
    0x17 => {"A相组合无功1", "kvar"},
    0x18 => {"A相组合无功2", "kvar"},
    0x19 => {"A相第一象限无功", "kvar"},
    0x1A => {"A相第二象限无功", "kvar"},
    0x1B => {"A相第三象限无功", "kvar"},
    0x1C => {"A相第四象限无功", "kvar"},
    0x1D => {"A相正向视在", "kVA"},
    0x1E => {"A相反向视在", "kVA"},
    # Phase B
    0x29 => {"B相正向有功", "kW"},
    0x2A => {"B相反向有功", "kW"},
    0x2B => {"B相组合无功1", "kvar"},
    0x2C => {"B相组合无功2", "kvar"},
    0x2D => {"B相第一象限无功", "kvar"},
    0x2E => {"B相第二象限无功", "kvar"},
    0x2F => {"B相第三象限无功", "kvar"},
    0x30 => {"B相第四象限无功", "kvar"},
    0x31 => {"B相正向视在", "kVA"},
    0x32 => {"B相反向视在", "kVA"},
    # Phase C
    0x3D => {"C相正向有功", "kW"},
    0x3E => {"C相反向有功", "kW"},
    0x3F => {"C相组合无功1", "kvar"},
    0x40 => {"C相组合无功2", "kvar"},
    0x41 => {"C相第一象限无功", "kvar"},
    0x42 => {"C相第二象限无功", "kvar"},
    0x43 => {"C相第三象限无功", "kvar"},
    0x44 => {"C相第四象限无功", "kvar"},
    0x45 => {"C相正向视在", "kVA"},
    0x46 => {"C相反向视在", "kVA"}
  }

  defp lookup_demand(_di_int, _di2, _di1, di0) when di0 > 0x0C, do: {:error, :unknown_di}

  defp lookup_demand(di_int, di2, di1, di0) do
    settlement = settlement_name(di0)

    cond do
      Map.has_key?(@a2_tariff_types, di2) and (di1 in 0x00..0x3F or di1 == 0xFF) ->
        {demand_type, unit} = @a2_tariff_types[di2]
        tariff = tariff_name(di1)
        name = "#{settlement}#{demand_type}#{tariff}最大需量及发生时间"

        if di1 == 0xFF do
          {:ok,
           %Info{
             di: di_int,
             name: name,
             category: :demand,
             format: :block,
             length: 0,
             unit: unit,
             rdwr: :ro,
             params: %{
               settlement: di0,
               tariff: di1,
               type: di2,
               item_format: :demand_and_time,
               item_length: 8,
               count: :variable
             }
           }}
        else
          {:ok,
           %Info{
             di: di_int,
             name: name,
             category: :demand,
             format: :demand_and_time,
             length: 8,
             unit: unit,
             rdwr: :ro,
             params: %{settlement: di0, tariff: di1, type: di2}
           }}
        end

      Map.has_key?(@a2_phase_types, di2) and di1 == 0x00 ->
        {demand_type, unit} = @a2_phase_types[di2]

        {:ok,
         %Info{
           di: di_int,
           name: "#{settlement}#{demand_type}最大需量及发生时间",
           category: :demand,
           format: :demand_and_time,
           length: 8,
           unit: unit,
           rdwr: :ro,
           params: %{settlement: di0, tariff: 0, type: di2}
         }}

      true ->
        {:error, :unknown_di}
    end
  end

  # =========================================================================
  # Table A.3 - Instantaneous Variables (DI3 = 0x02)
  # =========================================================================

  defp lookup_variable(di_int, di2, di1, di0) do
    case {di2, di1, di0} do
      # Voltage: XXX.X V (2 bytes)
      {0x01, 0x01, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "A相电压",
           category: :variable,
           format: :xxx_x,
           length: 2,
           unit: "V",
           rdwr: :ro
         }}

      {0x01, 0x02, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "B相电压",
           category: :variable,
           format: :xxx_x,
           length: 2,
           unit: "V",
           rdwr: :ro
         }}

      {0x01, 0x03, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "C相电压",
           category: :variable,
           format: :xxx_x,
           length: 2,
           unit: "V",
           rdwr: :ro
         }}

      {0x01, 0xFF, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "电压数据块",
           category: :variable,
           format: :block,
           length: 6,
           unit: "V",
           rdwr: :ro,
           params: %{item_format: :xxx_x, item_length: 2, count: 3}
         }}

      # Current: ±XXX.XXX A (3 bytes, signed)
      {0x02, 0x01, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "A相电流",
           category: :variable,
           format: :xxx_xxx,
           length: 3,
           unit: "A",
           rdwr: :ro,
           signed: true
         }}

      {0x02, 0x02, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "B相电流",
           category: :variable,
           format: :xxx_xxx,
           length: 3,
           unit: "A",
           rdwr: :ro,
           signed: true
         }}

      {0x02, 0x03, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "C相电流",
           category: :variable,
           format: :xxx_xxx,
           length: 3,
           unit: "A",
           rdwr: :ro,
           signed: true
         }}

      {0x02, 0xFF, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "电流数据块",
           category: :variable,
           format: :block,
           length: 9,
           unit: "A",
           rdwr: :ro,
           signed: true,
           params: %{item_format: :xxx_xxx, item_length: 3, count: 3}
         }}

      # Active Power: ±XX.XXXX kW (3 bytes, signed)
      {0x03, 0x00, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时总有功功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kW",
           rdwr: :ro,
           signed: true
         }}

      {0x03, 0x01, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时A相有功功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kW",
           rdwr: :ro,
           signed: true
         }}

      {0x03, 0x02, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时B相有功功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kW",
           rdwr: :ro,
           signed: true
         }}

      {0x03, 0x03, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时C相有功功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kW",
           rdwr: :ro,
           signed: true
         }}

      {0x03, 0xFF, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时有功功率数据块",
           category: :variable,
           format: :block,
           length: 12,
           unit: "kW",
           rdwr: :ro,
           signed: true,
           params: %{item_format: :xx_xxxx, item_length: 3, count: 4}
         }}

      # Reactive Power: ±XX.XXXX kvar (3 bytes, signed)
      {0x04, 0x00, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时总无功功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kvar",
           rdwr: :ro,
           signed: true
         }}

      {0x04, 0x01, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时A相无功功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kvar",
           rdwr: :ro,
           signed: true
         }}

      {0x04, 0x02, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时B相无功功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kvar",
           rdwr: :ro,
           signed: true
         }}

      {0x04, 0x03, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时C相无功功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kvar",
           rdwr: :ro,
           signed: true
         }}

      {0x04, 0xFF, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时无功功率数据块",
           category: :variable,
           format: :block,
           length: 12,
           unit: "kvar",
           rdwr: :ro,
           signed: true,
           params: %{item_format: :xx_xxxx, item_length: 3, count: 4}
         }}

      # Apparent Power: XX.XXXX kVA (3 bytes)
      {0x05, 0x00, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时总视在功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kVA",
           rdwr: :ro
         }}

      {0x05, 0x01, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时A相视在功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kVA",
           rdwr: :ro
         }}

      {0x05, 0x02, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时B相视在功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kVA",
           rdwr: :ro
         }}

      {0x05, 0x03, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时C相视在功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kVA",
           rdwr: :ro
         }}

      {0x05, 0xFF, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "瞬时视在功率数据块",
           category: :variable,
           format: :block,
           length: 12,
           unit: "kVA",
           rdwr: :ro,
           params: %{item_format: :xx_xxxx, item_length: 3, count: 4}
         }}

      # Power Factor: ±X.XXX (2 bytes, signed)
      {0x06, 0x00, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "总功率因数",
           category: :variable,
           format: :x_xxx,
           length: 2,
           unit: "",
           rdwr: :ro,
           signed: true
         }}

      {0x06, 0x01, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "A相功率因数",
           category: :variable,
           format: :x_xxx,
           length: 2,
           unit: "",
           rdwr: :ro,
           signed: true
         }}

      {0x06, 0x02, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "B相功率因数",
           category: :variable,
           format: :x_xxx,
           length: 2,
           unit: "",
           rdwr: :ro,
           signed: true
         }}

      {0x06, 0x03, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "C相功率因数",
           category: :variable,
           format: :x_xxx,
           length: 2,
           unit: "",
           rdwr: :ro,
           signed: true
         }}

      {0x06, 0xFF, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "功率因数数据块",
           category: :variable,
           format: :block,
           length: 8,
           unit: "",
           rdwr: :ro,
           signed: true,
           params: %{item_format: :x_xxx, item_length: 2, count: 4}
         }}

      # Phase angles: XXX.X° (2 bytes)
      {0x07, 0x01, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "A相电压夹角",
           category: :variable,
           format: :xxx_x,
           length: 2,
           unit: "°",
           rdwr: :ro
         }}

      {0x07, 0x02, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "B相电压夹角",
           category: :variable,
           format: :xxx_x,
           length: 2,
           unit: "°",
           rdwr: :ro
         }}

      {0x07, 0x03, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "C相电压夹角",
           category: :variable,
           format: :xxx_x,
           length: 2,
           unit: "°",
           rdwr: :ro
         }}

      {0x07, 0xFF, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "相角数据块",
           category: :variable,
           format: :block,
           length: 6,
           unit: "°",
           rdwr: :ro,
           params: %{item_format: :xxx_x, item_length: 2, count: 3}
         }}

      # Voltage waveform distortion: XX.XX % (2 bytes)
      {0x08, phase, 0x00} when phase in 0x01..0x03 ->
        {:ok,
         %Info{
           di: di_int,
           name: "#{phase_label(phase)}电压波形失真度",
           category: :variable,
           format: :xx_xx,
           length: 2,
           unit: "%",
           rdwr: :ro
         }}

      {0x08, 0xFF, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "电压波形失真度数据块",
           category: :variable,
           format: :block,
           length: 6,
           unit: "%",
           rdwr: :ro,
           params: %{item_format: :xx_xx, item_length: 2, count: 3}
         }}

      # Current waveform distortion: XX.XX % (2 bytes)
      {0x09, phase, 0x00} when phase in 0x01..0x03 ->
        {:ok,
         %Info{
           di: di_int,
           name: "#{phase_label(phase)}电流波形失真度",
           category: :variable,
           format: :xx_xx,
           length: 2,
           unit: "%",
           rdwr: :ro
         }}

      {0x09, 0xFF, 0x00} ->
        {:ok,
         %Info{
           di: di_int,
           name: "电流波形失真度数据块",
           category: :variable,
           format: :block,
           length: 6,
           unit: "%",
           rdwr: :ro,
           params: %{item_format: :xx_xx, item_length: 2, count: 3}
         }}

      # Voltage harmonic content (1..21 & block): XX.XX % (2 bytes)
      {0x0A, phase, h} when phase in 0x01..0x03 and h in 0x01..0x15 ->
        {:ok,
         %Info{
           di: di_int,
           name: "#{phase_label(phase)}电压#{h}次谐波含量",
           category: :variable,
           format: :xx_xx,
           length: 2,
           unit: "%",
           rdwr: :ro,
           params: %{phase: phase, harmonic: h}
         }}

      {0x0A, phase, 0xFF} when phase in 0x01..0x03 ->
        {:ok,
         %Info{
           di: di_int,
           name: "#{phase_label(phase)}电压谐波含量数据块",
           category: :variable,
           format: :block,
           length: 42,
           unit: "%",
           rdwr: :ro,
           params: %{phase: phase, item_format: :xx_xx, item_length: 2, count: 21}
         }}

      # Current harmonic content (1..21 & block): XX.XX % (2 bytes)
      {0x0B, phase, h} when phase in 0x01..0x03 and h in 0x01..0x15 ->
        {:ok,
         %Info{
           di: di_int,
           name: "#{phase_label(phase)}电流#{h}次谐波含量",
           category: :variable,
           format: :xx_xx,
           length: 2,
           unit: "%",
           rdwr: :ro,
           params: %{phase: phase, harmonic: h}
         }}

      {0x0B, phase, 0xFF} when phase in 0x01..0x03 ->
        {:ok,
         %Info{
           di: di_int,
           name: "#{phase_label(phase)}电流谐波含量数据块",
           category: :variable,
           format: :block,
           length: 42,
           unit: "%",
           rdwr: :ro,
           params: %{phase: phase, item_format: :xx_xx, item_length: 2, count: 21}
         }}

      # Standard miscellaneous variables (0x02800001..0x0280000A)
      {0x80, 0x00, 0x01} ->
        {:ok,
         %Info{
           di: di_int,
           name: "零线电流",
           category: :variable,
           format: :xxx_xxx,
           length: 3,
           unit: "A",
           rdwr: :ro,
           signed: true
         }}

      {0x80, 0x00, 0x02} ->
        {:ok,
         %Info{
           di: di_int,
           name: "电网频率",
           category: :variable,
           format: :xx_xx,
           length: 2,
           unit: "Hz",
           rdwr: :ro
         }}

      {0x80, 0x00, 0x03} ->
        {:ok,
         %Info{
           di: di_int,
           name: "一分钟有功总平均功率",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kW",
           rdwr: :ro,
           signed: true
         }}

      {0x80, 0x00, 0x04} ->
        {:ok,
         %Info{
           di: di_int,
           name: "当前有功需量",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kW",
           rdwr: :ro,
           signed: true
         }}

      {0x80, 0x00, 0x05} ->
        {:ok,
         %Info{
           di: di_int,
           name: "当前无功需量",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kvar",
           rdwr: :ro,
           signed: true
         }}

      {0x80, 0x00, 0x06} ->
        {:ok,
         %Info{
           di: di_int,
           name: "当前视在需量",
           category: :variable,
           format: :xx_xxxx,
           length: 3,
           unit: "kVA",
           rdwr: :ro
         }}

      {0x80, 0x00, 0x07} ->
        {:ok,
         %Info{
           di: di_int,
           name: "表内温度",
           category: :variable,
           format: :xxx_x,
           length: 2,
           unit: "℃",
           rdwr: :ro,
           signed: true
         }}

      {0x80, 0x00, 0x08} ->
        {:ok,
         %Info{
           di: di_int,
           name: "时钟电池电压(内部)",
           category: :variable,
           format: :xx_xx,
           length: 2,
           unit: "V",
           rdwr: :ro
         }}

      {0x80, 0x00, 0x09} ->
        {:ok,
         %Info{
           di: di_int,
           name: "停电抄表电池电压(外部)",
           category: :variable,
           format: :xx_xx,
           length: 2,
           unit: "V",
           rdwr: :ro
         }}

      {0x80, 0x00, 0x0A} ->
        {:ok,
         %Info{
           di: di_int,
           name: "内部电池工作时间",
           category: :variable,
           format: :xxxxxxxx,
           length: 4,
           unit: "min",
           rdwr: :ro
         }}

      _ ->
        {:error, :unknown_di}
    end
  end

  # =========================================================================
  # Table A.4 - Event Records (DI3 = 0x03)
  # =========================================================================

  @a4_phase_event_summaries %{
    0x01 => "失压总次数及总累计时间",
    0x02 => "欠压总次数及总累计时间",
    0x03 => "过压总次数及总累计时间",
    0x04 => "断相总次数及总累计时间",
    0x0B => "失流总次数及总累计时间",
    0x0C => "过流总次数及总累计时间",
    0x0D => "断流总次数及总累计时间",
    0x0E => "潮流反向总次数及总累计时间",
    0x0F => "过载总次数及总累计时间"
  }

  @a4_total_event_counters %{
    {0x11, 0x00, 0x00} => "掉电总次数",
    {0x30, 0x00, 0x00} => "编程总次数",
    {0x30, 0x01, 0x00} => "电表清零总次数",
    {0x30, 0x02, 0x00} => "需量清零总次数",
    {0x30, 0x03, 0x00} => "事件清零总次数",
    {0x30, 0x04, 0x00} => "校时总次数",
    {0x30, 0x05, 0x00} => "时段表编程总次数",
    {0x30, 0x06, 0x00} => "时区表编程总次数",
    {0x30, 0x07, 0x00} => "周休日编程总次数",
    {0x30, 0x08, 0x00} => "节假日编程总次数",
    {0x30, 0x09, 0x00} => "有功组合方式编程总次数",
    {0x30, 0x0A, 0x00} => "无功组合方式1编程总次数",
    {0x30, 0x0B, 0x00} => "无功组合方式2编程总次数",
    {0x30, 0x0C, 0x00} => "结算日编程总次数",
    {0x30, 0x0D, 0x00} => "开表盖总次数",
    {0x30, 0x0E, 0x00} => "开端钮盒总次数"
  }

  defp lookup_event(di_int, di2, di1, di0) do
    cond do
      Map.has_key?(@a4_phase_event_summaries, di2) and di1 == 0x00 and di0 == 0x00 ->
        {:ok,
         %Info{
           di: di_int,
           name: @a4_phase_event_summaries[di2],
           category: :event,
           format: :block,
           length: 18,
           unit: nil,
           rdwr: :ro,
           params: %{di2: di2, di1: di1, di0: di0, item_format: :xxxxxx, item_length: 3, count: 6}
         }}

      di2 in [0x05, 0x06, 0x07, 0x08, 0x09, 0x0A] and di1 == 0x00 and di0 == 0x00 ->
        summary_name =
          case di2 do
            0x05 -> "全失压总次数及总累计时间"
            0x06 -> "辅助电源失电总次数及总累计时间"
            0x07 -> "电压逆相序总次数及总累计时间"
            0x08 -> "电流逆相序总次数及总累计时间"
            0x09 -> "电压不平衡总次数及总累计时间"
            0x0A -> "电流不平衡总次数及总累计时间"
          end

        {:ok,
         %Info{
           di: di_int,
           name: summary_name,
           category: :event,
           format: :block,
           length: 6,
           unit: nil,
           rdwr: :ro,
           params: %{di2: di2, di1: di1, di0: di0, item_format: :xxxxxx, item_length: 3, count: 2}
         }}

      Map.has_key?(@a4_total_event_counters, {di2, di1, di0}) ->
        {:ok,
         %Info{
           di: di_int,
           name: @a4_total_event_counters[{di2, di1, di0}],
           category: :event,
           format: :xxxxxx,
           length: 3,
           unit: "次",
           rdwr: :ro,
           params: %{di2: di2, di1: di1, di0: di0}
         }}

      di2 == 0x11 and di1 == 0x00 and di0 in 0x01..0x0A ->
        {:ok,
         %Info{
           di: di_int,
           name: "上#{di0}次掉电发生及结束时刻",
           category: :event,
           format: :block,
           length: 12,
           unit: nil,
           rdwr: :ro,
           params: %{
             di2: di2,
             di1: di1,
             di0: di0,
             item_format: :yymmddhhmmss,
             item_length: 6,
             count: 2
           }
         }}

      true ->
        name = "事件记录(0x#{Integer.to_string(di_int, 16)})"

        {:ok,
         %Info{
           di: di_int,
           name: name,
           category: :event,
           format: :raw,
           length: 0,
           unit: nil,
           rdwr: :ro,
           params: %{di2: di2, di1: di1, di0: di0}
         }}
    end
  end

  # =========================================================================
  # Table A.5 - Parameters (DI3 = 0x04)
  # =========================================================================
  defp lookup_param(di_int, di2, di1, di0) do
    case {di2, di1, di0} do
      {0x00, 0x01, 0x01} ->
        {:ok,
         %Info{
           di: di_int,
           name: "日期及星期",
           category: :param,
           format: :yymmddww,
           length: 4,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x01, 0x02} ->
        {:ok,
         %Info{
           di: di_int,
           name: "时间",
           category: :param,
           format: :hhmmss,
           length: 3,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x01, 0x03} ->
        {:ok,
         %Info{
           di: di_int,
           name: "最大需量周期",
           category: :param,
           format: :nn,
           length: 1,
           unit: "min",
           rdwr: :rw
         }}

      {0x00, 0x01, 0x04} ->
        {:ok,
         %Info{
           di: di_int,
           name: "滑差时间",
           category: :param,
           format: :nn,
           length: 1,
           unit: "min",
           rdwr: :rw
         }}

      {0x00, 0x01, 0x05} ->
        {:ok,
         %Info{
           di: di_int,
           name: "校表脉冲宽度",
           category: :param,
           format: :nnnn,
           length: 2,
           unit: "ms",
           rdwr: :rw
         }}

      {0x00, 0x01, 0x06} ->
        {:ok,
         %Info{
           di: di_int,
           name: "两套时区表切换时间",
           category: :param,
           format: :yymmddhhmm,
           length: 5,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x01, 0x07} ->
        {:ok,
         %Info{
           di: di_int,
           name: "两套日时段表切换时间",
           category: :param,
           format: :yymmddhhmm,
           length: 5,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x02, idx} when idx in 0x01..0x07 ->
        param_names = %{
          0x01 => "年时区数",
          0x02 => "日时段表数",
          0x03 => "日时段数",
          0x04 => "费率数",
          0x05 => "公共假日数",
          0x06 => "谐波分析次数",
          0x07 => "阶梯数"
        }

        {:ok,
         %Info{
           di: di_int,
           name: param_names[idx],
           category: :param,
           format: :nn,
           length: 1,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x03, 0x06} ->
        {:ok,
         %Info{
           di: di_int,
           name: "电流互感器变比(CT)",
           category: :param,
           format: :xxxxxx,
           length: 3,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x03, 0x07} ->
        {:ok,
         %Info{
           di: di_int,
           name: "电压互感器变比(PT)",
           category: :param,
           format: :xxxxxx,
           length: 3,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x04, 0x01} ->
        {:ok,
         %Info{
           di: di_int,
           name: "通信地址",
           category: :param,
           format: :address,
           length: 6,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x04, 0x02} ->
        {:ok,
         %Info{
           di: di_int,
           name: "表号",
           category: :param,
           format: :address,
           length: 6,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x04, 0x03} ->
        {:ok,
         %Info{
           di: di_int,
           name: "资产管理编码",
           category: :param,
           format: :ascii,
           length: 32,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x04, idx} when idx in 0x04..0x0D ->
        ascii_specs = %{
          0x04 => {"额定电压", 6},
          0x05 => {"额定电流/基本电流", 6},
          0x06 => {"最大电流", 6},
          0x07 => {"有功准确度等级", 4},
          0x08 => {"无功准确度等级", 4},
          0x09 => {"电表有功常数", 3},
          0x0A => {"电表无功常数", 3},
          0x0B => {"电表型号", 10},
          0x0C => {"生产日期", 10},
          0x0D => {"协议版本号", 16}
        }

        {label, byte_len} = ascii_specs[idx]

        {:ok,
         %Info{
           di: di_int,
           name: label,
           category: :param,
           format: :ascii,
           length: byte_len,
           unit: nil,
           rdwr: :ro
         }}

      {0x00, 0x04, 0x0E} ->
        {:ok,
         %Info{
           di: di_int,
           name: "有功电能常数",
           category: :param,
           format: :xxxxxx,
           length: 3,
           unit: "imp/kWh",
           rdwr: :rw
         }}

      {0x00, 0x04, 0x0F} ->
        {:ok,
         %Info{
           di: di_int,
           name: "无功电能常数",
           category: :param,
           format: :xxxxxx,
           length: 3,
           unit: "imp/kvarh",
           rdwr: :rw
         }}

      {0x00, 0x05, idx} when idx in 0x01..0x07 ->
        {:ok,
         %Info{
           di: di_int,
           name: "电表运行状态字#{idx}",
           category: :param,
           format: :hex,
           length: 2,
           unit: nil,
           rdwr: :ro
         }}

      {0x00, 0x05, 0xFF} ->
        {:ok,
         %Info{
           di: di_int,
           name: "电表运行状态字数据块",
           category: :param,
           format: :block,
           length: 14,
           unit: nil,
           rdwr: :ro,
           params: %{item_format: :hex, item_length: 2, count: 7}
         }}

      {0x00, 0x06, idx} when idx in 0x01..0x03 ->
        comb_names = %{0x01 => "有功组合方式特征字", 0x02 => "无功组合方式1特征字", 0x03 => "无功组合方式2特征字"}

        {:ok,
         %Info{
           di: di_int,
           name: comb_names[idx],
           category: :param,
           format: :hex,
           length: 1,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x07, idx} when idx in 0x01..0x05 ->
        port_names = %{
          0x01 => "调制型红外光口通信速率特征字",
          0x02 => "接触式红外光口通信速率特征字",
          0x03 => "通信口1通信速率特征字",
          0x04 => "通信口2通信速率特征字",
          0x05 => "通信口3通信速率特征字"
        }

        {:ok,
         %Info{
           di: di_int,
           name: port_names[idx],
           category: :param,
           format: :hex,
           length: 1,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x0B, idx} when idx in 0x01..0x03 ->
        {:ok,
         %Info{
           di: di_int,
           name: "每月第#{idx}结算日",
           category: :param,
           format: :ddhh,
           length: 2,
           unit: nil,
           rdwr: :rw
         }}

      {0x00, 0x0C, idx} when idx in 0x01..0x0A ->
        {:ok,
         %Info{
           di: di_int,
           name: "#{idx - 1}级密码",
           category: :param,
           format: :hex,
           length: 4,
           unit: nil,
           rdwr: :rw
         }}

      _ ->
        {:ok,
         %Info{
           di: di_int,
           name: "参变量(0x#{Integer.to_string(di_int, 16)})",
           category: :param,
           format: :raw,
           length: 0,
           unit: nil,
           rdwr: :rw
         }}
    end
  end

  # =========================================================================
  # Table A.6 & A.7 - Freeze & Load
  # =========================================================================

  @a6_freeze_types %{
    0x00 => "定时冻结",
    0x01 => "瞬时冻结",
    0x02 => "两套时区表切换冻结",
    0x03 => "两套日时段表切换冻结",
    0x04 => "整点冻结",
    0x06 => "日冻结"
  }

  defp lookup_freeze(di_int, di2, di1, di0) do
    case Map.get(@a6_freeze_types, di2) do
      nil ->
        fallback_freeze(di_int, di2, di1, di0)

      freeze_type ->
        prefix = "上#{di0}次#{freeze_type}"

        case di1 do
          0x00 when di0 > 0 ->
            {:ok,
             %Info{
               di: di_int,
               name: "#{prefix}时间",
               category: :freeze,
               format: :yymmddhhmm,
               length: 5,
               unit: nil,
               rdwr: :ro,
               params: %{di2: di2, di1: di1, di0: di0}
             }}

          idx when idx in 0x01..0x08 and di0 > 0 ->
            {label, unit, signed} =
              case idx do
                0x01 -> {"正向有功电能数据块", "kWh", false}
                0x02 -> {"反向有功电能数据块", "kWh", false}
                0x03 -> {"组合无功1电能数据块", "kvarh", true}
                0x04 -> {"组合无功2电能数据块", "kvarh", true}
                0x05 -> {"第一象限无功电能数据块", "kvarh", false}
                0x06 -> {"第二象限无功电能数据块", "kvarh", false}
                0x07 -> {"第三象限无功电能数据块", "kvarh", false}
                0x08 -> {"第四象限无功电能数据块", "kvarh", false}
              end

            {:ok,
             %Info{
               di: di_int,
               name: "#{prefix}#{label}",
               category: :freeze,
               format: :block,
               length: 0,
               unit: unit,
               rdwr: :ro,
               signed: signed,
               params: %{
                 di2: di2,
                 di1: di1,
                 di0: di0,
                 item_format: :xxxxxx_xx,
                 item_length: 4,
                 count: :variable
               }
             }}

          idx when idx in [0x09, 0x0A] and di0 > 0 ->
            label = if idx == 0x09, do: "正向有功最大需量及发生时间数据块", else: "反向有功最大需量及发生时间数据块"

            {:ok,
             %Info{
               di: di_int,
               name: "#{prefix}#{label}",
               category: :freeze,
               format: :block,
               length: 0,
               unit: "kW",
               rdwr: :ro,
               params: %{
                 di2: di2,
                 di1: di1,
                 di0: di0,
                 item_format: :demand_and_time,
                 item_length: 8,
                 count: :variable
               }
             }}

          0x10 when di0 > 0 ->
            {:ok,
             %Info{
               di: di_int,
               name: "#{prefix}变量数据块",
               category: :freeze,
               format: :block,
               length: 24,
               unit: "kW/kvar",
               rdwr: :ro,
               signed: true,
               params: %{
                 di2: di2,
                 di1: di1,
                 di0: di0,
                 item_format: :xx_xxxx,
                 item_length: 3,
                 count: 8
               }
             }}

          _ ->
            fallback_freeze(di_int, di2, di1, di0)
        end
    end
  end

  defp fallback_freeze(di_int, di2, di1, di0) do
    {:ok,
     %Info{
       di: di_int,
       name: "冻结数据(0x#{Integer.to_string(di_int, 16)})",
       category: :freeze,
       format: :raw,
       length: 0,
       unit: nil,
       rdwr: :ro,
       params: %{di2: di2, di1: di1, di0: di0}
     }}
  end

  defp lookup_load(di_int, di2, di1, di0) do
    name = "负荷记录(0x#{Integer.to_string(di_int, 16)})"

    {:ok,
     %Info{
       di: di_int,
       name: name,
       category: :load,
       format: :raw,
       length: 0,
       unit: nil,
       rdwr: :ro,
       params: %{di2: di2, di1: di1, di0: di0}
     }}
  end

  # Helpers
  defp settlement_name(0), do: "(当前)"
  defp settlement_name(n) when n in 1..12, do: "(上#{n}结算日)"

  defp tariff_name(0), do: "总"
  defp tariff_name(0xFF), do: "数据块"
  defp tariff_name(n) when n in 1..63, do: "费率#{n}"

  defp phase_label(1), do: "A相"
  defp phase_label(2), do: "B相"
  defp phase_label(3), do: "C相"

  # =========================================================================
  # Block Encoding and Decoding
  # =========================================================================

  defp decode_block(<<>>, _item_format, _item_length, _signed, _expected_count), do: {:ok, <<>>}

  defp decode_block(payload, item_format, item_length, signed, expected_count)
       when is_binary(payload) and is_integer(item_length) and item_length > 0 do
    size = byte_size(payload)

    valid_size? =
      case expected_count do
        :variable -> size >= item_length and rem(size, item_length) == 0
        n when is_integer(n) -> size == n * item_length
        _ -> size >= item_length and rem(size, item_length) == 0
      end

    if valid_size? do
      decode_block_chunks(payload, item_format, item_length, signed, [])
    else
      {:ok, payload}
    end
  end

  defp decode_block_chunks(<<>>, _item_format, _item_length, _signed, acc) do
    {:ok, Enum.reverse(acc)}
  end

  defp decode_block_chunks(bytes, item_format, item_length, signed, acc) do
    <<chunk::bytes-size(^item_length), rest::binary>> = bytes

    case decode_by_format(item_format, chunk, signed) do
      {:ok, value} ->
        decode_block_chunks(rest, item_format, item_length, signed, [value | acc])

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp encode_block(bytes, _item_format, _item_length, _signed, _expected_count)
       when is_binary(bytes),
       do: {:ok, bytes}

  defp encode_block(values, item_format, item_length, signed, expected_count)
       when is_list(values) and values != [] do
    if is_integer(expected_count) and length(values) != expected_count do
      {:error, {:invalid_block_length, expected: expected_count, got: length(values)}}
    else
      Enum.reduce_while(values, {:ok, <<>>}, fn val, {:ok, acc} ->
        case encode_by_format(item_format, item_length, val, signed) do
          {:ok, encoded} -> {:cont, {:ok, acc <> encoded}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp encode_block(val, _item_format, _item_length, _signed, _expected_count),
    do: {:error, {:unsupported_value, val}}

  # =========================================================================
  # Value Formats Encoding and Decoding
  # =========================================================================

  @doc "Decodes raw payload bytes by format atom."
  def decode_by_format(format, bytes, signed \\ false)

  def decode_by_format(:xxxxxx_xx, bytes, signed) when byte_size(bytes) == 4 do
    safe_bcd_float(bytes, 2, signed)
  end

  def decode_by_format(:xxx_x, bytes, signed) when byte_size(bytes) == 2 do
    safe_bcd_float(bytes, 1, signed)
  end

  def decode_by_format(:xxx_xxx, bytes, signed) when byte_size(bytes) == 3 do
    safe_bcd_float(bytes, 3, signed)
  end

  def decode_by_format(:xx_xxxx, bytes, signed) when byte_size(bytes) == 3 do
    safe_bcd_float(bytes, 4, signed)
  end

  def decode_by_format(:x_xxx, bytes, signed) when byte_size(bytes) == 2 do
    safe_bcd_float(bytes, 3, signed)
  end

  def decode_by_format(:xx_xx, bytes, signed) when byte_size(bytes) == 2 do
    safe_bcd_float(bytes, 2, signed)
  end

  def decode_by_format(:nn, bytes, signed) when byte_size(bytes) == 1 do
    safe_bcd_int(bytes, signed)
  end

  def decode_by_format(:nnnn, bytes, signed) when byte_size(bytes) == 2 do
    safe_bcd_int(bytes, signed)
  end

  def decode_by_format(:xxxxxx, bytes, signed) when byte_size(bytes) == 3 do
    safe_bcd_int(bytes, signed)
  end

  def decode_by_format(:xxxxxxxx, bytes, signed) when byte_size(bytes) == 4 do
    safe_bcd_int(bytes, signed)
  end

  def decode_by_format(:yymmddhhmm, bytes, _signed) when byte_size(bytes) == 5 do
    BCD.decode_datetime_min(bytes)
  end

  def decode_by_format(:ddhh, <<hh_b, dd_b>>, _signed) do
    try do
      hour = BCD.bcd_to_int(hh_b)
      day = BCD.bcd_to_int(dd_b)

      if day in 1..31 and hour in 0..23 do
        {:ok, %{day: day, hour: hour}}
      else
        {:error, :invalid_ddhh}
      end
    rescue
      ArgumentError -> {:error, :invalid_bcd}
    end
  end

  def decode_by_format(
        :demand_and_time,
        <<val_bytes::bytes-size(3), time_bytes::bytes-size(5)>>,
        signed
      ) do
    with {:ok, val} <- safe_bcd_float(val_bytes, 4, signed) do
      case BCD.decode_datetime_min(time_bytes) do
        {:ok, dt} -> {:ok, %{demand: val, timestamp: dt}}
        _ -> {:ok, %{demand: val, raw_timestamp: time_bytes}}
      end
    end
  end

  def decode_by_format(:hhmmss, bytes, _signed) when byte_size(bytes) == 3 do
    BCD.decode_time(bytes)
  end

  def decode_by_format(:yymmddhhmmss, bytes, _signed) when byte_size(bytes) == 6 do
    BCD.decode_datetime(bytes)
  end

  def decode_by_format(:yymmddww, <<ww_b, d_b, m_b, y_b>>, _signed) do
    try do
      day = BCD.bcd_to_int(d_b)
      month = BCD.bcd_to_int(m_b)
      year = 2000 + BCD.bcd_to_int(y_b)
      weekday = BCD.bcd_to_int(ww_b)

      if weekday in 0..6 do
        with {:ok, date} <- Date.new(year, month, day) do
          {:ok, %{date: date, weekday: weekday}}
        end
      else
        {:error, :invalid_weekday}
      end
    rescue
      ArgumentError -> {:error, :invalid_bcd}
    end
  end

  def decode_by_format(:address, bytes, _signed) when byte_size(bytes) == 6 do
    {:ok, BCD.decode_address(bytes)}
  end

  def decode_by_format(:ascii, bytes, _signed) do
    {:ok, String.trim(bytes)}
  end

  def decode_by_format(:hex, bytes, _signed) do
    {:ok, Base.encode16(bytes)}
  end

  def decode_by_format(_, bytes, _signed), do: {:ok, bytes}

  @doc "Encodes value into raw payload bytes by format atom."
  def encode_by_format(format, len, val, signed \\ false)

  def encode_by_format(:xxxxxx_xx, 4, val, signed) when is_number(val),
    do: safe_encode_float(val, 4, 2, signed)

  def encode_by_format(:xxx_x, 2, val, signed) when is_number(val),
    do: safe_encode_float(val, 2, 1, signed)

  def encode_by_format(:xxx_xxx, 3, val, signed) when is_number(val),
    do: safe_encode_float(val, 3, 3, signed)

  def encode_by_format(:xx_xxxx, 3, val, signed) when is_number(val),
    do: safe_encode_float(val, 3, 4, signed)

  def encode_by_format(:x_xxx, 2, val, signed) when is_number(val),
    do: safe_encode_float(val, 2, 3, signed)

  def encode_by_format(:xx_xx, 2, val, signed) when is_number(val),
    do: safe_encode_float(val, 2, 2, signed)

  def encode_by_format(:nn, 1, val, signed) when is_integer(val),
    do: safe_encode_int(val, 1, signed)

  def encode_by_format(:nnnn, 2, val, signed) when is_integer(val),
    do: safe_encode_int(val, 2, signed)

  def encode_by_format(:xxxxxx, 3, val, signed) when is_integer(val),
    do: safe_encode_int(val, 3, signed)

  def encode_by_format(:xxxxxxxx, 4, val, signed) when is_integer(val),
    do: safe_encode_int(val, 4, signed)

  def encode_by_format(:yymmddhhmm, 5, dt, _signed), do: {:ok, BCD.encode_datetime_min(dt)}

  def encode_by_format(:ddhh, 2, %{day: d, hour: h}, _signed)
      when is_integer(d) and d in 1..31 and is_integer(h) and h in 0..23 do
    {:ok, <<BCD.int_to_bcd(h), BCD.int_to_bcd(d)>>}
  end

  def encode_by_format(:demand_and_time, 8, %{demand: val, timestamp: dt}, signed)
      when is_number(val) do
    with {:ok, val_bytes} <- safe_encode_float(val, 3, 4, signed) do
      {:ok, val_bytes <> BCD.encode_datetime_min(dt)}
    end
  end

  def encode_by_format(:demand_and_time, 8, %{demand: val, raw_timestamp: ts}, signed)
      when is_number(val) and is_binary(ts) and byte_size(ts) == 5 do
    with {:ok, val_bytes} <- safe_encode_float(val, 3, 4, signed) do
      {:ok, val_bytes <> ts}
    end
  end

  def encode_by_format(:yymmddww, 4, %{date: %Date{year: y, month: m, day: d}, weekday: w}, _)
      when is_integer(w) and w in 0..6 do
    {:ok,
     <<BCD.int_to_bcd(w), BCD.int_to_bcd(d), BCD.int_to_bcd(m), BCD.int_to_bcd(rem(y, 100))>>}
  end

  def encode_by_format(:address, 6, addr, _signed) when is_binary(addr),
    do: {:ok, BCD.encode_address(addr)}

  def encode_by_format(:hhmmss, 3, %Time{} = t, _signed), do: {:ok, BCD.encode_time(t)}
  def encode_by_format(:yymmddhhmmss, 6, dt, _signed), do: {:ok, BCD.encode_datetime(dt)}

  def encode_by_format(:hex, len, hex_str, _signed)
      when is_binary(hex_str) and byte_size(hex_str) == len * 2 do
    case Base.decode16(hex_str, case: :mixed) do
      {:ok, decoded} -> {:ok, decoded}
      :error -> {:error, {:invalid_hex, hex_str}}
    end
  end

  def encode_by_format(:ascii, len, str, _signed) when is_binary(str) and len > 0 do
    if byte_size(str) <= len do
      {:ok, String.pad_trailing(str, len, " ")}
    else
      {:error, {:value_too_long, max: len, got: byte_size(str)}}
    end
  end

  def encode_by_format(_format, _len, bytes, _signed) when is_binary(bytes), do: {:ok, bytes}
  def encode_by_format(_format, _len, val, _signed), do: {:error, {:unsupported_value, val}}

  defp safe_bcd_float(bytes, decimals, true) do
    {:ok, BCD.decode_signed_float(bytes, decimals, :little)}
  rescue
    ArgumentError -> {:error, :invalid_bcd}
  end

  defp safe_bcd_float(bytes, decimals, false) do
    {:ok, BCD.decode_float(bytes, decimals, :little)}
  rescue
    ArgumentError -> {:error, :invalid_bcd}
  end

  defp safe_bcd_int(bytes, true) do
    {:ok, BCD.decode_signed_integer(bytes, :little)}
  rescue
    ArgumentError -> {:error, :invalid_bcd}
  end

  defp safe_bcd_int(bytes, false) do
    {:ok, BCD.decode_integer(bytes, :little)}
  rescue
    ArgumentError -> {:error, :invalid_bcd}
  end

  defp safe_encode_float(val, byte_count, decimals, true) do
    {:ok, BCD.encode_signed_float(val, byte_count, decimals, :little)}
  rescue
    ArgumentError -> {:error, {:out_of_range, val}}
  end

  defp safe_encode_float(val, byte_count, decimals, false) when val >= 0 do
    {:ok, BCD.encode_float(val, byte_count, decimals, :little)}
  rescue
    ArgumentError -> {:error, {:out_of_range, val}}
  end

  defp safe_encode_float(val, _byte_count, _decimals, false),
    do: {:error, {:negative_unsigned_value, val}}

  defp safe_encode_int(val, byte_count, true) do
    {:ok, BCD.encode_signed_integer(val, byte_count, :little)}
  rescue
    ArgumentError -> {:error, {:out_of_range, val}}
  end

  defp safe_encode_int(val, byte_count, false) when val >= 0 do
    {:ok, BCD.encode_integer(val, byte_count, :little)}
  rescue
    ArgumentError -> {:error, {:out_of_range, val}}
  end

  defp safe_encode_int(val, _byte_count, false),
    do: {:error, {:negative_unsigned_value, val}}
end
