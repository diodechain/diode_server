# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule SecurityBertTest do
  use ExUnit.Case, async: true

  test "BertInt.decode!/1 round-trips valid zlib, zstd, and raw terms" do
    term = %{a: [1, 2, 3], bin: <<1, 2, 3, 4>>, str: "hello"}

    assert BertInt.decode!(BertInt.encode!(term)) == term
    assert BertInt.decode!(BertInt.encode_zstd!(term)) == term
    assert BertInt.decode!(:erlang.term_to_binary(term)) == term
  end

  test "BertInt.decode!/1 rejects unknown atoms ([:safe])" do
    fresh = "sec_bert_never_existed_#{System.unique_integer([:positive])}"
    etf = <<131, 100, byte_size(fresh)::16, fresh::binary>>

    assert_raise ArgumentError, fn -> BertInt.decode!(etf) end
    assert_raise ArgumentError, fn -> BertInt.decode!(BertInt.zip(etf, 7)) end
    assert_raise ArgumentError, fn -> BertInt.decode!(:ezstd.compress(etf)) end

    assert_raise ArgumentError, fn ->
      String.to_existing_atom(fresh)
    end
  end

  test "BertInt.decode!/2 rejects zlib decompression bombs" do
    bomb_raw = :binary.copy(<<0>>, 10_000_000)
    bomb_zip = BertInt.zip(:erlang.term_to_binary(bomb_raw), 7)

    assert byte_size(bomb_zip) < 100_000

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.decode!(bomb_zip, 1_000_000)
    end
  end

  test "BertInt.decode!/2 rejects zstd decompression bombs" do
    bomb_raw = :binary.copy(<<0>>, 10_000_000)
    bomb_zstd = :ezstd.compress(:erlang.term_to_binary(bomb_raw))

    assert byte_size(bomb_zstd) < 100_000

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.decode!(bomb_zstd, 1_000_000)
    end
  end

  test "BertInt.decode!/2 rejects oversized raw binaries" do
    oversized = :erlang.term_to_binary(:binary.copy(<<1>>, 200_000))

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.decode!(oversized, 100_000)
    end
  end
end
