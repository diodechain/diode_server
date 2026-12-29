# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule CMerkleAccountMapDiffTest do
  use ExUnit.Case, async: false

  alias Chain.{Account, State}

  @moduletag timeout: 300_000

  defp addr(i), do: <<i::unsigned-size(160)>>

  defp slot(i), do: <<i::unsigned-size(256)>>

  defp build_map(n, mutate \\ nil) do
    Enum.reduce(1..n, CAccountMap.new(), fn i, acc ->
      storage = [{slot(i), <<i * 3::unsigned-size(256)>>}]

      nonce = if mutate == {:nonce, i}, do: i + 1000, else: i
      balance = if mutate == {:balance, i}, do: i * 9_999, else: i * 1_000
      code = if mutate == {:code, i}, do: <<i, i + 1>>, else: <<i>>

      CAccountMap.put(acc, addr(i), nonce, balance, storage, code)
    end)
  end

  defp full_addrs(map_a, map_b) do
    CAccountMap.difference_full(map_a, map_b)
    |> Enum.map(fn {addr, _, _, _, _, _} -> addr end)
    |> Enum.sort()
  end

  defp assert_difference_full_shape(map_a, map_b) do
    full = CAccountMap.difference_full(map_a, map_b)
    assert is_list(full)

    for {addr, _side_a, _side_b, storage_diff, root_a, root_b} <- full do
      assert byte_size(addr) == 20
      assert is_list(storage_diff) or is_map(storage_diff)
      assert root_a == nil or match?(<<_::binary-size(32)>>, root_a)
      assert root_b == nil or match?(<<_::binary-size(32)>>, root_b)
      in_a = CAccountMap.get(map_a, addr) != :undefined
      in_b = CAccountMap.get(map_b, addr) != :undefined
      assert in_a or in_b
    end

    full
  end

  describe "difference_full" do
    test "empty maps" do
      a = CAccountMap.new()
      b = CAccountMap.new()
      assert CAccountMap.difference_full(a, b) == []
    end

    test "identical maps" do
      a = build_map(40)
      b = CAccountMap.clone(a)
      assert CAccountMap.difference_full(a, b) == []
    end

    test "same shared map resource" do
      a = build_map(10)
      assert CAccountMap.difference_full(a, a) == []
    end

    test "add-only and delete-only accounts" do
      a = build_map(30)
      b = build_map(35)
      assert full_addrs(a, b) == Enum.map(31..35, &addr/1) |> Enum.sort()
      assert_difference_full_shape(a, b)

      c = build_map(20)
      assert full_addrs(a, c) == Enum.map(21..30, &addr/1) |> Enum.sort()
      assert_difference_full_shape(a, c)
    end

    test "scalar field mutations" do
      base = build_map(50)

      for mutate <- [{:nonce, 3}, {:balance, 7}, {:code, 11}] do
        fork = CAccountMap.clone(base)
        {kind, i} = mutate
        storage = [{slot(i), <<i::unsigned-size(256)>>}]

        fork =
          case kind do
            :nonce -> CAccountMap.put(fork, addr(i), i + 500, i * 1_000, storage, <<i>>)
            :balance -> CAccountMap.put(fork, addr(i), i, i * 50_000, storage, <<i>>)
            :code -> CAccountMap.put(fork, addr(i), i, i * 1_000, storage, <<99, 88>>)
          end

        assert full_addrs(base, fork) == [addr(i)]
        assert_difference_full_shape(base, fork)
      end
    end

    test "storage mutation" do
      a = build_map(25)
      b = CAccountMap.clone(a)
      id = addr(5)

      b =
        CAccountMap.storage_put_map(b, %{
          id => %{slot(99_999) => <<99_999::unsigned-size(256)>>}
        })

      assert full_addrs(a, b) == [id]
      assert_difference_full_shape(a, b)
      assert CAccountMap.storage_get(b, id, slot(99_999)) == <<99_999::unsigned-size(256)>>
      assert CAccountMap.storage_get(a, id, slot(99_999)) == nil
    end

    test "shared storage trie across accounts" do
      storage = [{slot(1), <<1::unsigned-size(256)>>}]

      a =
        Enum.reduce(1..12, CAccountMap.new(), fn i, acc ->
          CAccountMap.put(acc, addr(i), i, i * 10, storage, <<>>)
        end)

      b = CAccountMap.clone(a)
      assert CAccountMap.difference_full(a, b) == []

      b = CAccountMap.put(b, addr(3), 99, 999, storage, <<1>>)
      assert full_addrs(a, b) == [addr(3)]
      assert_difference_full_shape(a, b)
    end

    test "compact maps via State.compact" do
      live =
        State.new()
        |> then(fn st ->
          Enum.reduce(1..80, st, fn i, acc ->
            storage = [{slot(i), <<i::unsigned-size(256)>>}]

            acc0 = %{
              Account.new(nonce: i, balance: i)
              | storage_root: storage,
                map_backed: false,
                root_hash: nil
            }

            State.set_account(acc, addr(i), acc0)
          end)
        end)

      compact = State.compact(live)
      compact_nif = State.uncompact(compact).accounts

      fork =
        live
        |> State.clone()
        |> State.storage_put_map(%{
          addr(10) => %{slot(50_000) => <<50_000::unsigned-size(256)>>}
        })

      assert full_addrs(compact_nif, fork.accounts) == [addr(10)]
      assert_difference_full_shape(compact_nif, fork.accounts)
      assert CAccountMap.difference_full(compact_nif, live.accounts) == []
    end

    @tag :slow
    test "randomized difference_full consistency" do
      for seed <- 1..50 do
        :rand.seed(:exsss, {seed, seed, seed})
        n = :rand.uniform(120) + 5
        a = build_map(n)
        b = CAccountMap.clone(a)

        mutations = :rand.uniform(15) + 1

        b =
          Enum.reduce(1..mutations, b, fn _, acc ->
            i = :rand.uniform(n)
            id = addr(i)

            case :rand.uniform(4) do
              1 ->
                CAccountMap.delete(acc, id)

              2 ->
                storage = [{slot(i + 10_000), <<i::unsigned-size(256)>>}]
                CAccountMap.put(acc, id, i + 1, i * 2_000, storage, <<i>>)

              _ ->
                case CAccountMap.get(acc, id) do
                  :undefined ->
                    acc

                  {_nonce, _balance, _root, _code} ->
                    CAccountMap.storage_put_map(acc, %{
                      id => %{slot(i + 20_000) => <<i * 2::unsigned-size(256)>>}
                    })
                end
            end
          end)

        full = assert_difference_full_shape(a, b)

        if CAccountMap.root_hash(a) == CAccountMap.root_hash(b) do
          assert full == []
        else
          assert full != []
        end
      end
    end
  end

  describe "Chain.State.difference round-trip smoke" do
    test "native path matches apply_difference" do
      prev =
        State.new()
        |> then(fn st ->
          Enum.reduce(1..30, st, fn i, acc ->
            storage = [{slot(i), <<i::unsigned-size(256)>>}]

            State.set_account(acc, addr(i), %{
              Account.new(nonce: i)
              | storage_root: storage,
                map_backed: false,
                root_hash: nil
            })
          end)
        end)

      next =
        prev
        |> State.clone()
        |> State.storage_put_map(%{
          addr(7) => %{slot(77_777) => <<77_777::unsigned-size(256)>>}
        })

      delta = State.difference(prev, next)

      restored =
        prev
        |> State.clone()
        |> State.apply_difference(delta)
        |> State.normalize()

      assert State.hash(restored) == State.hash(next)
    end

    test "difference_full storage_diff matches full-scan reference across clean, COW, and mixed trees" do
      null = <<0::unsigned-size(256)>>

      ref_diff = fn map_a, map_b ->
        all_keys = MapSet.union(MapSet.new(Map.keys(map_a)), MapSet.new(Map.keys(map_b)))

        all_keys
        |> Enum.reduce(%{}, fn k, acc ->
          va = Map.get(map_a, k)
          vb = Map.get(map_b, k)
          if va == vb, do: acc, else: Map.put(acc, k, {va, vb})
        end)
      end

      assert_storage_diff = fn am_a, am_b, id, expected_map ->
        full = CAccountMap.difference_full(am_a, am_b)

        case Enum.find(full, fn {addr_k, _, _, _, _, _} -> addr_k == id end) do
          nil ->
            assert expected_map == %{}

          {^id, _sa, _sb, storage_diff, _ra, _rb} ->
            # Ensure zero duplicate keys from diff_visit
            keys = Enum.map(storage_diff, &elem(&1, 0))
            assert length(keys) == length(Enum.uniq(keys))
            assert CAccountMap.decode_storage_diff(storage_diff) == expected_map
        end
      end

      id = addr(42)

      # 1. Mixed leaf (<=16) vs internal (>16) with overlap, modification, leaf-only, subtree-only
      small_map =
        for i <- 1..10, into: %{} do
          {slot(i), <<i * 11::unsigned-size(256)>>}
        end
        |> Map.put(slot(900), <<900::unsigned-size(256)>>)

      big_map =
        for i <- 1..64, into: %{} do
          val = if i in [2, 5], do: i * 999, else: i * 11
          {slot(i), <<val::unsigned-size(256)>>}
        end

      am_small =
        CAccountMap.new()
        |> CAccountMap.put(id, 1, 100, Map.to_list(small_map), <<1>>)

      am_big =
        CAccountMap.new()
        |> CAccountMap.put(id, 1, 100, Map.to_list(big_map), <<1>>)

      # Force clean hash_values on both cross-pool tries
      _ = CAccountMap.root_hash(am_small)
      _ = CAccountMap.root_hash(am_big)

      assert_storage_diff.(am_small, am_big, id, ref_diff.(small_map, big_map))
      assert_storage_diff.(am_big, am_small, id, ref_diff.(big_map, small_map))

      # 2. Same-pool COW fork with edit+revert, modification, insert, and zero-delete
      am_fork =
        CAccountMap.clone(am_big)
        |> CAccountMap.storage_put_map(%{
          id => %{
            slot(3) => <<777::unsigned-size(256)>>,
            slot(4) => null,
            slot(500) => <<500::unsigned-size(256)>>
          }
        })
        |> CAccountMap.storage_put_map(%{
          id => %{
            slot(3) => Map.fetch!(big_map, slot(3))
          }
        })

      fork_map =
        big_map
        |> Map.delete(slot(4))
        |> Map.put(slot(500), <<500::unsigned-size(256)>>)

      _ = CAccountMap.root_hash(am_fork)
      assert_storage_diff.(am_big, am_fork, id, ref_diff.(big_map, fork_map))
      assert_storage_diff.(am_fork, am_big, id, ref_diff.(fork_map, big_map))
    end
  end
end
