# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule SecurityCsrcNifTest do
  use ExUnit.Case, async: true

  test "account_map_uncompact_state rejects non-map elems[2] with ArgumentError" do
    assert_raise ArgumentError, fn ->
      CMerkleTree.account_map_uncompact_state({MapMerkleTree, [], :not_a_map})
    end
  end

  test "account_map_proof handles >255-byte storage keys cleanly" do
    map = CMerkleTree.account_map_new()
    addr = <<1::160>>
    long_key = :binary.copy(<<0xAB>>, 300)
    CMerkleTree.account_map_put(map, addr, 1, 10, :keep, <<>>)

    proof = CMerkleTree.account_map_proof(map, addr, long_key)
    assert is_tuple(proof) or is_list(proof) or is_binary(proof)
  end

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
    base = CMerkleTree.account_map_uncompact_state(compacted) |> elem(0)

    expected = CMerkleTree.account_map_storage_roots(base, addr)
    clones = for _ <- 1..4, do: CMerkleTree.account_map_clone(base)

    results =
      clones
      |> Task.async_stream(fn c -> CMerkleTree.account_map_storage_roots(c, addr) end,
        max_concurrency: 4
      )
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.all?(results, &(&1 == expected))
  end
end
