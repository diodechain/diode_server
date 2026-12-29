# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule SyncImportPipelineTest do
  use ExUnit.Case, async: false

  alias Chain.Block
  alias Model.{ChainSql, Sql}

  setup_all do
    TestHelper.reset()
    :ok
  end

  defp build_stake_block(
         %Block{} = base_block,
         state,
         number,
         miner_addr,
         pending,
         pending_block,
         total
       ) do
    slot = Contract.Registry.hash_slot_binary(5, miner_addr) |> :binary.decode_unsigned()

    updated_state =
      state
      |> Chain.State.clone()
      |> Chain.State.storage_put_map(%{
        Diode.registry_address() => %{
          Hash.to_bytes32(slot) => Hash.to_bytes32(pending),
          Hash.to_bytes32(slot + 1) => Hash.to_bytes32(pending_block),
          Hash.to_bytes32(slot + 2) => Hash.to_bytes32(total)
        }
      })

    %Block{
      base_block
      | header: %{
          base_block.header
          | number: number,
            state_hash: updated_state,
            block_hash: nil
        }
    }
  end

  defp signed_transfer_tx(from_wallet, to_addr, nonce, value) do
    %Chain.Transaction{
      nonce: nonce,
      gasPrice: 0,
      gasLimit: 21_000,
      to: to_addr,
      value: value,
      data: <<>>,
      chain_id: ChainDefinition.chain_id(Chain.peak() + 1)
    }
    |> Chain.Transaction.sign(Wallet.privkey!(from_wallet))
  end

  defp drain_rpc_blocks(acc \\ []) do
    receive do
      {:rpc, :block, hash} -> drain_rpc_blocks([hash | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end

  test "miner_staked_value matches EVM MinerValue(0, ...) for staked, unstaked, missing, and pending" do
    Chain.Worker.work()
    blk = Chain.with_peak(& &1)
    miner = Block.miner(blk)
    parent = Block.parent_hash(blk)

    expected = Contract.Registry.miner_value(0, miner, parent)
    assert Contract.Registry.miner_staked_value(miner, parent) == expected
    assert Contract.Registry.miner_staked_value(Wallet.address!(miner), parent) == expected

    # Unstaked account
    other = Wallet.new() |> Wallet.address!()
    assert Contract.Registry.miner_staked_value(other, parent) == 0

    assert Contract.Registry.miner_staked_value(other, parent) ==
             Contract.Registry.miner_value(0, other, parent)

    # Missing parent returns 0 cleanly
    assert Contract.Registry.miner_staked_value(miner, :crypto.hash(:sha256, "missing")) == 0

    # Pending block (unhashed %Chain.Block{} with in-memory %Chain.State{})
    assert Contract.Registry.miner_staked_value(miner, "pending") ==
             Contract.Registry.miner_value(0, miner, "pending")

    assert EtsLru.get(BlockProcess.State, nil) == nil
  end

  test "miner_staked_value matches EVM across devnet (3) and mainnet/stagenet Galileo (175,200) finality boundaries" do
    base_block = Chain.with_peak(& &1)
    base_state = Block.state(base_block)
    miner = Wallet.new() |> Wallet.address!()
    pending = Shell.ether(50_000)
    total = Shell.ether(1_000)
    orig_def = :persistent_term.get(:chain_definition)

    try do
      # Devnet (test_code, finality = 3)
      :persistent_term.put(:chain_definition, ChainDefinition.Devnet)

      for {blk_num, expected} <- [{102, total}, {103, pending + total}] do
        blk = build_stake_block(base_block, base_state, blk_num, miner, pending, 100, total)
        assert Contract.Registry.miner_value(0, miner, blk) == expected
        assert Contract.Registry.miner_staked_value(miner, blk) == expected
      end

      # Mainnet & Stagenet (Galileo registry bytecode, finality = 175_200)
      galileo_state = ChainDefinition.Galileo.apply(Chain.State.clone(base_state))
      pending_block = 8_800_000

      for chain_def <- [ChainDefinition.Mainnet, ChainDefinition.Stagenet] do
        :persistent_term.put(:chain_definition, chain_def)

        for {blk_num, expected} <- [
              {pending_block + 3, total},
              {pending_block + 175_199, total},
              {pending_block + 175_200, pending + total}
            ] do
          blk =
            build_stake_block(
              base_block,
              galileo_state,
              blk_num,
              miner,
              pending,
              pending_block,
              total
            )

          assert Contract.Registry.miner_value(0, miner, blk) == expected
          assert Contract.Registry.miner_staked_value(miner, blk) == expected
        end
      end
    after
      :persistent_term.put(:chain_definition, orig_def)
    end
  end

  defp wait_for_peak(target_peak, timeout_ms \\ 5_000) do
    if Chain.peak() >= target_peak do
      :ok
    else
      if timeout_ms <= 0 do
        flunk("timed out waiting for peak #{target_peak}, current #{Chain.peak()}")
      else
        Process.sleep(10)
        wait_for_peak(target_peak, timeout_ms - 10)
      end
    end
  end

  defp mine_with_tx(tx) do
    prev = Chain.peak()
    Chain.Pool.add_transaction(tx)
    wait_for_peak(prev + 1)
    Chain.with_peak(& &1)
  end

  test "import_blocks removes pool txs for earlier blocks, updates worker on partial failure, and ignores trailing non-canonical blocks" do
    TestHelper.reset()
    Chain.Pool.flush()
    orig_mode = Chain.Worker.mode()
    PubSub.subscribe(:rpc)
    drain_rpc_blocks()

    try do
      base = Chain.with_peak(& &1)
      base_wire = Block.export(base)
      sender = Enum.find(Diode.wallets(), fn w -> not Wallet.equal?(w, Diode.miner()) end)
      recipient = Wallet.new() |> Wallet.address!()

      # Build canonical [B1 (with tx1), B2 (empty)] on top of base (#1)
      tx1 = signed_transfer_tx(sender, recipient, 0, Shell.ether(1))
      tx1_hash = Chain.Transaction.hash(tx1)
      b1 = mine_with_tx(tx1)
      b1_hash = Block.hash(b1)
      assert Enum.any?(Block.transactions(b1), &(Chain.Transaction.hash(&1) == tx1_hash))

      Chain.Worker.work()
      %Block{} = b2 = Chain.with_peak(& &1)
      b2_hash = Block.hash(b2)
      b1_wire = Block.export(b1)
      b2_wire = Block.export(b2)

      # Build a competing alt block B1_alt off base (#1) containing tx_alt
      tx_alt = signed_transfer_tx(sender, recipient, 0, Shell.ether(2))
      tx_alt_hash = Chain.Transaction.hash(tx_alt)

      Chain.Pool.flush()
      Chain.reset_state()
      Supervisor.restart_child(Diode.Supervisor, Chain.Worker)
      ChainSql.Writer.wait_for_done()
      assert Chain.import_blocks([base_wire], false) == Block.hash(base)
      ChainSql.Writer.wait_for_done()
      b1_alt = mine_with_tx(tx_alt)
      b1_alt_hash = Block.hash(b1_alt)
      b1_alt_wire = Block.export(b1_alt)
      assert Enum.any?(Block.transactions(b1_alt), &(Chain.Transaction.hash(&1) == tx_alt_hash))
      assert b1_alt_hash != b1_hash

      # Build B3 extending B2 for Case C2b
      Chain.Pool.flush()
      Chain.reset_state()
      Supervisor.restart_child(Diode.Supervisor, Chain.Worker)
      ChainSql.Writer.wait_for_done()
      assert Chain.import_blocks([base_wire, b1_wire, b2_wire], false) == b2_hash
      ChainSql.Writer.wait_for_done()
      Chain.Worker.work()
      b3 = Chain.with_peak(& &1)
      b3_hash = Block.hash(b3)
      b3_wire = Block.export(b3)

      # Disable auto-mining while testing import_blocks side effects with Pool populated
      # Case A: [base, B1, B2] removes tx1 from B1 and publishes only B2
      Chain.Pool.flush()
      Chain.reset_state()
      Supervisor.restart_child(Diode.Supervisor, Chain.Worker)
      Chain.Worker.set_mode(:disabled)
      ChainSql.Writer.wait_for_done()
      Chain.Pool.add_transaction(tx1)
      drain_rpc_blocks()

      assert Chain.import_blocks([base_wire, b1_wire, b2_wire], false) == b2_hash
      ChainSql.Writer.wait_for_done()
      pool_hashes = Chain.Pool.transactions() |> Enum.map(&Chain.Transaction.hash/1)
      refute tx1_hash in pool_hashes
      assert drain_rpc_blocks() == [b2_hash]

      # Case C1: trailing :stored alt block does not emit newHeads or drop its tx from Pool
      Chain.Pool.flush()
      Chain.Pool.add_transaction(tx_alt)
      drain_rpc_blocks()

      assert Chain.import_blocks([b1_alt_wire], false) == b1_alt_hash
      ChainSql.Writer.wait_for_done()
      assert Chain.peak_hash() == b2_hash
      pool_hashes = Chain.Pool.transactions() |> Enum.map(&Chain.Transaction.hash/1)
      assert tx_alt_hash in pool_hashes
      assert drain_rpc_blocks() == []

      # Case C2a: single already-known alt block is dropped cleanly with no newHeads or pool drop
      assert Chain.import_blocks([b1_alt_wire], false) == :ok
      pool_hashes = Chain.Pool.transactions() |> Enum.map(&Chain.Transaction.hash/1)
      assert tx_alt_hash in pool_hashes
      assert drain_rpc_blocks() == []

      # Case C2b: trailing already-known alt block after a new canonical block hits block_by_hash?
      # branch inside do_import_blocks_reduce/3 and emits only the new canonical block.
      Chain.Pool.flush()
      Chain.reset_state()
      Supervisor.restart_child(Diode.Supervisor, Chain.Worker)
      Chain.Worker.set_mode(:disabled)
      ChainSql.Writer.wait_for_done()
      assert Chain.import_blocks([base_wire, b1_wire, b2_wire, b1_alt_wire], false) == b1_alt_hash
      ChainSql.Writer.wait_for_done()
      Chain.Pool.flush()
      Chain.Pool.add_transaction(tx_alt)
      drain_rpc_blocks()

      assert Chain.import_blocks([b3_wire, b1_alt_wire], false) == b1_alt_hash
      ChainSql.Writer.wait_for_done()
      assert Chain.peak_hash() == b3_hash
      pool_hashes = Chain.Pool.transactions() |> Enum.map(&Chain.Transaction.hash/1)
      assert tx_alt_hash in pool_hashes
      assert drain_rpc_blocks() == [b3_hash]

      # Case B: partial import failure ([base, B1, corrupted B2]) updates Worker parent, emits B1, drops tx1
      %Block{} = b2_wire_struct = Block.export(b2)

      bad_b2_wire = %{
        b2_wire_struct
        | header: %{b2_wire_struct.header | state_hash: :crypto.hash(:sha256, "corrupt")}
      }

      Chain.Pool.flush()
      Chain.reset_state()
      Supervisor.restart_child(Diode.Supervisor, Chain.Worker)
      Chain.Worker.set_mode(:disabled)
      ChainSql.Writer.wait_for_done()
      assert :sys.get_state(Chain.Worker).parent_hash != b1_hash

      Chain.Pool.add_transaction(tx1)
      drain_rpc_blocks()

      ret = Chain.import_blocks([base_wire, b1_wire, bad_b2_wire], false)
      ChainSql.Writer.wait_for_done()
      refute is_binary(ret)
      assert Chain.peak_hash() == b1_hash

      pool_hashes = Chain.Pool.transactions() |> Enum.map(&Chain.Transaction.hash/1)
      refute tx1_hash in pool_hashes
      assert drain_rpc_blocks() == [b1_hash]

      # Wait briefly for GenServer.cast(Chain.Worker, :update)
      Process.sleep(50)
      assert :sys.get_state(Chain.Worker).parent_hash == b1_hash
    after
      Chain.Worker.set_mode(orig_mode)
    end
  end

  test "import_blocks persists full chain and normative numbers via batched Writer" do
    TestHelper.reset()
    Chain.Pool.flush()

    for _ <- 1..29, do: Chain.Worker.work()
    expected_peak = Chain.peak()
    expected_hash = Chain.peak_hash()
    assert expected_peak == 30

    blocks_asc =
      Chain.blocks(expected_hash)
      |> Enum.map(&Block.export/1)
      |> Enum.filter(&(Block.number(&1) >= 1))
      |> Enum.reverse()

    assert length(blocks_asc) == 30

    Chain.reset_state()
    Supervisor.restart_child(Diode.Supervisor, Chain.Worker)
    ChainSql.Writer.wait_for_done()
    assert Chain.peak() == 0

    ret = Chain.import_blocks(blocks_asc, true)
    ChainSql.Writer.wait_for_done()

    assert ret == expected_hash
    assert Chain.peak() == expected_peak
    assert Chain.peak_hash() == expected_hash

    [[count: normative_count]] =
      Sql.query!(ChainSql, "SELECT COUNT(*) AS count FROM blocks WHERE number >= 1", [])

    assert normative_count == 30
  end

  test "async Writer >500 path batches >64 non-jumpblocks with pre-encoded data/state and concurrent Db.Default writes" do
    TestHelper.reset()
    Chain.Pool.flush()
    ChainSql.Writer.wait_for_done()
    %Block{} = base = Chain.with_peak(& &1)
    base_state = Block.state(base)
    genesis_blk = BlockProcess.with_block(0, & &1)

    # Seed a jumpblock anchor at #501 so blocks 502..576 all have is_jumpblock == false
    # and take the async {:task, hash, task} path in Model.ChainSql.Writer.submit_new_block/1.
    anchor_hash = :crypto.hash(:sha256, "anchor-501")

    anchor = %{
      base
      | header: %{
          base.header
          | number: 501,
            previous_block: Block.hash(base),
            block_hash: anchor_hash,
            state_hash: Chain.State.clone(base_state)
        }
    }

    try do
      assert ChainSql.is_jumpblock(anchor)
      ChainSql.put_block(anchor)
      :ets.insert(Chain, {501, anchor_hash})
      :ets.insert(Chain, {anchor_hash, 501})
      BlockProcess.cache_block(anchor)

      # Build 75 distinct non-jumpblocks (502..576) exceeding @write_batch_size (64)
      blocks =
        Enum.map(502..576, fn num ->
          h = :crypto.hash(:sha256, "async-writer-block-#{num}")

          parent =
            if num == 502,
              do: anchor_hash,
              else: :crypto.hash(:sha256, "async-writer-block-#{num - 1}")

          blk = %{
            base
            | header: %{
                base.header
                | number: num,
                  previous_block: parent,
                  block_hash: h,
                  state_hash: Chain.State.clone(base_state)
              }
          }

          refute ChainSql.is_jumpblock(blk)
          blk
        end)

      concurrent_task =
        Task.async(fn ->
          for _ <- 1..25 do
            ChainSql.set_final(genesis_blk)
            Process.sleep(1)
          end

          :ok
        end)

      Enum.each(blocks, fn blk ->
        assert ChainSql.put_new_block(blk)
        ChainSql.put_block_number(blk)
      end)

      assert Task.await(concurrent_task, 30_000) == :ok
      ChainSql.Writer.wait_for_done()

      [[count: persisted_count]] =
        Sql.query!(
          ChainSql,
          "SELECT COUNT(*) AS count FROM blocks WHERE number >= 502 AND number <= 576",
          []
        )

      assert persisted_count == 75

      # Verify both data and delta state round-trip cleanly for the last block (#576)
      last_blk = List.last(blocks)
      last_hash = Block.hash(last_blk)
      loaded = ChainSql.block_by_hash(last_hash)
      assert Block.number(loaded) == 576
      assert Block.hash(loaded) == last_hash
      assert %Chain.State{} = ChainSql.state(last_hash)
    after
      TestHelper.reset()
    end
  end

  test "R2-F1: jumpblock queued behind >=64 items flushes promptly without deadlocking descendants" do
    TestHelper.reset()
    Chain.Pool.flush()
    ChainSql.Writer.wait_for_done()
    %Block{} = base = Chain.with_peak(& &1)
    base_state = Block.state(base)
    base_hash = Block.hash(base)

    # Seed 70 queued non-jump entries ahead of jumpblock #501 by pausing Writer via :sys.suspend
    # so #501 is placed behind >=64 queued items, then resume Writer and submit #502..#532
    # (31 descendants, exceeding the 20-entry BlockProcess.State FIFO).
    anchor_hash = :crypto.hash(:sha256, "r2f1-anchor-501")

    anchor = %{
      base
      | header: %{
          base.header
          | number: 501,
            previous_block: base_hash,
            block_hash: anchor_hash,
            state_hash: Chain.State.clone(base_state)
        }
    }

    filler_blocks =
      Enum.map(1..70, fn i ->
        h = :crypto.hash(:sha256, "r2f1-filler-#{i}")

        %{
          base
          | header: %{
              base.header
              | number: 501,
                previous_block: base_hash,
                block_hash: h,
                state_hash: Chain.State.clone(base_state)
            }
        }
      end)

    descendants =
      Enum.map(502..532, fn num ->
        h = :crypto.hash(:sha256, "r2f1-desc-#{num}")

        parent =
          if num == 502,
            do: anchor_hash,
            else: :crypto.hash(:sha256, "r2f1-desc-#{num - 1}")

        %{
          base
          | header: %{
              base.header
              | number: num,
                previous_block: parent,
                block_hash: h,
                state_hash: Chain.State.clone(base_state)
            }
        }
      end)

    try do
      :ets.insert(Chain, {501, anchor_hash})
      :ets.insert(Chain, {anchor_hash, 501})
      BlockProcess.cache_block(anchor)

      # Queue 70 filler blocks directly in Writer while suspended, so anchor #501 lands behind >=64 items
      :sys.suspend(ChainSql.Writer)

      try do
        Enum.each(filler_blocks, fn blk ->
          Model.Ets.put(ChainSql.Writer, Block.hash(blk), blk)
          ChainSql.Writer.cast({:submit, {:hash, Block.hash(blk)}})
        end)
      after
        :sys.resume(ChainSql.Writer)
      end

      # submit_new_block on jumpblock #501 must flush everything through #501 before returning
      task =
        Task.async(fn ->
          assert ChainSql.put_new_block(anchor)
          assert Model.Ets.lookup(ChainSql.Writer, anchor_hash) == nil
          ChainSql.put_block_number(anchor)

          Enum.each(descendants, fn blk ->
            assert ChainSql.put_new_block(blk)
            ChainSql.put_block_number(blk)
          end)

          ChainSql.Writer.wait_for_done()
          :ok
        end)

      assert Task.await(task, 15_000) == :ok

      [[count: desc_count]] =
        Sql.query!(
          ChainSql,
          "SELECT COUNT(*) AS count FROM blocks WHERE number >= 502 AND number <= 532",
          []
        )

      assert desc_count == 31

      # Verify prepare_state/2 also works cleanly when prev_block is still in Writer ETS ({:hash, ...} path)
      pending_anchor_hash = :crypto.hash(:sha256, "r2f1-ets-anchor-501")

      pending_anchor = %{
        anchor
        | header: %{anchor.header | block_hash: pending_anchor_hash}
      }

      :ets.insert(Chain, {501, pending_anchor_hash})
      :ets.insert(Chain, {pending_anchor_hash, 501})
      Model.Ets.put(ChainSql.Writer, pending_anchor_hash, pending_anchor)

      desc_from_ets = %{
        hd(descendants)
        | header: %{hd(descendants).header | previous_block: pending_anchor_hash}
      }

      assert is_binary(ChainSql.prepare_state(desc_from_ets))
      Model.Ets.remove(ChainSql.Writer, pending_anchor_hash)
    after
      TestHelper.reset()
    end
  end

  test "R2-F3: do_put_new_block_in_tx returns false on constraint error and raises on non-constraint error" do
    TestHelper.reset()
    Chain.Pool.flush()
    ChainSql.Writer.wait_for_done()
    %Block{} = base = Chain.with_peak(& &1)
    encoded_state = ChainSql.prepare_state(base)
    encoded_data = ChainSql.prepare_data(base)

    # Duplicate hash (UNIQUE constraint) returns false
    refute ChainSql.do_put_new_block_in_tx(Db.Default, base, encoded_state, encoded_data)

    # Non-constraint SQLite error (read-only/missing table in fresh in-memory DB) raises
    {:ok, empty_db} = Sqlitex.Server.start_link(~c":memory:")

    try do
      assert_raise RuntimeError, ~r/do_put_new_block_in_tx failed/, fn ->
        ChainSql.do_put_new_block_in_tx(empty_db, base, encoded_state, encoded_data)
      end
    after
      GenServer.stop(empty_db)
    end
  end

  test "import_blocks promotes an existing alt block (number IS NULL) instead of skipping it" do
    TestHelper.reset()
    Chain.Pool.flush()
    ChainSql.Writer.wait_for_done()

    try do
      base = Chain.with_peak(& &1)
      base_hash = Block.hash(base)
      base_num = Block.number(base)

      Chain.Worker.work()
      wait_for_peak(base_num + 1)
      %Block{} = alt_block = Chain.with_peak(& &1)
      alt_full = %{alt_block | header: %{alt_block.header | state_hash: Block.state(alt_block)}}
      alt_wire = Block.export(alt_block)
      alt_hash = Block.hash(alt_block)
      alt_num = Block.number(alt_block)

      Chain.Worker.work()
      wait_for_peak(base_num + 2)
      %Block{} = child_block = Chain.with_peak(& &1)
      child_wire = Block.export(child_block)
      child_hash = Block.hash(child_block)

      encoded_state = ChainSql.prepare_state(alt_full)
      encoded_data = ChainSql.prepare_data(alt_full)

      # Rewind back to base (keeping exact genesis) and persist alt_block with number IS NULL
      ChainSql.Writer.wait_for_done()

      Sql.query!(Db.Default, "DELETE FROM transactions WHERE blhash IN (?1, ?2)",
        bind: [alt_hash, child_hash]
      )

      Sql.query!(Db.Default, "DELETE FROM blocks WHERE number > ?1", bind: [base_num])
      :ets.delete(Chain, alt_hash)
      :ets.delete(Chain, alt_num)
      :ets.delete(Chain, child_hash)
      :ets.delete(Chain, alt_num + 1)
      :sys.replace_state(Chain, fn st -> %{st | peak_hash: base_hash, peak_num: base_num} end)
      assert Chain.peak() == base_num

      assert ChainSql.do_put_new_block_in_tx(Db.Default, alt_full, encoded_state, encoded_data)
      Chain.ets_add_alt(alt_full)
      assert Chain.block_by_hash?(alt_hash) == true
      assert ChainSql.block_number_by_hash(alt_hash) == true
      assert Chain.blockhash(alt_num) == nil

      # Importing [alt_wire, child_wire] must promote alt_block to normative instead of skipping it
      assert is_binary(Chain.import_blocks([alt_wire, child_wire], false))
      ChainSql.Writer.wait_for_done()

      assert Chain.peak() == alt_num + 1
      assert Chain.blockhash(alt_num) == alt_hash
      assert ChainSql.block_number_by_hash(alt_hash) == alt_num
      assert ChainSql.block_number_by_hash(child_hash) == alt_num + 1
    after
      TestHelper.reset()
    end
  end
end
