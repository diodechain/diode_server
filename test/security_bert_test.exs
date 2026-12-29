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

  test "BertInt.decode!/2 and BertExt.decode!/1 bound ETF tag-80 compressed terms" do
    valid = :erlang.term_to_binary(%{ok: 1, data: "hello"}, [:compressed])
    assert BertInt.safe_binary_to_term!(valid, 10_000) == %{ok: 1, data: "hello"}
    assert BertExt.decode!(valid) == %{ok: 1, data: "hello"}

    bomb = :erlang.term_to_binary(:binary.copy(<<0>>, 10_000_000), [:compressed])
    assert byte_size(bomb) < 50_000

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.decode!(bomb, 100_000)
    end

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.decode!(BertInt.zip(bomb, 7), 100_000)
    end

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.decode!(:ezstd.compress(bomb), 100_000)
    end

    # Raw tag-80 bomb exceeding default 64 MiB cap
    huge_bomb = :erlang.term_to_binary(:binary.copy(<<0>>, 70_000_000), [:compressed])

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertExt.decode!(huge_bomb)
    end

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.safe_binary_to_term!(huge_bomb)
    end

    # Nested tag-80 payload
    inner_tag80 = :erlang.term_to_binary(:binary.copy(<<0>>, 10_000), [:compressed])
    assert <<131, 80, _::binary>> = inner_tag80
    nested = <<131, 80, byte_size(inner_tag80)::32, :zlib.compress(inner_tag80)::binary>>

    assert_raise ArgumentError, ~r/nested compressed ETF/, fn ->
      BertInt.safe_binary_to_term!(nested, 20_000)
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

  test "BertInt.decode!/1 round-trips 66 MB compressible zstd payload under 64 MiB default" do
    big_zero = :binary.copy(<<0>>, 66_000_000)
    enc = :ezstd.compress(:erlang.term_to_binary(big_zero), 11)
    assert byte_size(enc) < 10_000

    decoded = BertInt.decode!(enc)
    assert byte_size(decoded) == 66_000_000
  end

  test "BertInt.decode!/1 round-trips multi-chunk structured account maps" do
    for n <- [100, 500, 1_000, 5_000, 14_000] do
      payload = for i <- 1..n, into: %{}, do: {<<i::160>>, {i, i * 10, <<i::256>>}}
      assert BertInt.decode!(BertInt.encode!(payload)) == payload
      assert BertInt.decode!(BertInt.encode_zstd!(payload)) == payload
    end
  end

  test "BertInt.decode!/2 rejects 100 MB no-FCS streaming zstd bomb with bounded memory" do
    cctx = :ezstd.create_compression_context(65_536)
    zero_chunk = :binary.copy(<<0>>, 5_000_000)
    parts = for _ <- 1..19, do: :ezstd.compress_streaming(cctx, zero_chunk)
    tail = :ezstd.compress_streaming_end(cctx, zero_chunk)
    bomb = :erlang.iolist_to_binary(parts ++ [tail])

    # Confirm no Frame_Content_Size in header (fhd == 0)
    assert <<40, 181, 47, 253, 0, _::binary>> = bomb

    parent = self()

    spawn_link(fn ->
      :erlang.garbage_collect()
      before_bin = :erlang.memory(:binary)

      err =
        try do
          BertInt.decode!(bomb, 1_000_000)
          :unexpected_ok
        rescue
          e in ArgumentError -> e
        end

      :erlang.garbage_collect()
      after_bin = :erlang.memory(:binary)
      send(parent, {:bomb_result, err, after_bin - before_bin})
    end)

    assert_receive {:bomb_result, %ArgumentError{message: msg}, delta}, 5_000
    assert msg =~ "exceeds max size" or msg =~ "zstd decompression failed"
    assert delta < 2_000_000

    # Also test a no-FCS bomb with small window (windowLog=18) hitting the streaming byte cap
    cctx2 = :ezstd.create_compression_context(65_536)
    :ok = :ezstd.set_compression_parameter(cctx2, :zstd_c_window_log, 18)
    parts2 = for _ <- 1..19, do: :ezstd.compress_streaming(cctx2, zero_chunk)
    tail2 = :ezstd.compress_streaming_end(cctx2, zero_chunk)
    small_win_bomb = :erlang.iolist_to_binary(parts2 ++ [tail2])

    parent2 = self()

    spawn_link(fn ->
      :erlang.garbage_collect()
      before_bin = :erlang.memory(:binary)

      err =
        try do
          BertInt.decode!(small_win_bomb, 1_000_000)
          :unexpected_ok
        rescue
          e in ArgumentError -> e
        end

      peak_delta = :erlang.memory(:binary) - before_bin
      send(parent2, {:bomb2_result, err, peak_delta})
    end)

    assert_receive {:bomb2_result, %ArgumentError{message: msg2}, peak_delta}, 5_000
    assert msg2 =~ "exceeds max size"
    assert peak_delta < 4_000_000
  end

  test "BertInt.decode!/2 rejects truncated, unclosed, trailing, and multi-frame zstd" do
    valid_etf = :erlang.term_to_binary(%{ok: 1})
    valid_frame = :ezstd.compress(valid_etf)

    # Valid single frame works
    assert BertInt.decode!(valid_frame) == %{ok: 1}

    # Truncated frame (last byte removed)
    truncated = binary_part(valid_frame, 0, byte_size(valid_frame) - 1)

    assert_raise ArgumentError, ~r/truncated zstd/, fn ->
      BertInt.decode!(truncated)
    end

    # Unclosed streaming frame (missing end marker & checksum)
    cctx = :ezstd.create_compression_context(65_536)
    unclosed = :erlang.iolist_to_binary(:ezstd.compress_streaming(cctx, valid_etf))

    assert_raise ArgumentError, ~r/truncated zstd/, fn ->
      BertInt.decode!(unclosed)
    end

    # Multi-frame valid ETF concatenation
    assert_raise ArgumentError, ~r/multi-frame zstd/, fn ->
      BertInt.decode!(valid_frame <> valid_frame)
    end

    # Trailing garbage
    assert_raise ArgumentError, ~r/trailing bytes/, fn ->
      BertInt.decode!(valid_frame <> <<0, 1, 2>>)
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
