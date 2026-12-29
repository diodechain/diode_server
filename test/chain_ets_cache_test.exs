# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule ChainEtsCacheTest do
  use ExUnit.Case, async: false

  setup_all do
    TestHelper.reset()
  end

  test "bounds hot ETS window and falls back to indexed SQLite for evicted blocks" do
    prev_size = :persistent_term.get({Chain, :cache_size})
    :persistent_term.put({Chain, :cache_size}, 3)

    on_exit(fn ->
      :persistent_term.put({Chain, :cache_size}, prev_size)
    end)

    for _ <- 1..6, do: Chain.Worker.work()
    Model.ChainSql.Writer.wait_for_done()

    peak = Chain.peak()
    assert peak >= 6

    # ETS holds at most 2 * cache_size rows for the hot window (+ 2 rows for genesis parent -1).
    assert :ets.info(Chain, :size) <= 8
    assert :ets.lookup(Chain, peak - 3) == []
    assert :ets.lookup(Chain, peak - 4) == []

    # Evicted early blocks are no longer in ETS but still resolve cleanly via SQLite.
    genesis_hash = Chain.genesis_hash()
    assert :ets.lookup(Chain, 0) == []
    assert :ets.lookup(Chain, genesis_hash) == []
    assert Chain.blockhash(0) == genesis_hash
    assert Chain.block_by_hash?(genesis_hash) == true
    assert Chain.blocknumber(genesis_hash) == 0

    # Hot peak block is cached in ETS.
    peak_hash = Chain.peak_hash()
    assert [{^peak, ^peak_hash}] = :ets.lookup(Chain, peak)
    assert Chain.blockhash(peak) == peak_hash
    assert Chain.blocknumber(peak_hash) == peak
    assert Chain.block_by_hash?(peak_hash) == true

    # Unknown hash returns nil / false.
    missing = <<0::256>>
    assert Chain.block_by_hash?(missing) == false
    assert Chain.blocknumber(missing) == nil
    assert Chain.blockhash(peak + 999) == nil
  end
end
