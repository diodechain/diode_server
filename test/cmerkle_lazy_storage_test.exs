# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule CMerkleLazyStorageTest do
  use ExUnit.Case, async: false

  alias Chain.{Account, State}

  defp addr(i), do: <<i::unsigned-size(160)>>
  defp slot(i), do: <<i::unsigned-size(256)>>
  defp val(i), do: <<i::unsigned-size(256)>>

  defp force_gc do
    for _ <- 1..3, do: :erlang.garbage_collect()
  end

  test "empty-storage accounts do not allocate SharedState resources" do
    force_gc()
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

    # Missing account storage_get_range returns zero-valued entries; wraparound stops at max uint256.
    assert State.storage_get_range(state, addr(9_999), slot(0), 2) == [
             {slot(0), nil},
             {slot(1), nil}
           ]

    max_key = <<0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF::256>>
    assert State.storage_get_range(state, addr(1), max_key, 3) == [{max_key, nil}]

    {_l2, _o2, s2, _r2} = CMerkleTree.nif_stats()
    assert s2 == s1

    # First non-zero write materializes storage cleanly.
    state = State.storage_put_map(state, %{addr(1) => %{slot(7) => val(99)}})
    assert State.storage_value(state, addr(1), slot(7)) == val(99)
    assert State.storage_size(state, addr(1)) == 1

    # Replacing live account with nil / [] drops storage without error.
    state = State.set_account(state, addr(1), %Account{nonce: 2, balance: 50, storage_root: []})
    assert State.storage_size(state, addr(1)) == 0
    assert State.storage_value(state, addr(1), slot(7)) == <<0::256>>
  end

  test "read-only storage ops on uncompacted CompactStorage do not materialize SharedStates" do
    live =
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

    compact = State.compact(live)
    force_gc()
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

    # Exact root and proof equivalence vs materialized live tree.
    assert State.storage_root_hash(uncompacted, addr(1)) == State.storage_root_hash(live, addr(1))

    assert State.storage_get_proofs(uncompacted, addr(1), slot(11)) ==
             State.storage_get_proofs(live, addr(1), slot(11))

    {_l1, o1, s1, _r1} = CMerkleTree.nif_stats()
    assert o1 == 0
    assert s1 == s0
  end

  test "storage proof on compact account does not materialize SharedState (relative delta)" do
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
    force_gc()
    {_l0, _o0, s0, _r0} = CMerkleTree.nif_stats()

    proof1 = State.storage_get_proofs(uncompacted, addr(1), slot(1))
    proof2 = State.storage_get_proofs(uncompacted, addr(1), slot(1))
    assert proof1 == proof2
    assert State.storage_value(uncompacted, addr(1), slot(1)) == val(11)

    force_gc()
    {_l1, o1, s1, _r1} = CMerkleTree.nif_stats()
    assert o1 == 0
    assert s1 <= s0
  end

  test "raw compact slot list deduplicates last-write-wins and drops zero tombstones" do
    k1 = slot(1)
    k2 = slot(2)
    k3 = slot(3)

    raw = %{
      addr(1) => %Account{
        nonce: 0,
        balance: 0,
        storage_root: [
          {k1, val(10)},
          {k1, val(20)},
          {k2, val(30)},
          {k2, <<0::256>>},
          {k3, val(40)}
        ],
        map_backed: false
      }
    }

    {map, _hash} = CAccountMap.uncompact_state(raw)
    assert CAccountMap.storage_get(map, addr(1), k1) == val(20)
    assert CAccountMap.storage_get(map, addr(1), k2) == nil
    assert CAccountMap.storage_get(map, addr(1), k3) == val(40)
    assert CAccountMap.storage_size(map, addr(1)) == 2
    assert Enum.sort(CAccountMap.storage_to_list(map, addr(1))) == [{k1, val(20)}, {k3, val(40)}]

    assert CAccountMap.storage_get_range(map, addr(1), k1, 3) == [
             {k1, val(20)},
             {k2, nil},
             {k3, val(40)}
           ]

    root_before = CAccountMap.storage_root_hash(map, addr(1))
    CAccountMap.storage_put_map(map, %{addr(1) => %{slot(99) => val(99)}})
    assert CAccountMap.storage_get(map, addr(1), k1) == val(20)
    assert CAccountMap.storage_get(map, addr(1), k2) == nil
    assert CAccountMap.storage_size(map, addr(1)) == 3
    refute CAccountMap.storage_root_hash(map, addr(1)) == root_before
  end

  test "non-32-byte compact storage key is rejected with ArgumentError" do
    bad = %{
      addr(1) => %Account{
        nonce: 0,
        balance: 0,
        storage_root: [{<<1, 2, 3>>, val(1)}],
        map_backed: false
      }
    }

    assert_raise ArgumentError, fn ->
      CAccountMap.uncompact_state(bad)
    end
  end

  test "lazy-empty, live-empty, and non-empty difference_full agree" do
    a =
      State.new()
      |> State.set_account(addr(1), %Account{nonce: 1, balance: 10})
      |> State.set_account(addr(2), %Account{nonce: 1, balance: 20})

    b =
      State.clone(a)
      |> State.storage_put_map(%{addr(2) => %{slot(1) => val(1)}})
      |> State.storage_put_map(%{addr(2) => %{slot(1) => <<0::256>>}})

    assert State.difference(a, b) == []

    c = State.clone(a) |> State.storage_put_map(%{addr(2) => %{slot(1) => val(5)}})
    assert [{_, %{state: diff_slots}}] = State.difference(a, c)
    assert diff_slots == %{slot(1) => {nil, val(5)}}
  end

  test "large compact account range read stays fast via binary search" do
    slots = for i <- 1..2_000, do: {slot(i * 2), val(i)}

    compact =
      State.new()
      |> State.set_account(addr(1), %Account{
        nonce: 1,
        balance: 1,
        storage_root: slots,
        map_backed: false
      })
      |> State.normalize()
      |> State.compact()

    un = State.uncompact(compact)
    res = State.storage_get_range(un, addr(1), slot(1_000), 255)
    assert length(res) == 255
    assert hd(res) == {slot(1_000), val(500)}
    assert Enum.at(res, 1) == {slot(1_001), nil}
    assert Enum.at(res, 2) == {slot(1_002), val(501)}
  end
end
