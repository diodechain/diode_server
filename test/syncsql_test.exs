# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule SyncSqlTest do
  use ExUnit.Case, async: false

  alias Chain.{Block, Header}
  alias Model.{Sql, SyncSql}

  defp make_block(num, hash, parent_hash, sig \\ <<1, 2, 3, 4>>) do
    %Block{
      coinbase: nil,
      header: %Header{
        number: num,
        block_hash: hash,
        previous_block: parent_hash,
        miner_signature: sig
      }
    }
  end

  defp make_chain(count, start_num) do
    genesis = :crypto.hash(:sha256, "syncsql_genesis_#{start_num}")

    {desc, _} =
      Enum.reduce(start_num..(start_num + count - 1), {[], genesis}, fn num, {acc, prev} ->
        hash = :crypto.hash(:sha256, "syncsql_#{start_num}_#{num}")
        {[make_block(num, hash, prev) | acc], hash}
      end)

    {Enum.reverse(desc), desc}
  end

  setup do
    SyncSql.clean_before(999_999_999)
    :ok
  end

  test "creates parent_hash and number indexes on sync blocks table" do
    rows = Sql.query!(SyncSql, "PRAGMA index_list('blocks')", [])
    names = Enum.map(rows, fn row -> row[:name] end)

    assert "idx_blocks_parent_hash" in names
    assert "idx_blocks_number" in names
  end

  test "duplicate block inserts do not crash SyncSql or its worker" do
    {asc, _desc} = make_chain(3, 10)
    [b1, b2, b3] = asc

    assert SyncSql.search_parent(b3) == b3
    assert SyncSql.search_parent(b2) == b2
    assert SyncSql.search_parent(b1) == b1

    # Flush into SQLite, then re-insert duplicate rows directly through search_parent/resolve
    assert length(SyncSql.resolve(%{oldest: b1, peak: b3}) |> Enum.to_list()) == 3
    assert Process.alive?(Process.whereis(SyncSql))

    # Insert duplicate hash via raw worker flush path (different order)
    Sql.query!(
      SyncSql,
      "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES(?1, ?2, ?3, ?4)",
      bind: [Block.hash(b1), Block.parent_hash(b1), Block.number(b1), BertInt.encode_zstd!(b1, 1)]
    )

    assert SyncSql.search_parent(b1) |> Block.hash() == Block.hash(b1)
    assert Process.alive?(Process.whereis(SyncSql))
  end

  test "search_parent chains blocks in descending order and resolve fetches across batches" do
    {asc, desc} = make_chain(450, 100)

    Enum.each(desc, fn block ->
      SyncSql.search_parent(block)
    end)

    oldest = hd(asc)
    peak = List.last(asc)

    resolved = SyncSql.resolve(%{oldest: oldest, peak: peak}) |> Enum.to_list()
    assert length(resolved) == 450
    assert Enum.map(resolved, &Block.number/1) == Enum.map(asc, &Block.number/1)
    assert Enum.map(resolved, &Block.hash/1) == Enum.map(asc, &Block.hash/1)
  end

  test "search_parent bridges across flushed SQLite rows" do
    {asc, desc} = make_chain(10, 500)
    {high_desc, low_desc} = Enum.split(desc, 5)

    # Insert top 5 and force flush to SQLite
    Enum.each(high_desc, &SyncSql.search_parent/1)
    top_oldest = List.last(high_desc)

    assert length(SyncSql.resolve(%{oldest: top_oldest, peak: hd(high_desc)}) |> Enum.to_list()) ==
             5

    # Now insert lower 5; search_parent should still resolve full chain
    Enum.each(low_desc, &SyncSql.search_parent/1)
    resolved = SyncSql.resolve(%{oldest: hd(asc), peak: List.last(asc)}) |> Enum.to_list()
    assert Enum.map(resolved, &Block.number/1) == Enum.to_list(500..509)
  end

  test "purge_blocks_without_miner_signature removes invalid rows in bounded batches" do
    # Seed > 500 rows directly to span multiple purge batches
    valid_blocks =
      for i <- 1..520 do
        hash = :crypto.hash(:sha256, "purge_valid_#{i}")
        prev = :crypto.hash(:sha256, "purge_valid_#{i - 1}")
        make_block(1000 + i, hash, prev, <<1, 2, 3, 4>>)
      end

    invalid_blocks =
      for i <- [1, 250, 515] do
        hash = :crypto.hash(:sha256, "purge_invalid_#{i}")
        prev = :crypto.hash(:sha256, "purge_invalid_#{i - 1}")
        make_block(2000 + i, hash, prev, nil)
      end

    Sql.with_transaction(SyncSql, fn db ->
      Enum.each(valid_blocks ++ invalid_blocks, fn block ->
        Sql.query!(
          db,
          "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES(?1, ?2, ?3, ?4)",
          bind: [
            Block.hash(block),
            Block.parent_hash(block),
            Block.number(block),
            BertInt.encode_zstd!(block, 1)
          ]
        )
      end)
    end)

    assert SyncSql.purge_blocks_without_miner_signature() == 3

    [[count: remaining]] = Sql.query!(SyncSql, "SELECT COUNT(*) AS count FROM blocks", [])
    assert remaining == 520
  end

  test "clean_before removes only blocks strictly below threshold" do
    {asc, desc} = make_chain(10, 300)
    Enum.each(desc, &SyncSql.search_parent/1)

    assert length(SyncSql.resolve(%{oldest: hd(asc), peak: List.last(asc)}) |> Enum.to_list()) ==
             10

    assert :ok = SyncSql.clean_before(305)
    remaining = Sql.query!(SyncSql, "SELECT number FROM blocks ORDER BY number ASC", [])
    assert Enum.map(remaining, fn [number: n] -> n end) == Enum.to_list(305..309)
  end

  test "free_space skips VACUUM when freelist ratio is low" do
    # Ensure table is compact first, then populate rows so freelist ratio < 50%
    _ = SyncSql.free_space()
    {asc, desc} = make_chain(20, 700)
    Enum.each(desc, &SyncSql.search_parent/1)

    assert length(SyncSql.resolve(%{oldest: hd(asc), peak: List.last(asc)}) |> Enum.to_list()) ==
             20

    assert :skipped = SyncSql.free_space()
  end

  test "free_space runs VACUUM when freelist ratio is high and DB is small" do
    {asc, desc} = make_chain(200, 800)
    Enum.each(desc, &SyncSql.search_parent/1)

    assert length(SyncSql.resolve(%{oldest: hd(asc), peak: List.last(asc)}) |> Enum.to_list()) ==
             200

    assert :ok = SyncSql.clean_before(999_999_999)

    assert [] = SyncSql.free_space()
  end

  test "startup init does not purge invalid rows synchronously" do
    bad = make_block(9001, :crypto.hash(:sha256, "startup_bad"), :crypto.hash(:sha256, "p"), nil)

    Sql.query!(
      SyncSql,
      "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES(?1, ?2, ?3, ?4)",
      bind: [
        Block.hash(bad),
        Block.parent_hash(bad),
        Block.number(bad),
        BertInt.encode_zstd!(bad, 1)
      ]
    )

    {:ok, _state} = SyncSql.init([])

    # Row stays untouched until explicit purge (no full-table startup scan/OOM)
    [[count: cnt]] =
      Sql.query!(SyncSql, "SELECT COUNT(*) AS count FROM blocks WHERE hash = ?1",
        bind: [Block.hash(bad)]
      )

    assert cnt == 1
    assert SyncSql.purge_blocks_without_miner_signature() == 1
  end
end
