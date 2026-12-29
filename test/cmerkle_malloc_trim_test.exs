# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule CMerkleMallocTrimTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Chain.State

  defp force_gc do
    for _ <- 1..3, do: :erlang.garbage_collect()
  end

  defp rss_kb do
    {:ok, body} = File.read("/proc/#{System.pid()}/status")
    [_, n] = Regex.run(~r/VmRSS:\s+(\d+)\s+kB/i, body)
    String.to_integer(n)
  end

  defp wait_for_reclaim(shared0, attempts \\ 40) do
    force_gc()
    {_l, _o, shared, _res} = CMerkleTree.nif_stats()

    if shared <= shared0 or attempts <= 0 do
      shared
    else
      Process.sleep(10)
      wait_for_reclaim(shared0, attempts - 1)
    end
  end

  defp run_materialized_burst(tasks, accts_per_task, slots_per_acct) do
    parent = self()

    refs =
      for t <- 1..tasks do
        {_pid, ref} =
          spawn_monitor(fn ->
            map =
              Enum.reduce(1..accts_per_task, CAccountMap.new(), fn i, acc ->
                addr = <<t * 100_000 + i::160>>

                slots =
                  for s <- 1..slots_per_acct, do: {<<i * 100 + s::256>>, <<t * 1_000 + s::256>>}

                CAccountMap.put(acc, addr, i, i * 100, slots, <<>>)
              end)

            _ = CAccountMap.root_hash(map)
            send(parent, {:peak_ready, self()})

            receive do
              :release -> :ok
            end
          end)

        ref
      end

    pids =
      for _ <- 1..tasks do
        receive do
          {:peak_ready, pid} -> pid
        after
          30_000 -> flunk("timed out waiting for burst workers")
        end
      end

    rss_peak =
      case :os.type() do
        {:unix, :linux} -> rss_kb()
        _ -> 0
      end

    Enum.each(pids, &send(&1, :release))

    Enum.each(refs, fn ref ->
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 30_000
    end)

    rss_peak
  end

  test "materialized storage trees are reclaimed and malloc_trim/0 releases heap pages" do
    _ = CAccountMap.new()
    force_gc()
    {_l0, _o0, shared0, _res0} = CMerkleTree.nif_stats()

    # Build and drop real materialized per-account storage Trees across 8 concurrent tasks
    # (exercises PreAllocator stripe allocation and destruction).
    rss_peak = run_materialized_burst(8, 500, 12)
    shared1 = wait_for_reclaim(shared0)
    assert shared1 <= shared0

    trimmed = CMerkleTree.malloc_trim()

    case :os.type() do
      {:unix, :linux} ->
        rss_after = rss_kb()
        assert trimmed == 1
        assert rss_after < rss_peak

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
    assert wait_for_reclaim(shared0) <= shared0
  end

  test "Diode.garbage_collect/0 runs cleanly and invokes malloc_trim" do
    log =
      capture_log([level: :info], fn ->
        assert :ok = Diode.garbage_collect()
      end)

    assert log =~ "malloc_trim: "
  end
end
