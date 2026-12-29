# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Rlp do
  @type rlp() :: binary() | [rlp()]

  @spec encode!(nil | binary() | maybe_improper_list() | non_neg_integer() | tuple()) :: binary()
  def encode!(x) do
    {iodata, _size} = encode_iolist!(x)
    :erlang.iolist_to_binary(iodata)
  end

  defp encode_iolist!(<<x>> = bin) when x < 0x80, do: {bin, 1}

  defp encode_iolist!(x) when is_binary(x) do
    with_length!(0x80, x, byte_size(x))
  end

  defp encode_iolist!(list) when is_list(list) do
    {items, size} = encode_list!(list, [], 0)
    with_length!(0xC0, items, size)
  end

  defp encode_iolist!(other) do
    encode_iolist!(do_encode!(other))
  end

  defp encode_list!([], acc, size), do: {:lists.reverse(acc), size}

  defp encode_list!([head | tail], acc, size) do
    {encoded, elem_size} = encode_iolist!(head)
    encode_list!(tail, [encoded | acc], size + elem_size)
  end

  defp with_length!(offset, data, size) when size <= 55 do
    {[offset + size | data], size + 1}
  end

  defp with_length!(offset, data, size) do
    bin = :binary.encode_unsigned(size)
    bin_size = byte_size(bin)
    {[bin_size + offset + 55, bin | data], size + bin_size + 1}
  end

  @spec decode!(binary()) :: rlp()
  def decode!(bin) do
    {term, ""} = do_decode!(bin)
    term
  end

  defp do_encode!(nil) do
    ""
  end

  defp do_encode!(struct) when is_struct(struct) do
    Map.from_struct(struct)
    |> Enum.map(fn {key, value} -> [Atom.to_string(key), value] end)
  end

  defp do_encode!(map) when is_map(map) do
    Map.to_list(map)
    |> Enum.map(fn {key, value} ->
      [if(is_atom(key), do: Atom.to_string(key), else: key), value]
    end)
  end

  defp do_encode!(tuple) when is_tuple(tuple) do
    :erlang.tuple_to_list(tuple)
  end

  defp do_encode!(bits) when is_bitstring(bits) do
    for <<x::size(1) <- bits>>, do: if(x == 1, do: "1", else: "0"), into: ""
  end

  defp do_encode!(0) do
    # Sucks but this is the quasi standard by Go and Node.js
    # This is why we have bin2num
    ""
  end

  defp do_encode!(num) when is_integer(num) do
    :binary.encode_unsigned(num)
  end

  defp do_decode!(<<x::unsigned-size(8), rest::binary>>) when x <= 0x7F do
    {<<x::unsigned>>, rest}
  end

  defp do_decode!(<<head::unsigned-size(8), rest::binary>>) when head <= 0xB7 do
    size = head - 0x80
    <<item::binary-size(^size), rest::binary>> = rest
    {item, rest}
  end

  defp do_decode!(<<head::unsigned-size(8), rest::binary>>) when head <= 0xBF do
    length_size = (head - 0xB7) * 8
    <<size::unsigned-size(^length_size), item::binary-size(size), rest::binary>> = rest
    {item, rest}
  end

  defp do_decode!(<<head::unsigned-size(8), rest::binary>>) when head <= 0xF7 do
    size = head - 0xC0
    <<list::binary-size(^size), rest::binary>> = rest
    {do_decode_list!([], list), rest}
  end

  defp do_decode!(<<head::unsigned-size(8), rest::binary>>) when head <= 0xFF do
    length_size = (head - 0xF7) * 8
    <<size::unsigned-size(^length_size), list::binary-size(size), rest::binary>> = rest
    {do_decode_list!([], list), rest}
  end

  defp do_decode_list!(list, "") do
    Enum.reverse(list)
  end

  defp do_decode_list!(list, rest) do
    {item, rest} = do_decode!(rest)
    do_decode_list!([item | list], rest)
  end
end
