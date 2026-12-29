# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule ChainSqlPerfTest do
  use ExUnit.Case, async: true

  alias Chain.BlockCache
  alias Model.ChainSql

  test "state_size/2 matches byte length via octet_length for embedded NUL binaries" do
    {:ok, db} = Sqlitex.Server.start_link(":memory:")

    {:ok, _} =
      Sqlitex.Server.query(
        db,
        "CREATE TABLE blocks (number INTEGER PRIMARY KEY, state BLOB, data BLOB)"
      )

    state_bin = <<1, 0, 2, 3>> <> :binary.copy(<<0xAB>>, 1020)
    data_bin = <<0, 0xFF, 0xFE>> <> :binary.copy(<<0xCD>>, 201)

    # Raw Elixir binary (esqlite binds as text)
    {:ok, _} =
      Sqlitex.Server.query(db, "INSERT INTO blocks VALUES (1, ?1, ?2)",
        bind: [state_bin, data_bin]
      )

    # Explicit blob binding
    {:ok, _} =
      Sqlitex.Server.query(db, "INSERT INTO blocks VALUES (2, ?1, ?2)",
        bind: [{:blob, state_bin}, {:blob, data_bin}]
      )

    expected = byte_size(state_bin) + byte_size(data_bin)
    assert ChainSql.state_size(db, 1) == expected
    assert ChainSql.state_size(db, 2) == expected

    Sqlitex.Server.stop(db)
  end

  test "BlockCache.Server :flush is a no-op when store_buffer is an empty map" do
    state = %BlockCache.Server{store_buffer: %{}}
    assert {:noreply, ^state} = BlockCache.handle_info(:flush, state)
  end

  test "ChainSql.Writer initializes blocks as an empty queue" do
    writer = %ChainSql.Writer{}
    assert :queue.is_empty(writer.blocks)
  end
end
