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

  test "BertInt.decode!/1 round-trips large (>1MB) incompressible zlib and zstd payloads" do
    big_bin = :crypto.strong_rand_bytes(1_200_000)
    term = %{blob: big_bin, count: 14_000}

    zlib_enc = BertInt.encode!(term)
    zstd_enc = BertInt.encode_zstd!(term)
    assert byte_size(zlib_enc) > 100_000
    assert byte_size(zstd_enc) > 100_000

    assert BertInt.decode!(zlib_enc) == term
    assert BertInt.decode!(zstd_enc) == term
  end

  test "BertInt.decode!/1 round-trips multi-chunk structured account maps" do
    for n <- [100, 500, 1_000, 5_000, 14_000] do
      payload = for i <- 1..n, into: %{}, do: {<<i::160>>, {i, i * 10, <<i::256>>}}
      assert BertInt.decode!(BertInt.encode!(payload)) == payload
      assert BertInt.decode!(BertInt.encode_zstd!(payload)) == payload
    end
  end

  test "BertInt.decode!/2 rejects streaming zstd bomb without FCS header" do
    cctx = :ezstd.create_compression_context(65_536)
    c1 = :ezstd.compress_streaming(cctx, :binary.copy(<<0>>, 2_000_000))
    c2 = :ezstd.compress_streaming_end(cctx, :binary.copy(<<0>>, 2_000_000))
    bomb = :erlang.iolist_to_binary([c1, c2])

    # Confirm no Frame_Content_Size in header (fhd == 0)
    assert <<40, 181, 47, 253, 0, _::binary>> = bomb

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.decode!(bomb, 1_000_000)
    end
  end

  test "BertInt.decode!/2 bounds multi-frame zstd payloads to max_bytes" do
    # Single chunk with two frames: ezstd stops at frame 1 boundary (never expands frame 2)
    tiny = :ezstd.compress(:binary.copy(<<0>>, 600_000))

    assert_raise ArgumentError, fn ->
      BertInt.decode!(tiny <> tiny, 1_000_000)
    end

    # When frame 1 already exceeds max_bytes, FCS pre-check rejects immediately
    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.decode!(tiny <> tiny, 500_000)
    end

    # Cross-chunk multi-frame where frame 2 lands at a 64KB boundary is caught by total cap
    frame1 = :ezstd.compress(:crypto.strong_rand_bytes(70_000))
    frame2 = :ezstd.compress(:binary.copy(<<0>>, 600_000))

    assert_raise ArgumentError, fn ->
      BertInt.decode!(frame1 <> frame2, 200_000)
    end
  end

  test "BertInt.decode!/1 rejects 4-byte truncated zstd magic with ArgumentError" do
    assert_raise ArgumentError, ~r/truncated zstd/, fn ->
      BertInt.decode!(<<40, 181, 47, 253>>)
    end
  end

  test "BertInt.decode!/2 rejects oversized raw binaries" do
    oversized = :erlang.term_to_binary(:binary.copy(<<1>>, 200_000))

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.decode!(oversized, 100_000)
    end
  end
end
