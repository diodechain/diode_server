# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule SyncSqlTest do
  use ExUnit.Case, async: false

  alias Chain.{Block, Header}
  alias Model.{Sql, SyncSql}

  # Since #60 miner signatures must be cryptographically recoverable, so fixtures are
  # signed with a fixed test wallet. `nil` still produces an unsigned (invalid) block.
  defp signer() do
    case :persistent_term.get({__MODULE__, :signer}, nil) do
      nil ->
        w = Wallet.from_privkey(:crypto.hash(:sha256, "syncsql_test_signer"))
        :persistent_term.put({__MODULE__, :signer}, w)
        w

      w ->
        w
    end
  end

  defp make_block(num, hash, parent_hash, sig \\ :signed) do
    header = %Header{
      number: num,
      block_hash: hash,
      previous_block: parent_hash,
      miner_signature: nil
    }

    header =
      case sig do
        :signed -> Header.sign(header, signer())
        other -> %{header | miner_signature: other}
      end

    %Block{coinbase: nil, header: header}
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
        make_block(1000 + i, hash, prev)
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

  test "F1: search_parent does not create a self-loop cache entry at block number divisible by 1000" do
    b1000 =
      make_block(1000, :crypto.hash(:sha256, "loop_1000"), :crypto.hash(:sha256, "loop_999"))

    b1001 = make_block(1001, :crypto.hash(:sha256, "loop_1001"), Block.hash(b1000))

    # Insert and flush block 1000 (parent 999 missing)
    SyncSql.search_parent(b1000)
    assert length(SyncSql.resolve(%{oldest: b1000, peak: b1000}) |> Enum.to_list()) == 1

    # Query child 1001 whose parent is flushed block 1000 (depth 0 hit at number 1000)
    assert Block.hash(SyncSql.search_parent(b1001)) == Block.hash(b1000)

    # Re-querying block 1000 must return promptly instead of infinitely recursing
    task = Task.async(fn -> SyncSql.search_parent(b1000) end)
    assert {:ok, res} = Task.yield(task, 1_000) || (Task.shutdown(task, :brutal_kill) && :timeout)
    assert Block.hash(res) == Block.hash(b1000)
  end

  test "F3: resolve terminates without cycle amplification on forged parent_hash cycles" do
    ha = :crypto.hash(:sha256, "cycle_a")
    hb = :crypto.hash(:sha256, "cycle_b")
    a = make_block(1000, ha, hb)
    b = make_block(1000, hb, ha)

    Sql.with_transaction(SyncSql, fn db ->
      Enum.each([a, b], fn blk ->
        Sql.query!(
          db,
          "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES(?1, ?2, ?3, ?4)",
          bind: [
            Block.hash(blk),
            Block.parent_hash(blk),
            Block.number(blk),
            BertInt.encode_zstd!(blk, 1)
          ]
        )
      end)
    end)

    resolved = SyncSql.resolve(%{oldest: b, peak: a}) |> Enum.to_list()
    assert length(resolved) == 2
    assert Enum.sort(Enum.map(resolved, &Block.hash/1)) == Enum.sort([ha, hb])
  end

  test "F4: worker_flush handles duplicate hashes inside a single batch and against existing rows" do
    {asc, _desc} = make_chain(3, 4000)
    [b1, b2, _b3] = asc

    # Persist b1 first
    SyncSql.search_parent(b1)
    assert length(SyncSql.resolve(%{oldest: b1, peak: b1}) |> Enum.to_list()) == 1

    # Send duplicate b1 + duplicate b2 directly to the worker and flush
    %{worker: worker} = :sys.get_state(SyncSql)
    send(worker, {:insert_block, b1})
    send(worker, {:insert_block, b2})
    send(worker, {:insert_block, b2})
    send(worker, {:flush, self()})
    assert_receive :flush_done, 5_000

    assert Process.alive?(Process.whereis(SyncSql))
    [[count: cnt]] = Sql.query!(SyncSql, "SELECT COUNT(*) AS count FROM blocks", [])
    assert cnt == 2
  end

  test "F4: clean_before loops cleanly across multiple 10k-row batches" do
    Sql.with_transaction(SyncSql, fn db ->
      1..10_050
      |> Enum.chunk_every(500)
      |> Enum.each(fn chunk ->
        {placeholders, params} =
          chunk
          |> Enum.with_index()
          |> Enum.map_reduce([], fn {i, idx}, acc ->
            base = idx * 4
            h = :crypto.hash(:sha256, "cb_#{i}")
            p = :crypto.hash(:sha256, "cb_#{i - 1}")
            {"(?#{base + 1}, ?#{base + 2}, ?#{base + 3}, ?#{base + 4})", [<<>>, i, p, h | acc]}
          end)

        Sql.query!(
          db,
          "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES " <>
            Enum.join(placeholders, ","),
          bind: Enum.reverse(params)
        )
      end)
    end)

    assert :ok = SyncSql.clean_before(10_045)
    remaining = Sql.query!(SyncSql, "SELECT number FROM blocks ORDER BY number ASC", [])
    assert Enum.map(remaining, fn [number: n] -> n end) == Enum.to_list(10_045..10_050)
  end

  test "F4: search_parent cache hits at multiples of 1000 and evicts FIFO past 4096 entries" do
    state = :sys.get_state(SyncSql)
    assert map_size(state.cache) == 0

    b1000 = make_block(1000, :crypto.hash(:sha256, "c_1000"), :crypto.hash(:sha256, "c_999"))
    b1001 = make_block(1001, :crypto.hash(:sha256, "c_1001"), Block.hash(b1000))
    SyncSql.search_parent(b1000)
    SyncSql.search_parent(b1001)
    assert length(SyncSql.resolve(%{oldest: b1000, peak: b1001}) |> Enum.to_list()) == 2

    # Looking up b1001 in DB (depth=1 to b1000) caches H_1001 => B_1000
    assert Block.hash(SyncSql.search_parent(b1001)) == Block.hash(b1000)
    st_after = :sys.get_state(SyncSql)
    assert Map.has_key?(st_after.cache, Block.hash(b1001))

    # Exercise real put_cache/3 FIFO eviction past @max_cache_size (4096)
    base_num = 2_000_000

    base_parent =
      make_block(base_num, :crypto.hash(:sha256, "ev_base"), :crypto.hash(:sha256, "ev_root"))

    children =
      for i <- 1..4_097 do
        make_block(base_num + 1, :crypto.hash(:sha256, "ev_child_#{i}"), Block.hash(base_parent))
      end

    Sql.with_transaction(SyncSql, fn db ->
      [base_parent | children]
      |> Enum.chunk_every(500)
      |> Enum.each(fn chunk ->
        {placeholders, params} =
          chunk
          |> Enum.with_index()
          |> Enum.map_reduce([], fn {blk, idx}, acc ->
            base = idx * 4

            {"(?#{base + 1}, ?#{base + 2}, ?#{base + 3}, ?#{base + 4})",
             [
               BertInt.encode_zstd!(blk, 1),
               Block.number(blk),
               Block.parent_hash(blk),
               Block.hash(blk)
               | acc
             ]}
          end)

        Sql.query!(
          db,
          "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES " <>
            Enum.join(placeholders, ","),
          bind: Enum.reverse(params)
        )
      end)
    end)

    Enum.each(children, &SyncSql.search_parent/1)
    st_evict = :sys.get_state(SyncSql)
    assert map_size(st_evict.cache) == 4_096
    assert st_evict.cache_size == 4_096
    refute Map.has_key?(st_evict.cache, Block.hash(b1001))
    assert Map.has_key?(st_evict.cache, Block.hash(List.last(children)))

    # clean_before clears cache via cast
    assert :ok = SyncSql.clean_before(999_999_999)
    assert map_size(:sys.get_state(SyncSql).cache) == 0
  end

  test "F5: walk_db_ancestor bridges through queued block to flushed SQLite ancestor" do
    b1 = make_block(601, :crypto.hash(:sha256, "br_1"), :crypto.hash(:sha256, "br_0"))
    b2 = make_block(602, :crypto.hash(:sha256, "br_2"), Block.hash(b1))
    b3 = make_block(603, :crypto.hash(:sha256, "br_3"), Block.hash(b2))

    # Persist b1 and b3 directly in SQLite (with b2 missing from DB)
    Sql.with_transaction(SyncSql, fn db ->
      Enum.each([b1, b3], fn blk ->
        Sql.query!(
          db,
          "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES(?1, ?2, ?3, ?4)",
          bind: [
            Block.hash(blk),
            Block.parent_hash(blk),
            Block.number(blk),
            BertInt.encode_zstd!(blk, 1)
          ]
        )
      end)
    end)

    # Put bridging b2 only in state.queue
    :sys.replace_state(SyncSql, fn st -> %{st | queue: Map.put(st.queue, Block.hash(b2), b2)} end)

    assert Block.hash(SyncSql.search_parent(b3)) == Block.hash(b1)
    :sys.replace_state(SyncSql, fn st -> %{st | queue: Map.delete(st.queue, Block.hash(b2))} end)
  end

  test "F6: purge_blocks_without_miner_signature safely drops non-Block rows and clears cache" do
    bad_hash = :crypto.hash(:sha256, "non_block_row")

    Sql.query!(
      SyncSql,
      "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES(?1, ?2, ?3, ?4)",
      bind: [
        bad_hash,
        :crypto.hash(:sha256, "nbp"),
        7777,
        BertInt.encode_zstd!({:not_a_block}, 1)
      ]
    )

    assert SyncSql.purge_blocks_without_miner_signature() == 1
    assert Process.alive?(Process.whereis(SyncSql))
    assert map_size(:sys.get_state(SyncSql).cache) == 0
  end

  test "R2-F1: persisted parent_hash cycle A <-> B terminates promptly without wedging SyncSql" do
    ha = :crypto.hash(:sha256, "r2f1_a")
    hb = :crypto.hash(:sha256, "r2f1_b")
    ba = make_block(1000, ha, hb)
    bb = make_block(1001, hb, ha)

    SyncSql.search_parent(ba)
    %{worker: worker} = :sys.get_state(SyncSql)
    send(worker, {:flush, self()})
    assert_receive :flush_done, 5_000

    task = Task.async(fn -> SyncSql.search_parent(bb) end)
    assert {:ok, res} = Task.yield(task, 2_000)
    assert %Chain.Block{} = res
    assert Process.alive?(Process.whereis(SyncSql))
  end

  test "R2-F2: resolve query plan drives from parents_of to blocks PK lookup (CROSS JOIN)" do
    ha = :crypto.hash(:sha256, "qp_a")
    hb = :crypto.hash(:sha256, "qp_b")

    plan =
      Sql.query!(
        SyncSql,
        """
        EXPLAIN QUERY PLAN
        WITH RECURSIVE parents_of(n, num, depth) AS (
          VALUES(?1, ?4, 0)
          UNION ALL
          SELECT b.parent_hash, b.number, p.depth + 1
          FROM parents_of p
          CROSS JOIN blocks b ON b.hash = p.n
          WHERE b.parent_hash IS NOT NULL
            AND b.number >= ?2
            AND b.number < p.num
            AND p.depth < ?3
        )
        SELECT b.hash AS hash
        FROM parents_of p
        CROSS JOIN blocks b ON b.hash = p.n
        ORDER BY b.number ASC
        """,
        bind: [hb, 0, 100, 1002]
      )
      |> Enum.map_join("\n", fn row -> to_string(row[:detail]) end)

    assert plan =~ "SCAN p"
    assert plan =~ "SEARCH b USING INDEX sqlite_autoindex_blocks_1"
    refute plan =~ "SCAN b USING INDEX idx_blocks_number"
    assert is_binary(ha)
  end

  test "R2-F3: clean_before skips synchronous deletes while indexes_ready is false" do
    assert SyncSql.indexes_ready?() == true
    set_indexes_ready(false)

    try do
      assert SyncSql.indexes_ready?() == false
      assert :ok = SyncSql.clean_before(999_999)
    after
      set_indexes_ready(true)
    end
  end

  test "R3-F4: worker defers DB flushes while indexes build, then flushes on completion" do
    b = make_block(77_001, :crypto.hash(:sha256, "r3f4_b"), :crypto.hash(:sha256, "r3f4_p"))
    %{worker: worker} = :sys.get_state(SyncSql)
    set_indexes_ready(false)

    try do
      send(worker, {:insert_block, b})
      send(worker, {:flush, self()})
      refute_receive :flush_done, 600

      [[count: c]] =
        Sql.query!(SyncSql, "SELECT COUNT(*) AS count FROM blocks WHERE number = 77001", [])

      assert c == 0
    after
      set_indexes_ready(true)
    end

    assert_receive :flush_done, 5_000

    [[count: c]] =
      Sql.query!(SyncSql, "SELECT COUNT(*) AS count FROM blocks WHERE number = 77001", [])

    assert c == 1
  end

  test "R3-F1/F2: background builder uses a finite-timeout connection and completes" do
    set_indexes_ready(false)
    # Empty missing list: exercises the dedicated connection + PRAGMA order + completion
    send(SyncSql, {:build_async_indexes, []})
    wait_until(fn -> SyncSql.indexes_ready?() end)
    assert :persistent_term.get({SyncSql, :indexes_ready}) == true
  end

  test "R3-F3: any abnormal builder exit schedules a retry instead of staying unready forever" do
    set_indexes_ready(false)

    try do
      send(
        SyncSql,
        {:build_async_indexes, [{"bad_idx", "CREATE INDEX bad_idx ON no_such_table (x)"}]}
      )

      wait_until(fn ->
        st = :sys.get_state(SyncSql)
        st.index_builder == nil and is_reference(st.index_retry)
      end)

      st = :sys.get_state(SyncSql)
      assert st.indexes_ready == false
      assert is_integer(Process.read_timer(st.index_retry))
      Process.cancel_timer(st.index_retry)

      # Killing a running builder must also retry. The monitor must be owned by SyncSql, so
      # spawn the stand-in builder from inside the SyncSql process.
      :sys.replace_state(SyncSql, fn st ->
        {pid, ref} = spawn_monitor(fn -> receive do: (:never -> :ok) end)
        %{st | index_builder: {pid, ref, []}, index_retry: nil}
      end)

      {pid, _ref, _missing} = :sys.get_state(SyncSql).index_builder
      Process.exit(pid, :kill)
      wait_until(fn -> is_reference(:sys.get_state(SyncSql).index_retry) end)
      assert :sys.get_state(SyncSql).index_builder == nil
      Process.cancel_timer(:sys.get_state(SyncSql).index_retry)
    after
      set_indexes_ready(true)
    end
  end

  defp set_indexes_ready(ready?) do
    :persistent_term.put({SyncSql, :indexes_ready}, ready?)
    :sys.replace_state(SyncSql, fn st -> %{st | indexes_ready: ready?, index_retry: nil} end)
  end

  defp wait_until(fun, tries \\ 400) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met in time")
      true -> Process.sleep(25) && wait_until(fun, tries - 1)
    end
  end

  test "R2-F5: fetch_ancestor_within_depth CTE stops on equal-number cycle" do
    ha = :crypto.hash(:sha256, "r2f5_a")
    hb = :crypto.hash(:sha256, "r2f5_b")
    ba = make_block(1000, ha, hb)
    bb = make_block(1000, hb, ha)

    Sql.with_transaction(SyncSql, fn db ->
      Enum.each([ba, bb], fn blk ->
        Sql.query!(
          db,
          "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES(?1, ?2, ?3, ?4)",
          bind: [
            Block.hash(blk),
            Block.parent_hash(blk),
            Block.number(blk),
            BertInt.encode_zstd!(blk, 1)
          ]
        )
      end)
    end)

    rows =
      Sql.query!(
        SyncSql,
        """
        WITH RECURSIVE parents_of(n, num, depth) AS (
          SELECT b.hash, b.number + 1, 0 FROM blocks b WHERE b.hash = ?1
          UNION ALL
          SELECT b.parent_hash, b.number, p.depth + 1
          FROM parents_of p
          CROSS JOIN blocks b ON b.hash = p.n
          WHERE b.parent_hash IS NOT NULL
            AND b.number < p.num
            AND p.depth < ?2
        )
        SELECT n, num, depth FROM parents_of
        """,
        bind: [ha, 10_000]
      )

    assert length(rows) == 2
  end

  test "resolve spills multi-chunk chains (>10k) to temp file, returns ascending order, and cleans up" do
    start_num = 100
    count = 10_250
    genesis = :crypto.hash(:sha256, "spill_genesis")

    {blocks_desc, _} =
      Enum.reduce(start_num..(start_num + count - 1), {[], genesis}, fn num, {acc, prev} ->
        hash = :crypto.hash(:sha256, "spill_#{num}")
        {[make_block(num, hash, prev) | acc], hash}
      end)

    blocks_asc = Enum.reverse(blocks_desc)

    Sql.with_transaction(SyncSql, fn db ->
      blocks_desc
      |> Enum.chunk_every(500)
      |> Enum.each(fn chunk ->
        {placeholders, params} =
          chunk
          |> Enum.with_index()
          |> Enum.map_reduce([], fn {blk, idx}, acc ->
            base = idx * 4

            {"(?#{base + 1}, ?#{base + 2}, ?#{base + 3}, ?#{base + 4})",
             [
               BertInt.encode_zstd!(blk, 1),
               Block.number(blk),
               Block.parent_hash(blk),
               Block.hash(blk)
               | acc
             ]}
          end)

        Sql.query!(
          db,
          "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES " <>
            Enum.join(placeholders, ","),
          bind: Enum.reverse(params)
        )
      end)
    end)

    tmp_before =
      Path.wildcard(Path.join(System.tmp_dir!(), "diode_sync_resolve_*.bin")) |> MapSet.new()

    oldest = hd(blocks_asc)
    peak = List.last(blocks_asc)

    # Dropping an unconsumed stream must not create any spill file
    _unconsumed = SyncSql.resolve(%{oldest: oldest, peak: peak})

    tmp_after_unconsumed =
      Path.wildcard(Path.join(System.tmp_dir!(), "diode_sync_resolve_*.bin")) |> MapSet.new()

    assert tmp_after_unconsumed == tmp_before

    # Full stream preserves exact ascending order
    resolved = SyncSql.resolve(%{oldest: oldest, peak: peak}) |> Enum.to_list()
    assert length(resolved) == count
    assert Enum.map(resolved, &Block.number/1) == Enum.to_list(start_num..(start_num + count - 1))
    assert Enum.map(resolved, &Block.hash/1) == Enum.map(blocks_asc, &Block.hash/1)

    tmp_after_full =
      Path.wildcard(Path.join(System.tmp_dir!(), "diode_sync_resolve_*.bin")) |> MapSet.new()

    assert tmp_after_full == tmp_before

    # Early halt also removes temp file
    partial = SyncSql.resolve(%{oldest: oldest, peak: peak}) |> Enum.take(5)
    assert Enum.map(partial, &Block.number/1) == Enum.to_list(start_num..(start_num + 4))

    tmp_after_partial =
      Path.wildcard(Path.join(System.tmp_dir!(), "diode_sync_resolve_*.bin")) |> MapSet.new()

    assert tmp_after_partial == tmp_before
  end

  test "search_parent caches depth-limit jumps even when ancestor number is not divisible by 1000" do
    # Include a 1-number gap so peak 20_100 walking depth 10_100 lands on 9_999 (rem != 0).
    nums = Enum.to_list(9_998..20_098) ++ [20_100]
    genesis = :crypto.hash(:sha256, "gap_genesis")

    {blocks_desc, _} =
      Enum.reduce(nums, {[], genesis}, fn num, {acc, prev} ->
        hash = :crypto.hash(:sha256, "gap_#{num}")
        {[make_block(num, hash, prev) | acc], hash}
      end)

    peak = hd(blocks_desc)

    Sql.with_transaction(SyncSql, fn db ->
      blocks_desc
      |> Enum.chunk_every(500)
      |> Enum.each(fn chunk ->
        {placeholders, params} =
          chunk
          |> Enum.with_index()
          |> Enum.map_reduce([], fn {blk, idx}, acc ->
            base = idx * 4

            {"(?#{base + 1}, ?#{base + 2}, ?#{base + 3}, ?#{base + 4})",
             [
               BertInt.encode_zstd!(blk, 1),
               Block.number(blk),
               Block.parent_hash(blk),
               Block.hash(blk)
               | acc
             ]}
          end)

        Sql.query!(
          db,
          "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES " <>
            Enum.join(placeholders, ","),
          bind: Enum.reverse(params)
        )
      end)
    end)

    assert Block.number(SyncSql.search_parent(peak)) == 9_998
    st = :sys.get_state(SyncSql)
    assert Block.number(Map.fetch!(st.cache, Block.hash(peak))) == 9_999
  end
end
