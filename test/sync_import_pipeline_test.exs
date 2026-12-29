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

  test "miner_staked_value matches EVM MinerValue(0, ...) for staked and unstaked addresses" do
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
  end

  test "import_blocks persists full chain and normative numbers via batched Writer" do
    # Mine 30 blocks, export wire payloads, reset to genesis, and re-import
    TestHelper.reset()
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

    # Reset chain back to genesis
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
end
