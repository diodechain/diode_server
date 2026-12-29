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

  test "BertInt.decode!/2 enforces tag-80 max_bytes boundary including version byte and guards (R2-F4)" do
    payload = :erlang.term_to_binary(:binary.copy(<<0>>, 100))
    <<131, raw::binary>> = payload
    tag80 = <<131, 80, byte_size(raw)::32, :zlib.compress(raw)::binary>>

    # declared_size == max_bytes leaves no room for ETF version byte 131
    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.safe_binary_to_term!(tag80, byte_size(raw))
    end

    # declared_size + 1 == max_bytes succeeds
    assert byte_size(BertInt.safe_binary_to_term!(tag80, byte_size(raw) + 1)) == 100

    # Truncated tag-80 with invalid max_bytes raises FunctionClauseError
    assert_raise FunctionClauseError, fn ->
      BertInt.safe_binary_to_term!(<<131, 80, 1>>, 0)
    end

    assert_raise FunctionClauseError, fn ->
      BertInt.safe_binary_to_term!(<<131, 80, 1>>, :bad)
    end
  end

  test "BertInt.decode!/2 round-trips 200 KB default streaming zstd frame with max_bytes=1_000_000 (R2-F2)" do
    data = :crypto.strong_rand_bytes(200_000)
    etf = :erlang.term_to_binary(data)
    cctx = :ezstd.create_compression_context(65_536)

    frame =
      :erlang.iolist_to_binary([
        :ezstd.compress_streaming(cctx, etf),
        :ezstd.compress_streaming_end(cctx, <<>>)
      ])

    assert BertInt.decode!(frame, 1_000_000) == data
  end

  test "BertInt.decode!/2 decodes single_segment zstd frames > 8 MiB at levels 20/22 under default max_bytes (R3-F1)" do
    for {size, level} <- [{9_000_000, 20}, {9_000_000, 22}, {60_000_000, 22}] do
      payload = :binary.copy(<<0>>, size)
      enc = BertInt.encode_zstd!(payload, level)
      # fhd bit 5 == Single_Segment_flag
      assert <<40, 181, 47, 253, fhd, _::binary>> = enc
      assert Bitwise.band(Bitwise.bsr(fhd, 5), 1) == 1
      assert BertInt.decode!(enc) == payload
    end

    # Declared single-segment content size above max_bytes is still rejected pre-allocation
    big = BertInt.encode_zstd!(:binary.copy(<<0>>, 9_000_000), 20)

    assert_raise ArgumentError, ~r/exceeds max size/, fn ->
      BertInt.decode!(big, 1_000_000)
    end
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

