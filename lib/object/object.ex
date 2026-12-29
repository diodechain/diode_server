# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Object do
  @moduledoc """
    All objects are made of tuples {:type, value1, value2, ..., valueN, signature}
    The number of values are different but the last signature is a signature is
    always is the signature of BertExt.encode!([value1, value2, ..., valueN]))
    Also the signatures public key is always equal to the key
  """
  @type key :: <<_::160>>
  @callback key(tuple()) :: key()
  @callback block_number(tuple()) :: integer()
  @callback valid?(tuple()) :: boolean()

  def decode!(bin) when is_binary(bin) do
    BertExt.decode!(bin)
    |> decode_list!()
  end

  def decode_list!([type | values]) do
    [recordname(type) | values]
    |> List.to_tuple()
  end

  def encode!(record) do
    encode_list!(record)
    |> BertExt.encode!()
  end

  def encode_list!(record) do
    [type | values] = Tuple.to_list(record)
    [extname(type) | values]
  end

  def key(record) do
    if function_exported?(modname(record), :key, 1) do
      modname(record).key(record)
    end
  end

  def key_hash(record) do
    case key(record) do
      nil -> nil
      hkey -> Kademlia.hash(hkey)
    end
  end

  @spec block_number(tuple()) :: integer()
  def block_number(record) do
    modname(record).block_number(record)
  end

  defp modname(record) do
    name = Atom.to_string(elem(record, 0))

    "Elixir.Object.#{String.capitalize(name)}"
    |> String.to_atom()
  end

  defp extname(name) do
    case name do
      :ticket -> "ticket"
      :server -> "server"
      :channel -> "channel"
      :data -> "data"
    end
  end

  defp recordname(name) do
    case name do
      "ticket" -> :ticket
      "server" -> :server
      "channel" -> :channel
      "data" -> :data
    end
  end
end
