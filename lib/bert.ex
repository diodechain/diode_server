# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule BertInt do
  @moduledoc """
  Binary Erlang Term encoding for internal node-to-node encoding.
  """
  @spec encode!(any()) :: binary()
  def encode!(term, level \\ 7) do
    term
    |> :erlang.term_to_binary()
    |> zip(level)
  end

  def encode_zstd!(term, level \\ 11) do
    term
    |> :erlang.term_to_binary()
    |> :ezstd.compress(level)
  end

  def zip(data, level) do
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, level, :deflated, -15, 9, :default)
    b = :zlib.deflate(z, data, :finish)
    :zlib.deflateEnd(z)
    :zlib.close(z)
    :erlang.iolist_to_binary(b)
  end

  @default_max_decompressed_bytes 64 * 1024 * 1024
  # Max window for no-FCS / multi-segment streaming frames (4 MiB). Single-segment frames
  # (window == known content size <= max_bytes) are allowed up to the content size.
  @streaming_zstd_window_log_max 22
  @single_segment_zstd_window_log_max 27
  @zstd_chunk_bytes 65_536

  # Custom impl of :zlib.zip() for faster compression
  @spec decode!(binary(), pos_integer()) :: any()
  def decode!(term, max_bytes \\ @default_max_decompressed_bytes)

  def decode!(<<40, 181, 47, 253, _::binary>> = zstd_term, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    # ZSTD_DCtx buffers are allocated via enif_alloc (invisible to BEAM GC accounting) and
    # are only released when the context resource is collected, so force a collection to
    # keep repeated small frames from accumulating hundreds of MiB per process.
    try do
      bounded_zstd_decompress!(zstd_term, max_bytes)
    after
      :erlang.garbage_collect()
    end
    |> safe_binary_to_term!(max_bytes)
  end

  def decode!(term, max_bytes) when is_integer(max_bytes) and max_bytes > 0 do
    case try_bounded_zlib_unzip(term, max_bytes) do
      {:ok, inflated} ->
        safe_binary_to_term!(inflated, max_bytes)

      :not_zlib ->
        if byte_size(term) > max_bytes do
          raise ArgumentError, "bert payload exceeds max size (#{byte_size(term)} > #{max_bytes})"
        end

        safe_binary_to_term!(term, max_bytes)
    end
  end

  @doc """
  Safely decodes an Erlang External Term Format binary with `[:safe]` and bounded
  decompression for ETF tag-80 (`COMPRESSED`, `<<131, 80, size::32, zlib::binary>>`).
  """
  @spec safe_binary_to_term!(binary(), pos_integer()) :: any()
  def safe_binary_to_term!(bin, max_bytes \\ @default_max_decompressed_bytes)

  def safe_binary_to_term!(
        <<131, 80, declared_size::unsigned-big-size(32), zlib_stream::binary>>,
        max_bytes
      )
      when is_integer(max_bytes) and max_bytes > 0 do
    if declared_size + 1 > max_bytes do
      raise ArgumentError,
            "compressed ETF payload exceeds max size (#{declared_size + 1} > #{max_bytes})"
    end

    inflated = bounded_zlib_inflate!(zlib_stream, 15, max_bytes - 1)

    if byte_size(inflated) != declared_size do
      raise ArgumentError,
            "compressed ETF size mismatch (expected #{declared_size}, got #{byte_size(inflated)})"
    end

    case inflated do
      <<131, 80, _::binary>> ->
        raise ArgumentError, "nested compressed ETF payload is not allowed"

      <<80, _::binary>> ->
        raise ArgumentError, "nested compressed ETF payload is not allowed"

      _ ->
        safe_decode(<<131, inflated::binary>>)
    end
  end

  def safe_binary_to_term!(<<131, 80, _::binary>>, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    raise ArgumentError, "truncated compressed ETF payload"
  end

  def safe_binary_to_term!(bin, max_bytes)
      when is_binary(bin) and is_integer(max_bytes) and max_bytes > 0 do
    if byte_size(bin) > max_bytes do
      raise ArgumentError, "bert payload exceeds max size (#{byte_size(bin)} > #{max_bytes})"
    end

    safe_decode(bin)
  end

  defp safe_decode(bin) do
    ensure_app_modules_loaded()
    :erlang.binary_to_term(bin, [:safe])
  end

  @modules_loaded_key {__MODULE__, :app_modules_loaded}

  @doc """
  `:erlang.binary_to_term/2` with `[:safe]` only accepts atoms that already exist. In
  interactive (non-embedded) mode modules are loaded lazily, so a cold boot decoding
  persisted terms (`%Chain.Header{}`, `%Chain.State{}`, ...) would otherwise fail because the
  struct/module atoms were never interned. Load every module of the application once
  (idempotent) so legitimate persisted atoms exist, while attacker-created atoms are
  still rejected.
  """
  @spec ensure_app_modules_loaded() :: :ok
  def ensure_app_modules_loaded() do
    if :persistent_term.get(@modules_loaded_key, false) do
      :ok
    else
      # Referencing the NIF-only atoms interns them with this module (see persisted_nif_atoms/0).
      _ = persisted_nif_atoms()
      _ = Application.load(Diode)

      case Application.spec(Diode, :modules) do
        modules when is_list(modules) -> Enum.each(modules, &Code.ensure_loaded/1)
        _ -> :ok
      end

      :persistent_term.put(@modules_loaded_key, true)
      :ok
    end
  end

  @doc """
  Atoms that `c_src/nif.cpp` creates (`make_atom/2`) when compacting accounts
  (`CAccountMap.compact/1`) and that therefore appear in persisted block state terms, yet are
  not referenced by any Elixir module (e.g. the `MapMerkleTree` storage-root tag). They must
  exist before `[:safe]` decoding on a cold boot.
  """
  @spec persisted_nif_atoms() :: [atom()]
  def persisted_nif_atoms() do
    [
      MapMerkleTree,
      Chain.Account,
      :__struct__,
      :nonce,
      :balance,
      :storage_root,
      :code,
      :code_hash,
      :root_hash,
      :map_backed
    ]
  end

  defp try_bounded_zlib_unzip(term, max_bytes) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, -15)

      case safe_inflate_step(z, term) do
        :not_zlib ->
          :not_zlib

        {:continue, output} ->
          total = check_decompressed_size!(output, 0, max_bytes, "zlib")
          {:ok, drain_zlib_inflate(z, [output], total, max_bytes)}

        {:finished, output} ->
          _total = check_decompressed_size!(output, 0, max_bytes, "zlib")
          {:ok, :erlang.iolist_to_binary(output)}
      end
    after
      :zlib.close(z)
    end
  end

  defp bounded_zlib_inflate!(data, window_bits, max_bytes) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, window_bits)

      case safe_inflate_step(z, data) do
        :not_zlib ->
          raise ArgumentError, "invalid zlib payload"

        {:continue, output} ->
          total = check_decompressed_size!(output, 0, max_bytes, "zlib")
          drain_zlib_inflate(z, [output], total, max_bytes)

        {:finished, output} ->
          _total = check_decompressed_size!(output, 0, max_bytes, "zlib")
          :erlang.iolist_to_binary(output)
      end
    after
      :zlib.close(z)
    end
  end

  defp safe_inflate_step(z, data) do
    try do
      case :zlib.safeInflate(z, data) do
        {:continue, output} -> {:continue, output}
        {:finished, output} -> {:finished, output}
        {:need_dictionary, _adler, _output} -> :need_dictionary
      end
    rescue
      ErlangError -> :not_zlib
    end
    |> case do
      :need_dictionary -> raise ArgumentError, "zlib dictionary streams are not supported"
      other -> other
    end
  end

  defp drain_zlib_inflate(z, acc, total, max_bytes) do
    case :zlib.safeInflate(z, []) do
      {:continue, output} ->
        new_total = check_decompressed_size!(output, total, max_bytes, "zlib")

        if :erlang.iolist_size(output) == 0 do
          raise ArgumentError, "truncated zlib payload"
        end

        drain_zlib_inflate(z, [output | acc], new_total, max_bytes)

      {:finished, output} ->
        _new_total = check_decompressed_size!(output, total, max_bytes, "zlib")

        acc
        |> then(&[output | &1])
        |> Enum.reverse()
        |> :erlang.iolist_to_binary()

      {:need_dictionary, _adler, _output} ->
        raise ArgumentError, "zlib dictionary streams are not supported"
    end
  end

  defp check_decompressed_size!(output, total, max_bytes, codec) do
    new_total = total + :erlang.iolist_size(output)

    if new_total > max_bytes do
      raise ArgumentError, "decompressed #{codec} payload exceeds max size (#{max_bytes})"
    end

    new_total
  end

  defp bounded_zstd_decompress!(<<40, 181, 47, 253>>, _max_bytes) do
    raise ArgumentError, "truncated zstd payload"
  end

  defp bounded_zstd_decompress!(<<40, 181, 47, 253, fhd, rest::binary>> = data, max_bytes) do
    {content_size, window_log} = validate_single_zstd_frame!(fhd, rest, max_bytes)

    case content_size do
      {:ok, size} when size > max_bytes ->
        raise ArgumentError,
              "decompressed zstd payload exceeds max size (#{size} > #{max_bytes})"

      _ ->
        :ok
    end

    ctx = :ezstd.create_decompression_context(@zstd_chunk_bytes)
    :ok = :ezstd.set_decompression_parameter(ctx, :zstd_d_window_log_max, window_log)

    zstd_chunk_loop(ctx, data, 0, [], 0, max_bytes)
  end

  # Drive :ezstd_nif.decompress_streaming_chunk/3 directly so we enforce max_bytes
  # after every 64 KB output chunk (no 62.5 MiB burst and no 1,000-attempt cap).
  defp zstd_chunk_loop(ctx, data, offset, acc, total, max_bytes) do
    case :ezstd_nif.decompress_streaming_chunk(ctx, data, offset) do
      {:ok, chunk} ->
        _new_total = check_decompressed_size!(chunk, total, max_bytes, "zstd")

        acc
        |> then(&[chunk | &1])
        |> Enum.reverse()
        |> :erlang.iolist_to_binary()

      {:continue, chunk, next_offset} ->
        new_total = check_decompressed_size!(chunk, total, max_bytes, "zstd")
        zstd_chunk_loop(ctx, data, next_offset, [chunk | acc], new_total, max_bytes)

      {:error, reason} ->
        raise ArgumentError, "zstd decompression failed: #{inspect(reason)}"
    end
  end

  # RFC 8878 §3.1.1 single-frame structural validation: rejects truncated frames,
  # unclosed streams, reserved block types, trailing garbage, and concatenated frames.
  defp validate_single_zstd_frame!(fhd, rest, max_bytes) do
    {content_size, window_log, checksum_flag, blocks} =
      parse_zstd_frame_header!(fhd, rest, max_bytes)

    validate_zstd_blocks!(blocks, checksum_flag)
    {content_size, window_log}
  end

  defp parse_zstd_frame_header!(fhd, rest, max_bytes) do
    fcs_flag = Bitwise.bsr(fhd, 6)
    single_segment = Bitwise.band(Bitwise.bsr(fhd, 5), 1)
    reserved = Bitwise.band(Bitwise.bsr(fhd, 3), 1)
    checksum_flag = Bitwise.band(Bitwise.bsr(fhd, 2), 1)
    dict_id_flag = Bitwise.band(fhd, 3)

    if reserved != 0 do
      raise ArgumentError, "invalid zstd frame header reserved bit"
    end

    dict_bytes =
      case dict_id_flag do
        0 -> 0
        1 -> 1
        2 -> 2
        3 -> 4
      end

    window_bytes = if single_segment == 1, do: 0, else: 1
    skip = window_bytes + dict_bytes

    fcs_bytes =
      case {fcs_flag, single_segment} do
        {0, 0} -> 0
        {0, 1} -> 1
        {1, _} -> 2
        {2, _} -> 4
        {3, _} -> 8
      end

    if byte_size(rest) < skip + fcs_bytes do
      raise ArgumentError, "truncated zstd frame header"
    end

    <<_::binary-size(^skip), raw_fcs::binary-size(^fcs_bytes), blocks::binary>> = rest

    content_size =
      if fcs_bytes == 0 do
        :unknown
      else
        val = :binary.decode_unsigned(raw_fcs, :little)
        {:ok, if(fcs_bytes == 2, do: val + 256, else: val)}
      end

    window_log =
      if single_segment == 0 do
        <<window_desc, _::binary>> = rest
        exponent = Bitwise.bsr(window_desc, 3)
        mantissa = Bitwise.band(window_desc, 7)
        window_base = Bitwise.bsl(1, 10 + exponent)
        window_size = window_base + Bitwise.bsr(window_base, 3) * mantissa
        max_window_size = Bitwise.bsl(1, @streaming_zstd_window_log_max)

        if window_size > max_window_size do
          raise ArgumentError,
                "zstd frame window size (#{window_size}) exceeds max allowed (#{max_window_size})"
        end

        @streaming_zstd_window_log_max
      else
        # Single-segment: window == Frame_Content_Size. Bound by max_bytes before sizing.
        {:ok, size} = content_size

        if size > max_bytes do
          raise ArgumentError,
                "decompressed zstd payload exceeds max size (#{size} > #{max_bytes})"
        end

        size
        |> max(1024)
        |> :math.log2()
        |> Float.ceil()
        |> trunc()
        |> max(10)
        |> min(@single_segment_zstd_window_log_max)
      end

    {content_size, window_log, checksum_flag, blocks}
  end

  defp validate_zstd_blocks!(<<hdr::little-unsigned-size(24), rest::binary>>, checksum_flag) do
    last_block = Bitwise.band(hdr, 1)
    block_type = Bitwise.band(Bitwise.bsr(hdr, 1), 3)
    block_size = Bitwise.bsr(hdr, 3)

    payload_bytes =
      case block_type do
        0 -> block_size
        1 -> 1
        2 -> block_size
        3 -> raise ArgumentError, "invalid zstd reserved block type"
      end

    if byte_size(rest) < payload_bytes do
      raise ArgumentError, "truncated zstd block"
    end

    <<_::binary-size(^payload_bytes), next::binary>> = rest

    if last_block == 1 do
      expected_trailer = if checksum_flag == 1, do: 4, else: 0

      cond do
        byte_size(next) < expected_trailer ->
          raise ArgumentError, "truncated zstd checksum"

        byte_size(next) > expected_trailer ->
          raise ArgumentError, "trailing bytes or multi-frame zstd payload not allowed"

        true ->
          :ok
      end
    else
      validate_zstd_blocks!(next, checksum_flag)
    end
  end

  defp validate_zstd_blocks!(_rest, _checksum_flag) do
    raise ArgumentError, "truncated zstd block header"
  end
end

defmodule BertExt do
  @spec encode!(any()) :: binary()
  def encode!(term) do
    :erlang.term_to_binary(term_to_binary(term), minor_version: 1)
  end

  defp term_to_binary(map) when is_map(map) do
    ^map = Map.from_struct(map)

    map
    |> Map.to_list()
    |> Enum.map(fn {key, value} -> {key, term_to_binary(value)} end)
    |> Enum.into(%{})
  end

  defp term_to_binary(list) when is_list(list) do
    Enum.map(list, &term_to_binary(&1))
  end

  defp term_to_binary(tuple) when is_tuple(tuple) do
    Tuple.to_list(tuple)
    |> Enum.map(&term_to_binary(&1))
    |> List.to_tuple()
  end

  defp term_to_binary(other) do
    other
  end

  @spec decode!(binary()) :: any()
  def decode!(term) do
    BertInt.safe_binary_to_term!(term)
  end
end
