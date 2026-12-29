# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Chain.BlockCacheTest do
  use ExUnit.Case, async: false

  test "max_size/0 falls back to default for empty, zero, or negative env values" do
    old_env = System.get_env("BLOCK_CACHE_SIZE")

    on_exit(fn ->
      case old_env do
        nil -> System.delete_env("BLOCK_CACHE_SIZE")
        val -> System.put_env("BLOCK_CACHE_SIZE", val)
      end
    end)

    for bad <- ["", "0", "-1", "-50"] do
      System.put_env("BLOCK_CACHE_SIZE", bad)
      assert Chain.BlockCache.max_size() == 10_000
    end

    System.put_env("BLOCK_CACHE_SIZE", "50")
    assert Chain.BlockCache.max_size() == 50
  end

  test "ETS table is bounded by max_size, reloads evicted entries from SQLite, and stays compressed" do
    prev_max = EtsLru.max_size(Chain.BlockCache)

    on_exit(fn ->
      EtsLru.set_max_size(Chain.BlockCache, prev_max)
    end)

    EtsLru.flush(Chain.BlockCache)
    EtsLru.set_max_size(Chain.BlockCache, 50)
    assert :ets.info(Chain.BlockCache, :compressed) == true

    for i <- 1..200 do
      EtsLru.put(Chain.BlockCache, <<i::256>>, %Chain.BlockCache{
        difficulty: i,
        total_difficulty: i * 10,
        epoch: 0
      })
    end

    assert EtsLru.size(Chain.BlockCache) == 50
    assert :ets.info(Chain.BlockCache, :size) == 101
    assert EtsLru.get(Chain.BlockCache, <<150::256>>) == nil
    assert EtsLru.get(Chain.BlockCache, <<151::256>>).difficulty == 151
    assert EtsLru.get(Chain.BlockCache, <<200::256>>).difficulty == 200

    # Real Chain.BlockCache.cache/1 + last_final/1 round-trip through eviction & SQLite reload.
    genesis_hash = Chain.genesis_hash()
    cached = Chain.BlockCache.cache(genesis_hash)
    assert %Chain.BlockCache{} = cached
    last_final = Chain.BlockCache.last_final(genesis_hash)
    assert last_final == Chain.BlockCache.last_final(genesis_hash)

    # Force flush to SQLite and evict genesis from ETS, then confirm reload via cache/1.
    send(Chain.BlockCache, :flush)
    _ = :sys.get_state(Chain.BlockCache)

    for i <- 201..260 do
      EtsLru.put(Chain.BlockCache, <<i::256>>, %Chain.BlockCache{
        difficulty: i,
        total_difficulty: i * 10,
        epoch: 0
      })
    end

    assert EtsLru.get(Chain.BlockCache, genesis_hash) == nil
    reloaded = Chain.BlockCache.cache(genesis_hash)
    assert reloaded.difficulty == cached.difficulty
    assert reloaded.total_difficulty == cached.total_difficulty
    assert reloaded.last_final == last_final
    assert EtsLru.size(Chain.BlockCache) == 50
    assert :ets.info(Chain.BlockCache, :size) == 101
  end
end
