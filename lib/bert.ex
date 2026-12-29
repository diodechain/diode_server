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
  @zlib_chunk_bytes 4096
  @zstd_chunk_bytes 64

  # Custom impl of :zlib.zip() for faster compression
  @spec decode!(binary(), pos_integer()) :: any()
  def decode!(term, max_bytes \\ @default_max_decompressed_bytes)

  def decode!(<<40, 181, 47, 253, _::binary>> = zstd_term, max_bytes)
      when is_integer(max_bytes) and max_bytes > 0 do
    zstd_term
    |> bounded_zstd_decompress!(max_bytes)
    |> :erlang.binary_to_term([:safe])
  end

  def decode!(term, max_bytes) when is_integer(max_bytes) and max_bytes > 0 do
    case try_bounded_zlib_unzip(term, max_bytes) do
      {:ok, inflated} ->
        :erlang.binary_to_term(inflated, [:safe])

      :not_zlib ->
        if byte_size(term) > max_bytes do
          raise ArgumentError, "bert payload exceeds max size (#{byte_size(term)} > #{max_bytes})"
        end

        :erlang.binary_to_term(term, [:safe])
    end
  end

  defp try_bounded_zlib_unzip(term, max_bytes) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, -15)

      case safe_inflate_init(z, term) do
        :not_zlib ->
          :not_zlib

        {:continue, chunk, next_rest, output} ->
          {:ok, check_and_continue_inflate(z, chunk, next_rest, output, [], 0, max_bytes)}

        {:finished, output} ->
          total = :erlang.iolist_size(output)

          if total > max_bytes do
            raise ArgumentError, "decompressed zlib payload exceeds max size (#{max_bytes})"
          end

          {:ok, :erlang.iolist_to_binary(output)}
      end
    after
      :zlib.close(z)
    end
  end

  defp safe_inflate_init(z, term) do
    {chunk, next_rest} = split_chunk(term, @zlib_chunk_bytes)

    try do
      case :zlib.safeInflate(z, chunk) do
        {:continue, output} -> {:continue, chunk, next_rest, output}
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

  defp check_and_continue_inflate(z, chunk, next_rest, output, acc, total, max_bytes) do
    out_size = :erlang.iolist_size(output)
    new_total = total + out_size

    if new_total > max_bytes do
      raise ArgumentError, "decompressed zlib payload exceeds max size (#{max_bytes})"
    end

    if chunk == <<>> and out_size == 0 do
      raise ArgumentError, "truncated zlib payload"
    end

    inflate_loop(z, next_rest, [output | acc], new_total, max_bytes)
  end

  defp split_chunk(data, chunk_size) when byte_size(data) > chunk_size do
    {binary_part(data, 0, chunk_size),
     binary_part(data, chunk_size, byte_size(data) - chunk_size)}
  end

  defp split_chunk(data, _chunk_size), do: {data, <<>>}

  defp inflate_loop(z, rest, acc, total, max_bytes) do
    {chunk, next_rest} = split_chunk(rest, @zlib_chunk_bytes)

    case :zlib.safeInflate(z, chunk) do
      {:continue, output} ->
        check_and_continue_inflate(z, chunk, next_rest, output, acc, total, max_bytes)

      {:finished, output} ->
        new_total = total + :erlang.iolist_size(output)

        if new_total > max_bytes do
          raise ArgumentError, "decompressed zlib payload exceeds max size (#{max_bytes})"
        end

        acc
        |> then(&[output | &1])
        |> Enum.reverse()
        |> :erlang.iolist_to_binary()

      {:need_dictionary, _adler, _output} ->
        raise ArgumentError, "zlib dictionary streams are not supported"
    end
  end

  defp bounded_zstd_decompress!(<<40, 181, 47, 253, fhd, rest::binary>> = data, max_bytes) do
    case zstd_frame_content_size(fhd, rest) do
      {:ok, content_size} when content_size > max_bytes ->
        raise ArgumentError,
              "decompressed zstd payload exceeds max size (#{content_size} > #{max_bytes})"

      _ ->
        :ok
    end

    ctx = :ezstd.create_decompression_context(@zstd_chunk_bytes)
    zstd_stream_loop(ctx, data, [], 0, max_bytes)
  end

  defp zstd_stream_loop(_ctx, <<>>, acc, _total, _max_bytes) do
    acc |> Enum.reverse() |> :erlang.iolist_to_binary()
  end

  defp zstd_stream_loop(ctx, rest, acc, total, max_bytes) do
    {chunk, next_rest} =
      if byte_size(rest) > @zstd_chunk_bytes do
        {binary_part(rest, 0, @zstd_chunk_bytes),
         binary_part(rest, @zstd_chunk_bytes, byte_size(rest) - @zstd_chunk_bytes)}
      else
        {rest, <<>>}
      end

    case :ezstd.decompress_streaming(ctx, chunk) do
      {:error, reason} ->
        raise ArgumentError, "zstd decompression failed: #{inspect(reason)}"

      output ->
        new_total = total + :erlang.iolist_size(output)

        if new_total > max_bytes do
          raise ArgumentError, "decompressed zstd payload exceeds max size (#{max_bytes})"
        end

        zstd_stream_loop(ctx, next_rest, [output | acc], new_total, max_bytes)
    end
  end

  # RFC 8878 §3.1.1.1.1 Frame_Header_Descriptor parsing for Frame_Content_Size
  defp zstd_frame_content_size(fhd, rest) do
    fcs_flag = Bitwise.bsr(fhd, 6)
    single_segment = Bitwise.band(Bitwise.bsr(fhd, 5), 1)
    dict_id_flag = Bitwise.band(fhd, 3)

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

    if fcs_bytes == 0 or byte_size(rest) < skip + fcs_bytes do
      :unknown
    else
      <<_::binary-size(skip), raw::binary-size(fcs_bytes), _::binary>> = rest
      val = :binary.decode_unsigned(raw, :little)
      {:ok, if(fcs_bytes == 2, do: val + 256, else: val)}
    end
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
    :erlang.binary_to_term(term, [:safe])
  end
end
