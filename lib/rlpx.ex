# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Rlpx do
  @moduledoc """
  Rlpx defines helepr method for converting RLP encoded values back and forth.
  """
  @type rlp() :: binary() | [rlp()]

  @spec hex2num(binary()) :: non_neg_integer()
  def hex2num("") do
    0
  end

  def hex2num(bin) when is_binary(bin) do
    bin2num(Base16.decode(bin))
  end

  @spec bin2num(binary()) :: non_neg_integer()
  def bin2num("") do
    0
  end

  def bin2num(bin) when is_binary(bin) do
    :binary.decode_unsigned(bin)
  end

  @spec hex2addr(binary()) :: nil | binary()
  def hex2addr("") do
    nil
  end

  def hex2addr(bin) when is_binary(bin) do
    bin2addr(Base16.decode(bin))
  end

  @spec bin2addr(binary()) :: nil | binary()
  def bin2addr("") do
    nil
  end

  def bin2addr(bin) when is_binary(bin) do
    bin
  end
end