defmodule SecurityBertMemoryTest do
  # async: false so global :erlang.memory(:system) deltas are not polluted by concurrent tests
  use ExUnit.Case, async: false

  test "BertInt.decode!/2 rejects no-FCS streaming zstd bombs (incl. wlog=26 under 64 MiB default) without enif_alloc spikes (R2-F1, R2-F3)" do
    cctx = :ezstd.create_compression_context(65_536)
    zero_chunk = :binary.copy(<<0>>, 5_000_000)
    parts = for _ <- 1..19, do: :ezstd.compress_streaming(cctx, zero_chunk)
    tail = :ezstd.compress_streaming_end(cctx, zero_chunk)
    bomb = :erlang.iolist_to_binary(parts ++ [tail])

    # Confirm no Frame_Content_Size in header (fhd == 0)
    assert <<40, 181, 47, 253, 0, _::binary>> = bomb

    parent = self()

    # 1. Default streaming bomb (wlog=21) hits streaming byte cap at max_bytes=1_000_000
    spawn_link(fn ->
      :erlang.garbage_collect()
      before_bin = :erlang.memory(:binary)
      before_sys = :erlang.memory(:system)

      err =
        try do
          BertInt.decode!(bomb, 1_000_000)
          :unexpected_ok
        rescue
          e in ArgumentError -> e
        end

      # Measure BEFORE GC so transient spikes are not masked
      delta_bin = :erlang.memory(:binary) - before_bin
      delta_sys = :erlang.memory(:system) - before_sys
      send(parent, {:bomb_result, err, delta_bin, delta_sys})
    end)

    assert_receive {:bomb_result, %ArgumentError{message: msg}, delta_bin, delta_sys}, 5_000
    assert msg =~ "exceeds max size"
    assert delta_bin < 4_000_000
    assert delta_sys < 16_000_000

    # 2. wlog=26 (64 MiB window) no-FCS bomb under DEFAULT 64 MiB max_bytes must be rejected before allocating DCtx
    cctx26 = :ezstd.create_compression_context(65_536)
    :ok = :ezstd.set_compression_parameter(cctx26, :zstd_c_window_log, 26)
    parts26 = for _ <- 1..14, do: :ezstd.compress_streaming(cctx26, zero_chunk)
    tail26 = :ezstd.compress_streaming_end(cctx26, zero_chunk)
    bomb26 = :erlang.iolist_to_binary(parts26 ++ [tail26])

    spawn_link(fn ->
      :erlang.garbage_collect()
      before_sys = :erlang.memory(:system)
      before_tot = :erlang.memory(:total)

      err =
        try do
          BertInt.decode!(bomb26)
          :unexpected_ok
        rescue
          e in ArgumentError -> e
        end

      delta_sys = :erlang.memory(:system) - before_sys
      delta_tot = :erlang.memory(:total) - before_tot
      send(parent, {:bomb26_result, err, delta_sys, delta_tot})
    end)

    assert_receive {:bomb26_result, %ArgumentError{message: msg26}, delta_sys26, delta_tot26},
                   5_000

    assert msg26 =~ "window size"
    assert delta_sys26 < 4_000_000
    assert delta_tot26 < 4_000_000

    # 3. Tiny 2-block no-FCS wlog=26 frame decoding to ~100 bytes must not allocate 64 MiB DCtx
    tiny_etf = :erlang.term_to_binary(:binary.copy(<<1>>, 100))
    # fhd=0 (no FCS, single_segment=0), window_desc=0x80 (exponent=16 -> wlog=26), raw last block
    tiny_wlog26 =
      <<40, 181, 47, 253, 0, 0x80, Bitwise.bor(1, Bitwise.bsl(byte_size(tiny_etf), 3))::little-24,
        tiny_etf::binary>>

    spawn_link(fn ->
      :erlang.garbage_collect()
      before_sys = :erlang.memory(:system)

      err =
        try do
          BertInt.decode!(tiny_wlog26)
          :unexpected_ok
        rescue
          e in ArgumentError -> e
        end

      delta_sys = :erlang.memory(:system) - before_sys
      send(parent, {:tiny26_result, err, delta_sys})
    end)

    assert_receive {:tiny26_result, %ArgumentError{message: tiny_msg}, tiny_sys}, 5_000
    assert tiny_msg =~ "window size"
    assert tiny_sys < 4_000_000
  end

  test "BertInt.decode!/2 bounds enif_alloc growth for repeated tiny no-FCS zstd frames (R3-F2)" do
    tiny_etf = :erlang.term_to_binary(:binary.copy(<<1>>, 100))
    header = Bitwise.bor(1, Bitwise.bsl(byte_size(tiny_etf), 3))

    # wlog=22 (0x60) is the maximum accepted no-FCS window; wlog=23 (0x68) must be rejected
    ok_frame = <<40, 181, 47, 253, 0, 0x60, header::little-24, tiny_etf::binary>>
    bad_frame = <<40, 181, 47, 253, 0, 0x68, header::little-24, tiny_etf::binary>>

    assert_raise ArgumentError, ~r/window size/, fn -> BertInt.decode!(bad_frame) end

    parent = self()

    spawn_link(fn ->
      before_sys = :erlang.memory(:system)
      for _ <- 1..30, do: BertInt.decode!(ok_frame)
      # ZSTD_DCtx resource destructors run asynchronously after the forced GC in decode!/2;
      # once they settle nothing may remain allocated (no accumulation across frames).
      Process.sleep(500)
      send(parent, {:tiny_loop_sys_delta, :erlang.memory(:system) - before_sys})
    end)

    assert_receive {:tiny_loop_sys_delta, delta}, 10_000
    assert delta < 4_000_000
  end
end
