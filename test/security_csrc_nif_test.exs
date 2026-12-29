# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule SecurityCsrcNifTest do
  use ExUnit.Case, async: true

  test "account_map_uncompact_state rejects non-map elems[2] inside MapMerkleTree tuple (F10)" do
    assert_raise ArgumentError, fn ->
      CMerkleTree.account_map_uncompact_state(%{
        <<1::160>> => %{
          nonce: 0,
          balance: 0,
          storage_root: {MapMerkleTree, [], :not_a_map},
          code: nil
        }
      })
    end
  end

  test "account_map_proof encodes stored >255-byte storage keys without truncation (F10)" do
    addr = <<1::160>>
    long_key = :binary.copy(<<0xAB>>, 300)
    val = <<7::256>>

    {map, _root} =
      CMerkleTree.account_map_uncompact_state(%{
        addr => %{
          nonce: 1,
          balance: 10,
          storage_root: [{long_key, val}],
          code: <<>>
        }
      })

    proof = CMerkleTree.account_map_proof(map, addr, long_key)
    assert proof_contains_key?(proof, long_key)
  end

  defp proof_contains_key?(bin, key) when is_binary(bin), do: bin == key

  defp proof_contains_key?(tuple, key) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.any?(&proof_contains_key?(&1, key))
  end

  defp proof_contains_key?(list, key) when is_list(list) do
    Enum.any?(list, &proof_contains_key?(&1, key))
  end

  defp proof_contains_key?(_, _), do: false

  test "CAccountMap clone -> delete -> GC parent -> root_hash matches fresh state (F1 NIF)" do
    [first | rest] = keys = for i <- 1..17, do: <<i::160>>

    parent = CMerkleTree.account_map_new()

    Enum.each(keys, fn addr ->
      CMerkleTree.account_map_put(parent, addr, 1, 10, :keep, <<>>)
    end)

    child = CMerkleTree.account_map_clone(parent)
    CMerkleTree.account_map_delete(child, first)
    parent = nil
    _ = parent
    :erlang.garbage_collect()

    child_root = CMerkleTree.account_map_root_hash(child)

    fresh = CMerkleTree.account_map_new()

    Enum.each(rest, fn addr ->
      CMerkleTree.account_map_put(fresh, addr, 1, 10, :keep, <<>>)
    end)

    assert child_root == CMerkleTree.account_map_root_hash(fresh)
  end

  test "concurrent account_map_storage_roots across clones stay consistent" do
    base = CAccountMap.new()
    addr = <<2::160>>
    CMerkleTree.account_map_put(base, addr, 1, 10, :keep, <<>>)

    slots =
      for i <- 1..20, into: %{} do
        {<<i::256>>, <<i + 1::256>>}
      end

    base = CAccountMap.storage_put_map(base, %{addr => slots})
    compacted = CMerkleTree.account_map_compact(base)

    # Omitting :root_hash makes uncompact_state materialize live storage, so this covers
    # concurrent clone reads of storage roots; the C++-only lazy `CompactStorage::root_mtx`
    # path (has_root == false) is not reachable from the NIF API (R3-4).
    unseeded =
      Map.new(compacted, fn {k, acct} ->
        {k, Map.delete(acct, :root_hash)}
      end)

    {base, _} = CMerkleTree.account_map_uncompact_state(unseeded)

    clones = for _ <- 1..8, do: CMerkleTree.account_map_clone(base)

    results =
      clones
      |> Task.async_stream(fn c -> CMerkleTree.account_map_storage_roots(c, addr) end,
        max_concurrency: 8
      )
      |> Enum.map(fn {:ok, r} -> r end)

    expected = CMerkleTree.account_map_storage_roots(base, addr)
    assert Enum.all?(results, &(&1 == expected))
  end
end
