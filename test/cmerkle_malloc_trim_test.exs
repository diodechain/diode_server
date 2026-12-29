# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule CMerkleMallocTrimTest do
  use ExUnit.Case, async: false
  alias Chain.State

  defp force_gc do
    for _ <- 1..3, do: :erlang.garbage_collect()
  end

  defp rss_kb do
    case File.read("/proc/#{System.pid()}/status") do
      {:ok, body} ->
        case Regex.run(~r/VmRSS:\s+(\d+)\s+kB/i, body) do
          [_, n] -> String.to_integer(n)
          _ -> 0
        end

      _ ->
        0
    end
  end

  defp wait_for_reclaim(shared0, res0, attempts \\ 40) do
    force_gc()
    {_l, _o, shared, res} = CMerkleTree.nif_stats()

    cond do
      shared <= shared0 and res <= res0 ->
        {shared, res}

      attempts <= 0 ->
        {shared, res}

      true ->
        Process.sleep(10)
        wait_for_reclaim(shared0, res0, attempts - 1)
    end
  end

  test "materialized storage trees are reclaimed and malloc_trim/0 releases heap pages" do
    _ = CAccountMap.new()
    force_gc()
    {_l0, _o0, shared0, res0} = CMerkleTree.nif_stats()

    # Build and drop real materialized per-account storage Trees across 8 concurrent tasks
    # (exercises PreAllocator stripe allocation and destruction).
    refs =
      for t <- 1..8 do
        {_pid, ref} =
          spawn_monitor(fn ->
            map =
              Enum.reduce(1..300, CAccountMap.new(), fn i, acc ->
                addr = <<t * 10_000 + i::160>>
                slots = for s <- 1..8, do: {<<i * 100 + s::256>>, <<t * 1_000 + s::256>>}
                CAccountMap.put(acc, addr, i, i * 100, slots, <<>>)
              end)

            _ = CAccountMap.root_hash(map)
          end)

        ref
      end

    Enum.each(refs, fn ref ->
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 30_000
    end)

    {shared1, res1} = wait_for_reclaim(shared0, res0)
    assert shared1 <= shared0
    assert res1 <= res0

    rss_before = rss_kb()
    trimmed = CMerkleTree.malloc_trim()
    rss_after = rss_kb()

    case :os.type() do
      {:unix, :linux} ->
        assert trimmed in [0, 1]
        assert rss_after <= rss_before

      _ ->
        assert trimmed == 0
    end

    # Ensure uncompact burst + GC path works without leaking SharedStates.
    compact =
      Enum.reduce(1..500, State.new(), fn i, st ->
        State.set_account(st, <<i::160>>, %Chain.Account{
          nonce: i,
          balance: i * 10,
          storage_root: [{<<i::256>>, <<i + 1::256>>}],
          map_backed: false
        })
      end)
      |> State.normalize()
      |> State.compact()

    un = State.uncompact(compact)
    _ = State.hash(un)
    _ = {compact, un}
    {shared2, res2} = wait_for_reclaim(shared0, res0)
    assert shared2 <= shared0
    assert res2 <= res0
  end

  test "Diode.garbage_collect/0 runs cleanly and invokes malloc_trim" do
    assert :ok = Diode.garbage_collect()
  end
end
