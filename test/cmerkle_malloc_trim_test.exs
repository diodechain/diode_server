# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule CMerkleMallocTrimTest do
  use ExUnit.Case, async: false

  test "malloc_trim/0 returns 0 or 1 and releases native heap after uncompact burst" do
    alias Chain.State

    _ = CAccountMap.new()

    compact =
      Enum.reduce(1..2_000, State.new(), fn i, st ->
        storage = for s <- 1..8, do: {<<i * 100 + s::256>>, <<i * 200 + s::256>>}

        State.set_account(st, <<i::160>>, %Chain.Account{
          nonce: i,
          balance: i * 100,
          storage_root: storage,
          code: nil,
          map_backed: false
        })
      end)
      |> State.normalize()
      |> State.compact()

    tasks =
      for _ <- 1..8 do
        Task.async(fn ->
          u = State.uncompact(compact)
          _ = State.hash(u)
          :ok
        end)
      end

    Enum.each(tasks, &Task.await(&1, :infinity))
    for _ <- 1..3, do: :erlang.garbage_collect()

    assert CMerkleTree.malloc_trim() in [0, 1]
    {_locked, orphans, _shared, _res} = CMerkleTree.nif_stats()
    assert orphans == 0
  end
end
