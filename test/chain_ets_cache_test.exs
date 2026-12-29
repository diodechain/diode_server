# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule ChainEtsCacheTest do
  use ExUnit.Case, async: false
  alias Chain.Block

  setup_all do
    TestHelper.reset()
  end

  test "cache_size/0 falls back to default for empty, zero, or negative CHAIN_CACHE_SIZE" do
    prev_term = :persistent_term.get({Chain, :cache_size})
    prev_env = System.get_env("CHAIN_CACHE_SIZE")
    :persistent_term.erase({Chain, :cache_size})

    on_exit(fn ->
      :persistent_term.put({Chain, :cache_size}, prev_term)

      case prev_env do
        nil -> System.delete_env("CHAIN_CACHE_SIZE")
        val -> System.put_env("CHAIN_CACHE_SIZE", val)
      end
    end)

    for bad <- ["", "0", "-1", "-100"] do
      System.put_env("CHAIN_CACHE_SIZE", bad)
      assert Chain.cache_size() == 50_000
    end

    System.put_env("CHAIN_CACHE_SIZE", "25")
    assert Chain.cache_size() == 25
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

  test "evicted blockhash resolves from pending Writer number map before SQLite flush" do
    prev_size = :persistent_term.get({Chain, :cache_size})
    :persistent_term.put({Chain, :cache_size}, 2)

    on_exit(fn ->
      try do
        :sys.resume(Model.ChainSql.Writer)
      catch
        _, _ -> :ok
      end

      :persistent_term.put({Chain, :cache_size}, prev_size)
    end)

    Model.ChainSql.Writer.wait_for_done()
    peak = Chain.peak()
    peak_hash = Chain.peak_hash()

    # Suspend Writer so submit_block_number stays queued in ETS/mailbox (not flushed to SQLite).
    :sys.suspend(Model.ChainSql.Writer)
    Model.ChainSql.put_block_number(peak_hash)
    assert Model.ChainSql.Writer.peek_number(peak) == peak_hash

    # Evict peak from Chain ETS manually (simulating cache_size < backlog).
    :ets.delete(Chain, peak)
    :ets.delete(Chain, peak_hash)
    assert Chain.blockhash(peak) == peak_hash

    :sys.resume(Model.ChainSql.Writer)
    Model.ChainSql.Writer.wait_for_done()
    assert Model.ChainSql.Writer.peek_number(peak) == nil
    assert Chain.blockhash(peak) == peak_hash
    :ets.insert(Chain, [{peak, peak_hash}, {peak_hash, peak}])
  end

  test "Chain.Alt tracks alt blocks, ignores promoted hashes, and trims past 1000 entries" do
    peak_block = Chain.with_peak(fn b -> b end)
    peak_hash = Block.hash(peak_block)

    # Late ets_add_alt on an already-promoted normative block must NOT shadow it.
    Chain.ets_add_alt(peak_block)
    assert :ets.lookup(Chain.Alt, peak_hash) == []

    # Trim when exceeding 1,000 entries.
    for i <- 1..1_005 do
      :ets.insert(Chain.Alt, {<<i::256>>, true})
    end

    alt =
      Block.create_empty(peak_block, Diode.miner(), Block.timestamp(peak_block) + 1)
      |> Block.sign(Diode.miner())

    Chain.ets_add_alt(alt)
    assert :ets.info(Chain.Alt, :size) == 1
    assert Chain.block_by_hash?(Block.hash(alt)) == true
  end

  test "SQLite alt-block fallback returns true when number IS NULL" do
    peak_block = Chain.with_peak(fn b -> b end)

    alt =
      Block.create_empty(peak_block, Diode.miner(), Block.timestamp(peak_block) + 2)
      |> Block.sign(Diode.miner())

    alt_hash = Block.hash(alt)

    Model.ChainSql.put_new_block(alt)
    Model.ChainSql.Writer.wait_for_done()
    :ets.delete(Chain.Alt, alt_hash)
    :ets.delete(Chain, alt_hash)

    assert Model.ChainSql.block_number_by_hash(alt_hash) == true
    assert Chain.block_by_hash?(alt_hash) == true
  end

  test "reorg clears stale branch entries outside the new canonical hot window" do
    prev_size = :persistent_term.get({Chain, :cache_size})
    :persistent_term.put({Chain, :cache_size}, 3)

    on_exit(fn ->
      :persistent_term.put({Chain, :cache_size}, prev_size)
    end)

    Model.ChainSql.Writer.wait_for_done()
    # Ensure a stale high-height entry from an abandoned branch exists in ETS.
    fake_hash = :crypto.strong_rand_bytes(32)
    :ets.insert(Chain, [{9_999, fake_hash}, {fake_hash, 9_999}])
    assert :ets.member(Chain, 9_999)

    peak_block = Chain.with_peak(fn b -> b end)
    # Invoke handle_call on a reorg path (parent_hash != peak_hash, higher difficulty) via
    # resetting state to genesis and verifying clear + refetch behavior cleanly.
    Chain.set_state(Chain.state())
    assert not :ets.member(Chain, 9_999)
    assert Chain.blockhash(Block.number(peak_block)) == Block.hash(peak_block)
  end
end
