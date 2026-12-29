# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule ChainSqlPerfTest do
  use ExUnit.Case, async: false

  alias Chain.{Block, BlockCache, Header}
  alias Model.ChainSql

  test "state_size/2 matches byte length via octet_length across small, overflow, empty, and NULL rows" do
    {:ok, db} = Sqlitex.Server.start_link(":memory:")
    on_exit(fn -> if Process.alive?(db), do: Sqlitex.Server.stop(db) end)

    {:ok, _} =
      Sqlitex.Server.query(
        db,
        "CREATE TABLE blocks (number INTEGER PRIMARY KEY, state BLOB, data BLOB)"
      )

    # Small binary with embedded NULs
    small_state = <<1, 0, 2, 3>> <> :binary.copy(<<0xAB>>, 1020)
    small_data = <<0, 0xFF, 0xFE>> <> :binary.copy(<<0xCD>>, 201)

    # Multi-page overflow payload (> 4 KiB SQLite page) with NULs & invalid UTF-8 bytes
    big_state = <<0, 0xFF, 0xFE, 0x80>> <> :binary.copy(<<0x00, 0xC3, 0x28, 0xFF>>, 20_000)
    big_data = <<0xFF, 0, 0xC0, 0xAF>> <> :binary.copy(<<0x81, 0x00, 0xFE, 0x41>>, 16_384)

    rows = [
      {1, [small_state, small_data], byte_size(small_state) + byte_size(small_data)},
      {2, [{:blob, small_state}, {:blob, small_data}],
       byte_size(small_state) + byte_size(small_data)},
      {3, [big_state, big_data], byte_size(big_state) + byte_size(big_data)},
      {4, [{:blob, big_state}, {:blob, big_data}], byte_size(big_state) + byte_size(big_data)},
      {5, [<<>>, <<>>], 0},
      {6, [{:blob, <<>>}, {:blob, <<>>}], 0},
      {7, [nil, nil], nil}
    ]

    for {num, bind, expected} <- rows do
      {:ok, _} =
        Sqlitex.Server.query(db, "INSERT INTO blocks VALUES (?1, ?2, ?3)", bind: [num | bind])

      assert ChainSql.state_size(db, num) == expected
    end
  end

  test "BlockCache.Server :flush is a no-op when empty and persists + resets when populated" do
    existing = Process.whereis(Db.Cache)

    db =
      case existing do
        nil ->
          {:ok, pid} = Sqlitex.Server.start_link(":memory:", name: Db.Cache)
          on_exit(fn -> if Process.alive?(pid), do: Sqlitex.Server.stop(pid) end)
          pid

        pid ->
          pid
      end

    {:ok, _} =
      Sqlitex.Server.query(
        db,
        "CREATE TABLE IF NOT EXISTS blockcache (hash BLOB PRIMARY KEY, data BLOB)"
      )

    # Empty map hits no-op clause
    empty_state = %BlockCache.Server{store_buffer: %{}}
    assert {:noreply, ^empty_state} = BlockCache.handle_info(:flush, empty_state)

    # Populated map flushes row to SQLite and resets store_buffer to %{}
    hash = :crypto.hash(:sha256, "blockcache_flush_perf_test")
    entry = %BlockCache{difficulty: 42, total_difficulty: 100, epoch: 1}
    populated = %BlockCache.Server{store_buffer: %{hash => entry}}

    assert {:noreply, %BlockCache.Server{store_buffer: %{}}} =
             BlockCache.handle_info(:flush, populated)

    {:ok, [[data: raw]]} =
      Sqlitex.Server.query(db, "SELECT data FROM blockcache WHERE hash = ?1", bind: [hash])

    assert BertInt.decode!(raw) == entry

    if existing != nil do
      Sqlitex.Server.query(db, "DELETE FROM blockcache WHERE hash = ?1", bind: [hash])
    end
  end

  test "ChainSql.Writer uses FIFO :queue across submit, write, and wait_for_done" do
    {:ok, db} = Sqlitex.Server.start_link(":memory:")
    on_exit(fn -> if Process.alive?(db), do: Sqlitex.Server.stop(db) end)
    ChainSql.init_tables(db)

    blocks =
      for num <- 1..3 do
        hash = <<num::unsigned-size(256)>>
        {:ok, _} = Sqlitex.Server.query(db, "INSERT INTO blocks (hash) VALUES (?1)", bind: [hash])

        %Block{
          coinbase: <<0::160>>,
          header: %Header{block_hash: hash, number: num, transaction_hash: Diode.hash("")}
        }
      end

    empty = %ChainSql.Writer{db: db}
    assert :queue.is_empty(empty.blocks)

    assert {:reply, :ok, ^empty} =
             ChainSql.Writer.handle_call(:wait_for_done, {self(), make_ref()}, empty)

    # Enqueue in order 1, 2, 3 via handle_cast
    state =
      Enum.reduce(blocks, empty, fn b, st ->
        {:noreply, st2} = ChainSql.Writer.handle_cast({:submit, {:num, b}}, st)
        st2
      end)

    # Verify FIFO order via :queue.out
    assert Enum.map(:queue.to_list(state.blocks), fn {:num, b} -> b.header.number end) == [
             1,
             2,
             3
           ]

    # wait_for_done flushes the queued items in FIFO order as ONE batched transaction
    # (up to @write_batch_size items) and replies :more so the caller re-checks.
    assert {:reply, :more, state} =
             ChainSql.Writer.handle_call(:wait_for_done, {self(), make_ref()}, state)

    for num <- 1..3 do
      assert {:ok, [[number: ^num]]} =
               Sqlitex.Server.query(db, "SELECT number FROM blocks WHERE hash = ?1",
                 bind: [<<num::unsigned-size(256)>>]
               )
    end

    assert :queue.is_empty(state.blocks)

    # handle_cast(:write) on an empty queue is a no-op
    {:noreply, state} = ChainSql.Writer.handle_cast(:write, state)

    # Batching: 70 queued {:num, _} items are written 64 at a time, FIFO order preserved
    many =
      for num <- 10..79 do
        hash = <<num::unsigned-size(256)>>
        {:ok, _} = Sqlitex.Server.query(db, "INSERT INTO blocks (hash) VALUES (?1)", bind: [hash])

        {:num,
         %Block{
           coinbase: <<0::160>>,
           header: %Header{block_hash: hash, number: num, transaction_hash: Diode.hash("")}
         }}
      end

    queued =
      Enum.reduce(many, state, fn item, st -> %{st | blocks: :queue.in(item, st.blocks)} end)

    {:noreply, after_first} = ChainSql.Writer.handle_cast(:write, queued)
    assert :queue.len(after_first.blocks) == 6

    assert {:ok, [[number: 73]]} =
             Sqlitex.Server.query(db, "SELECT number FROM blocks WHERE hash = ?1",
               bind: [<<73::unsigned-size(256)>>]
             )

    assert {:ok, [[number: nil]]} =
             Sqlitex.Server.query(db, "SELECT number FROM blocks WHERE hash = ?1",
               bind: [<<74::unsigned-size(256)>>]
             )

    {:noreply, state} = ChainSql.Writer.handle_cast(:write, after_first)

    assert {:ok, [[number: 79]]} =
             Sqlitex.Server.query(db, "SELECT number FROM blocks WHERE hash = ?1",
               bind: [<<79::unsigned-size(256)>>]
             )

    assert {:reply, :ok, _} =
             ChainSql.Writer.handle_call(:wait_for_done, {self(), make_ref()}, state)
  end
end
