# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule CMerkleLazyStorageTest do
  use ExUnit.Case, async: false

  alias Chain.{Account, State}

  defp addr(i), do: <<i::unsigned-size(160)>>
  defp slot(i), do: <<i::unsigned-size(256)>>
  defp val(i), do: <<i::unsigned-size(256)>>

  test "empty-storage accounts do not allocate SharedState resources" do
    for _ <- 1..3, do: :erlang.garbage_collect()
    {_l0, _o0, s0, _r0} = CMerkleTree.nif_stats()

    state =
      Enum.reduce(1..500, State.new(), fn i, st ->
        State.set_account(st, addr(i), %Account{nonce: i, balance: i * 100})
      end)

    {_l1, o1, s1, _r1} = CMerkleTree.nif_stats()
    assert o1 == 0
    # Only the single state_trie SharedState should be added (0 for 500 empty accounts).
    assert s1 - s0 <= 1

    # Reads, roots, and proofs still work on lazy empty accounts without allocating.
    assert State.storage_value(state, addr(1), slot(1)) == <<0::256>>
    assert State.storage_size(state, addr(1)) == 0
    assert State.storage_to_list(state, addr(1)) == []
    assert State.storage_get_range(state, addr(1), slot(0), 2) == [{slot(0), nil}, {slot(1), nil}]
    assert is_binary(State.storage_root_hash(state, addr(1)))
    assert is_list(State.storage_get_proofs(state, addr(1), slot(1)))

    {_l2, _o2, s2, _r2} = CMerkleTree.nif_stats()
    assert s2 == s1

    # First non-zero write materializes storage cleanly.
    state = State.storage_put_map(state, %{addr(1) => %{slot(7) => val(99)}})
    assert State.storage_value(state, addr(1), slot(7)) == val(99)
    assert State.storage_size(state, addr(1)) == 1
  end

  test "read-only storage ops on uncompacted CompactStorage do not materialize SharedStates" do
    compact =
      Enum.reduce(1..200, State.new(), fn i, st ->
        storage = for s <- 1..4, do: {slot(i * 10 + s), val(i * 100 + s)}

        State.set_account(st, addr(i), %Account{
          nonce: i,
          balance: i * 10,
          storage_root: storage,
          map_backed: false
        })
      end)
      |> State.normalize()
      |> State.compact()

    for _ <- 1..3, do: :erlang.garbage_collect()
    uncompacted = State.uncompact(compact)
    {_l0, _o0, s0, _r0} = CMerkleTree.nif_stats()

    for i <- 1..200 do
      assert State.storage_value(uncompacted, addr(i), slot(i * 10 + 1)) == val(i * 100 + 1)
      assert State.storage_value(uncompacted, addr(i), slot(999_999)) == <<0::256>>
      assert State.storage_size(uncompacted, addr(i)) == 4
      assert length(State.storage_to_list(uncompacted, addr(i))) == 4

      assert State.storage_get_range(uncompacted, addr(i), slot(i * 10 + 1), 2) == [
               {slot(i * 10 + 1), val(i * 100 + 1)},
               {slot(i * 10 + 2), val(i * 100 + 2)}
             ]
    end

    {_l1, o1, s1, _r1} = CMerkleTree.nif_stats()
    assert o1 == 0
    assert s1 == s0
  end

  test "storage proof on compact account does not materialize SharedState" do
    compact =
      State.new()
      |> State.set_account(addr(1), %Account{
        nonce: 1,
        balance: 42,
        storage_root: [{slot(1), val(11)}, {slot(2), val(22)}],
        map_backed: false
      })
      |> State.normalize()
      |> State.compact()

    uncompacted = State.uncompact(compact)
    _ = compact
    for _ <- 1..3, do: :erlang.garbage_collect()
    {_l0, _o0, s0, _r0} = CMerkleTree.nif_stats()
    proof = State.storage_get_proofs(uncompacted, addr(1), slot(1))
    assert proof != nil
    assert State.storage_value(uncompacted, addr(1), slot(1)) == val(11)
    for _ <- 1..3, do: :erlang.garbage_collect()
    {_l1, o1, s1, _r1} = CMerkleTree.nif_stats()
    assert o1 == 0
    assert s1 <= s0
    assert s1 == 2
  end
end
