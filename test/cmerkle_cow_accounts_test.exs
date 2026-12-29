defmodule CMerkleCowAccountsTest do
  use ExUnit.Case, async: false

  alias Chain.Account

  defp addr(n), do: <<n::160>>
  defp slot(n), do: <<n::256>>

  defp wait_for_reclaim(base_shared, attempts \\ 40) do
    :erlang.garbage_collect()
    {_, _, s, _} = CMerkleTree.nif_stats()

    if s <= base_shared or attempts <= 0 do
      s
    else
      Process.sleep(10)
      wait_for_reclaim(base_shared, attempts - 1)
    end
  end

  test "base account tombstone delete, clone, difference_full, and re-insert" do
    a1 = addr(1)
    a2 = addr(2)

    base = CAccountMap.new()
    CAccountMap.put(base, a1, 1, 100, [{slot(1), slot(11)}], nil)
    CAccountMap.put(base, a2, 2, 200, [{slot(2), slot(22)}], nil)
    CAccountMap.lock(base)

    # Delete a1 from clone (overlay tombstone over immutable base).
    c1 = CAccountMap.clone(base)
    CAccountMap.delete(c1, a1)
    assert CAccountMap.size(c1) == 1
    assert CAccountMap.get(c1, a1) == :undefined
    assert CAccountMap.get(base, a1) != :undefined
    assert length(CAccountMap.to_list(c1)) == 1

    # Clone a map that carries an overlay tombstone.
    c2 = CAccountMap.clone(c1)
    assert CAccountMap.size(c2) == 1
    assert CAccountMap.get(c2, a1) == :undefined
    assert {_, _, _, _} = CAccountMap.get(c2, a2)

    deleted_diff = CAccountMap.difference_full(c2, base)
    assert [{^a1, nil, {1, 100, ""}, [{<<1::256>>, {nil, <<11::256>>}}], nil, _}] = deleted_diff

    # Re-insert deleted base account without affecting c1 or base.
    CAccountMap.put(c2, a1, 3, 300, [{slot(3), slot(33)}], nil)
    assert CAccountMap.size(c2) == 2
    assert {3, 300, _, ""} = CAccountMap.get(c2, a1)
    assert CAccountMap.storage_get(c2, a1, slot(3)) == slot(33)
    assert CAccountMap.storage_get(c2, a1, slot(1)) == nil
    assert CAccountMap.get(c1, a1) == :undefined
    assert {1, 100, _, ""} = CAccountMap.get(base, a1)
    assert CAccountMap.storage_get(base, a1, slot(1)) == slot(11)
  end

  test "frozen compact storage serves get/range/list/size directly and normalizes raw lists" do
    a_big = addr(10)
    a_dup = addr(11)

    slots_map = Map.new(1..2_000, fn i -> {slot(i), slot(i * 10)} end)
    ref_am = CAccountMap.new()
    CAccountMap.put(ref_am, a_big, 1, 0, Map.to_list(slots_map), nil)
    {_, _, expected_root, _} = CAccountMap.get(ref_am, a_big)

    raw_dup_slots = [
      {slot(5), slot(50)},
      {slot(5), slot(500)},
      {slot(7), slot(70)},
      {slot(7), <<0::256>>},
      {slot(2), slot(20)}
    ]

    ref_dup = CAccountMap.new()
    CAccountMap.put(ref_dup, a_dup, 0, 0, [{slot(2), slot(20)}, {slot(5), slot(500)}], nil)
    {_, _, expected_dup_root, _} = CAccountMap.get(ref_dup, a_dup)

    compact = %{
      a_big => %Account{
        nonce: 1,
        balance: 0,
        storage_root: {MapMerkleTree, [], slots_map},
        code: nil,
        map_backed: false,
        root_hash: expected_root
      },
      a_dup => %Account{
        nonce: 0,
        balance: 0,
        storage_root: raw_dup_slots,
        code: nil,
        map_backed: false,
        root_hash: expected_dup_root
      }
    }

    {am, _root} = CAccountMap.uncompact_state(compact)
    CAccountMap.lock(am)

    # Raw duplicate/tombstone list normalized to last-write-wins without zero tombstones.
    assert CAccountMap.storage_size(am, a_dup) == 2
    assert CAccountMap.storage_get(am, a_dup, slot(5)) == slot(500)
    assert CAccountMap.storage_get(am, a_dup, slot(7)) == nil

    assert Enum.sort(CAccountMap.storage_to_list(am, a_dup)) == [
             {slot(2), slot(20)},
             {slot(5), slot(500)}
           ]

    assert CAccountMap.storage_get_range(am, a_dup, slot(4), 4) == [
             {slot(4), nil},
             {slot(5), slot(500)},
             {slot(6), nil},
             {slot(7), nil}
           ]

    # Frozen 2,000-slot compact storage reads/range/list/size/proof match reference tree.
    assert CAccountMap.storage_size(am, a_big) == 2_000
    assert CAccountMap.storage_get(am, a_big, slot(1_234)) == slot(12_340)
    assert CAccountMap.storage_get(am, a_big, slot(9_999)) == nil
    assert length(CAccountMap.storage_to_list(am, a_big)) == 2_000

    assert CAccountMap.storage_get_range(am, a_big, slot(1_999), 4) == [
             {slot(1_999), slot(19_990)},
             {slot(2_000), slot(20_000)},
             {slot(2_001), nil},
             {slot(2_002), nil}
           ]

    assert CAccountMap.storage_get_proofs(am, a_big, slot(1_234)) ==
             CAccountMap.storage_get_proofs(ref_am, a_big, slot(1_234))

    # Repeated storage_roots and storage_get_proofs reuse cached roots blob & read-only Tree.
    expected_roots = CMerkleTree.account_map_storage_roots(ref_am, a_big)
    assert byte_size(expected_roots) == 544
    assert CMerkleTree.account_map_storage_roots(am, a_big) == expected_roots

    {roots_us, roots_again} =
      :timer.tc(fn -> CMerkleTree.account_map_storage_roots(am, a_big) end)

    assert roots_again == expected_roots
    assert roots_us < 5_000

    {proofs_us, _} =
      :timer.tc(fn ->
        for i <- 1..50 do
          assert CAccountMap.storage_get_proofs(am, a_big, slot(i * 37)) ==
                   CAccountMap.storage_get_proofs(ref_am, a_big, slot(i * 37))
        end
      end)

    assert proofs_us < 200_000
  end

  test "account_map_put with :keep preserves compact base storage" do
    a = addr(20)
    ref = CAccountMap.new()
    CAccountMap.put(ref, a, 1, 10, [{slot(1), slot(111)}], nil)
    {_, _, sroot, _} = CAccountMap.get(ref, a)

    {am, _} =
      CAccountMap.uncompact_state(%{
        a => %Account{
          nonce: 1,
          balance: 10,
          storage_root: {MapMerkleTree, [], %{slot(1) => slot(111)}},
          code: nil,
          map_backed: false,
          root_hash: sroot
        }
      })

    CAccountMap.lock(am)
    w = CAccountMap.clone(am)
    CAccountMap.put(w, a, 2, 99, :keep, <<1, 2, 3>>)

    assert {2, 99, ^sroot, <<1, 2, 3>>} = CAccountMap.get(w, a)
    assert CAccountMap.storage_get(w, a, slot(1)) == slot(111)
    assert {1, 10, ^sroot, ""} = CAccountMap.get(am, a)
  end

  test "uncompact_state from unlocked resource clones live storage wrappers" do
    a = addr(30)
    input_am = CAccountMap.new()
    CAccountMap.put(input_am, a, 1, 50, [{slot(1), slot(11)}], nil)

    {am, root_before} = CAccountMap.uncompact_state(input_am)
    CAccountMap.lock(am)

    # Mutating input_am must not mutate am or desync am's state_trie.
    CAccountMap.storage_put_map(input_am, %{a => %{slot(2) => slot(22)}})

    assert CAccountMap.storage_get(input_am, a, slot(2)) == slot(22)
    assert CAccountMap.storage_get(am, a, slot(2)) == nil
    assert CAccountMap.storage_get(am, a, slot(1)) == slot(11)
    assert CAccountMap.root_hash(am) == root_before
  end

  test "promote_overlay_to_base compacts overlay across repeated lock/clone cycles" do
    base = CAccountMap.new()

    for i <- 1..50 do
      CAccountMap.put(base, addr(i), 1, i, nil, nil)
    end

    CAccountMap.lock(base)

    cur =
      Enum.reduce(1..500, base, fn step, prev ->
        next = CAccountMap.clone(prev)

        for j <- 0..9 do
          id = 1_000 + rem(step * 10 + j, 5_000)
          CAccountMap.put(next, addr(id), step, id, nil, nil)
        end

        CAccountMap.lock(next)
        next
      end)

    # Verify latest entries survive compaction and base remains untouched.
    assert CAccountMap.size(base) == 50
    assert CAccountMap.size(cur) == 5_050
    assert {500, 1_000, _, ""} = CAccountMap.get(cur, addr(1_000))
    assert CAccountMap.get(base, addr(1_000)) == :undefined

    # Verify clone after 500 cycles stays fast and clean.
    {clone_us, cloned} = :timer.tc(fn -> CAccountMap.clone(cur) end)
    assert CAccountMap.size(cloned) == 5_050
    assert clone_us < 50_000
  end

  test "concurrent lock, clone, delete, and storage reads on BaseAccounts + overlay" do
    {_, _, s0, _} = CMerkleTree.nif_stats()

    a_list = for i <- 1..40, do: addr(i)

    run = fn ->
      base = CAccountMap.new()

      for {a, i} <- Enum.with_index(a_list, 1) do
        CAccountMap.put(base, a, i, i * 10, [{slot(i), slot(i * 100)}], nil)
      end

      CAccountMap.lock(base)

      tasks =
        for t <- 1..8 do
          Task.async(fn ->
            w = CAccountMap.clone(base)
            idx = rem(t, length(a_list))
            target = Enum.at(a_list, idx)
            CAccountMap.delete(w, target)
            CAccountMap.put(w, addr(200 + t), t, t, [{slot(t), slot(t * 7)}], nil)
            CAccountMap.lock(w)
            assert CAccountMap.get(w, target) == :undefined
            assert CAccountMap.storage_get(w, addr(200 + t), slot(t)) == slot(t * 7)
            assert CAccountMap.storage_get(base, target, slot(idx + 1)) == slot((idx + 1) * 100)
            :ok
          end)
        end

      assert Enum.all?(Task.await_many(tasks, 15_000), &(&1 == :ok))
    end

    run.()
    assert wait_for_reclaim(s0) <= s0
  end

  test "account_map_put replacing existing account skips wasted storage alloc/clone" do
    a = addr(99)
    base = CAccountMap.new()
    CAccountMap.put(base, a, 1, 10, [{slot(1), slot(11)}], nil)
    CAccountMap.lock(base)

    w = CAccountMap.clone(base)
    # Overwrite existing base account with explicit nil storage and new account with explicit nil.
    CAccountMap.put(w, a, 2, 20, nil, nil)
    CAccountMap.put(w, addr(100), 1, 30, nil, nil)

    assert CAccountMap.storage_get(w, a, slot(1)) == nil
    assert CAccountMap.storage_get(base, a, slot(1)) == slot(11)
    assert CAccountMap.size(w) == 2
  end
end
