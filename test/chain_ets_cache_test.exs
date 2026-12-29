# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule ChainEtsCacheTest do
  use ExUnit.Case, async: false
  alias Chain.Block

  setup_all do
    TestHelper.reset()
  end

  defp resume_writer do
    try do
      :sys.resume(Model.ChainSql.Writer)
    catch
      _, _ -> :ok
    end
  end

  defp mine_alt(parent, ts_offset) do
    Block.create_empty(parent, Diode.miner(), Block.timestamp(parent) + ts_offset)
    |> Block.sign(Diode.miner())
  end

  defp insert_block_for_reorg(block, td) do
    hash = Block.hash(block)
    BlockProcess.cache_block(block)

    :ets.insert(
      Chain.BlockCache,
      {hash,
       %Chain.BlockCache{
         difficulty: max(1, td),
         total_difficulty: td,
         epoch: Block.epoch(block),
         last_final: nil
       }}
    )

    Model.ChainSql.put_new_block(block)
    Chain.ets_add_alt(block)
    block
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

  test "Writer.peek_number/1 resolves unflushed SQLite NULL number and Writer.peek/1 resolves unflushed block" do
    on_exit(&resume_writer/0)

    Model.ChainSql.Writer.wait_for_done()
    peak_block = Chain.with_peak(fn b -> b end)
    alt = mine_alt(peak_block, 11)
    alt_hash = Block.hash(alt)
    alt_num = Block.number(alt)

    # First verify Writer.peek/1 on an unflushed block (not yet in SQLite or Chain ETS).
    assert Chain.block_by_hash?(alt_hash) == false
    Model.Ets.put(Model.ChainSql.Writer, alt_hash, alt)
    assert Model.ChainSql.Writer.peek(alt_hash) != nil
    assert Chain.block_by_hash?(alt_hash) == true
    Model.Ets.remove(Model.ChainSql.Writer, alt_hash)
    assert Chain.block_by_hash?(alt_hash) == false

    # Persist alt into SQLite with number IS NULL.
    Model.ChainSql.put_new_block(alt)
    Model.ChainSql.Writer.wait_for_done()
    assert Chain.blocknumber(alt_hash) == alt_num

    # Now alt is persisted in SQLite with number IS NULL (and not in Chain ETS).
    assert Model.ChainSql.block_number_by_hash(alt_hash) == true
    assert Model.ChainSql.block_hash_by_number(alt_num) == nil
    assert :ets.lookup(Chain, alt_num) == []

    # Suspend Writer so put_block_number stays queued in Writer ETS (SQLite still has NULL).
    :sys.suspend(Model.ChainSql.Writer)
    Model.ChainSql.put_block_number(alt_hash)
    assert Model.ChainSql.Writer.peek_number(alt_num) == alt_hash
    assert Chain.blockhash(alt_num) == alt_hash

    resume_writer()
    Model.ChainSql.Writer.wait_for_done()
    assert Model.ChainSql.Writer.peek_number(alt_num) == nil
    assert Model.ChainSql.block_hash_by_number(alt_num) == alt_hash
  end

  test "Writer.init/1 clears orphaned {:num, _} entries on crash recovery" do
    Model.ChainSql.Writer.wait_for_done()
    old_pid = Process.whereis(Model.ChainSql.Writer)
    assert is_pid(old_pid)

    orphan_hash = :crypto.strong_rand_bytes(32)
    Model.Ets.put(Model.ChainSql.Writer, {:num, 999_999}, orphan_hash)
    assert Model.ChainSql.Writer.peek_number(999_999) == orphan_hash

    ref = Process.monitor(old_pid)
    Process.exit(old_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old_pid, :killed}, 5_000

    # Wait for supervisor restart.
    wait_for_writer_restart(old_pid, 50)
    assert Model.ChainSql.Writer.peek_number(999_999) == nil
    assert Model.ChainSql.Writer.wait_for_done() == :ok
  end

  defp wait_for_writer_restart(_old_pid, 0), do: flunk("Writer did not restart")

  defp wait_for_writer_restart(old_pid, retries) do
    case Process.whereis(Model.ChainSql.Writer) do
      pid when is_pid(pid) and pid != old_pid ->
        :ok

      _ ->
        Process.sleep(20)
        wait_for_writer_restart(old_pid, retries - 1)
    end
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

    alt = mine_alt(peak_block, 1)
    Chain.ets_add_alt(alt)
    assert :ets.info(Chain.Alt, :size) == 1
    assert Chain.block_by_hash?(Block.hash(alt)) == true
  end

  test "SQLite alt-block fallback returns true when number IS NULL" do
    peak_block = Chain.with_peak(fn b -> b end)
    alt = mine_alt(peak_block, 2)
    alt_hash = Block.hash(alt)

    Model.ChainSql.put_new_block(alt)
    Model.ChainSql.Writer.wait_for_done()
    :ets.delete(Chain.Alt, alt_hash)
    :ets.delete(Chain, alt_hash)

    assert Model.ChainSql.block_number_by_hash(alt_hash) == true
    assert Chain.block_by_hash?(alt_hash) == true
  end

  test "real Chain.add_block/3 reorgs (longer, shorter, jumped) update hot ETS window accurately" do
    prev_size = :persistent_term.get({Chain, :cache_size})
    :persistent_term.put({Chain, :cache_size}, 3)

    on_exit(fn ->
      :persistent_term.put({Chain, :cache_size}, prev_size)
    end)

    Model.ChainSql.Writer.wait_for_done()
    for _ <- 1..3, do: Chain.Worker.work()
    Model.ChainSql.Writer.wait_for_done()

    peak_num = Chain.peak()
    fork_parent_num = peak_num - 2
    fork_parent_hash = Chain.blockhash(fork_parent_num)
    fork_parent = BlockProcess.with_block(fork_parent_hash, fn b -> b end)
    old_peak_hash = Chain.peak_hash()
    old_mid_hash = Chain.blockhash(peak_num - 1)
    base_td = Chain.BlockCache.total_difficulty(old_peak_hash)

    # 1) Shorter winning fork: branches at peak_num - 2, ends at peak_num - 1 with higher TD.
    # Chain.add_block computes total_difficulty as Block.difficulty + BlockCache.total_difficulty(parent),
    # while old_peak_hash stays cached at base_td. Temporarily raise fork_parent's cached TD.
    [{^fork_parent_hash, orig_parent_cache}] = :ets.lookup(Chain.BlockCache, fork_parent_hash)

    :ets.insert(
      Chain.BlockCache,
      {fork_parent_hash, %{orig_parent_cache | total_difficulty: base_td + 1_000_000}}
    )

    short_b = insert_block_for_reorg(mine_alt(fork_parent, 3), base_td + 1_000_001)
    short_hash = Block.hash(short_b)
    short_num = Block.number(short_b)
    Model.ChainSql.Writer.wait_for_done()
    assert short_num == peak_num - 1
    assert :added = Chain.add_block(short_hash, fork_parent_hash, false)
    :ets.insert(Chain.BlockCache, {fork_parent_hash, orig_parent_cache})

    assert Chain.peak() == short_num
    assert Chain.peak_hash() == short_hash
    # Stale higher height from the replaced fork is removed from ETS.
    assert :ets.lookup(Chain, peak_num) == []
    assert :ets.lookup(Chain, old_peak_hash) == []
    assert :ets.lookup(Chain, old_mid_hash) == []
    assert :ets.lookup(Chain, short_num) == [{short_num, short_hash}]
    assert :ets.lookup(Chain, fork_parent_num) == [{fork_parent_num, fork_parent_hash}]

    # 2) Longer shallow fork: extends short_b by 2 blocks (higher TD naturally).
    l1 = insert_block_for_reorg(mine_alt(short_b, 4), base_td + 1_000_002)
    l2 = insert_block_for_reorg(mine_alt(l1, 5), base_td + 1_000_003)
    Model.ChainSql.Writer.wait_for_done()
    assert :added = Chain.add_block(Block.hash(l2), Block.hash(l1), false)
    assert Chain.peak() == Block.number(l2)
    assert Chain.blockhash(Block.number(l1)) == Block.hash(l1)
    assert Chain.blockhash(Block.number(l2)) == Block.hash(l2)
    assert :ets.info(Chain, :size) <= 8
    assert :ets.lookup(Chain, fork_parent_num) == []
    assert :ets.lookup(Chain, fork_parent_num - 1) == []

    # 3) Jumped fork > cache_size: branches at fork_parent with 6 blocks (disjoint window).
    j1 = insert_block_for_reorg(mine_alt(fork_parent, 10), base_td + 5_000_001)
    j2 = insert_block_for_reorg(mine_alt(j1, 11), base_td + 5_000_002)
    j3 = insert_block_for_reorg(mine_alt(j2, 12), base_td + 5_000_003)
    j4 = insert_block_for_reorg(mine_alt(j3, 13), base_td + 5_000_004)
    j5 = insert_block_for_reorg(mine_alt(j4, 14), base_td + 5_000_005)
    j6 = insert_block_for_reorg(mine_alt(j5, 15), base_td + 5_000_006)
    Model.ChainSql.Writer.wait_for_done()

    assert :added = Chain.add_block(Block.hash(j6), Block.hash(j5), false)
    assert Chain.peak() == Block.number(j6)
    assert Chain.peak_hash() == Block.hash(j6)
    assert :ets.info(Chain, :size) <= 6
    assert :ets.lookup(Chain, Block.number(j6)) == [{Block.number(j6), Block.hash(j6)}]
    assert :ets.lookup(Chain, Block.number(j5)) == [{Block.number(j5), Block.hash(j5)}]
    assert :ets.lookup(Chain, Block.number(j4)) == [{Block.number(j4), Block.hash(j4)}]
    assert :ets.lookup(Chain, fork_parent_num) == []
    assert :ets.lookup(Chain, Block.number(l2)) == []
  end

  test "ets_prefetch/0 bounds ETS size to cache_size while SQLite fallback stays intact" do
    prev_size = :persistent_term.get({Chain, :cache_size})
    :persistent_term.put({Chain, :cache_size}, 3)

    on_exit(fn ->
      :persistent_term.put({Chain, :cache_size}, prev_size)
    end)

    Model.ChainSql.Writer.wait_for_done()
    peak = Chain.peak()
    assert peak >= 4
    fake_hash = :crypto.strong_rand_bytes(32)
    :ets.insert(Chain, [{9_999, fake_hash}, {fake_hash, 9_999}])

    Chain.set_state(Chain.state())
    assert not :ets.member(Chain, 9_999)
    assert :ets.info(Chain, :size) <= 8
    assert :ets.lookup(Chain, 0) == []
    assert Chain.blockhash(0) == Chain.genesis_hash()
    assert Chain.blockhash(peak) == Chain.peak_hash()
  end
end
