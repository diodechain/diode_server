# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule PreCompiles do
  def get(1), do: &ecrecover/2
  def get(2), do: &sha256/2
  def get(3), do: &ripemd160/2
  def get(4), do: &copy/2
  # 6 => &b256Add/2,
  # 7 => &b256Mul/2,
  # 8 => &b256Pairing/2,
  def get(_), do: nil

  def ecrecover(:gas, _bytes) do
    3000
  end

  def ecrecover(
        :run,
        <<digest::binary-size(32), 0::unsigned-size(248), signature::binary-size(65), _::binary>>
      ) do
    <<recid::binary-size(1), r::binary-size(32), s::binary-size(32)>> = signature

    try do
      Secp256k1.rlp_to_bitcoin(recid, r, s)
      |> Secp256k1.recover!(digest, :none)
      |> Wallet.from_pubkey()
      |> Wallet.address!()
    rescue
      _ -> <<0::160>>
    end
  end

  def sha256(:gas, bytes) do
    div(byte_size(bytes) + 31, 32) * 12 + 60
  end

  def sha256(:run, bytes) do
    Hash.sha2_256(bytes)
  end

  def ripemd160(:gas, bytes) do
    div(byte_size(bytes) + 31, 32) * 120 + 600
  end

  def ripemd160(:run, bytes) do
    Hash.ripemd160(bytes)
  end

  def copy(:gas, bytes) do
    div(byte_size(bytes) + 31, 32) * 3 + 15
  end

  def copy(:run, bytes) do
    bytes
  end
end
