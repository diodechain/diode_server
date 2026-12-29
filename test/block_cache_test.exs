# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Chain.BlockCacheTest do
  use ExUnit.Case, async: false

  test "ETS table is bounded by max_size and stays compressed" do
    old_env = System.get_env("BLOCK_CACHE_SIZE")
    System.put_env("BLOCK_CACHE_SIZE", "50")

    on_exit(fn ->
      case old_env do
        nil -> System.delete_env("BLOCK_CACHE_SIZE")
        val -> System.put_env("BLOCK_CACHE_SIZE", val)
      end
    end)

    assert Chain.BlockCache.max_size() == 50

    prev_max = EtsLru.max_size(Chain.BlockCache)
    on_exit(fn -> EtsLru.set_max_size(Chain.BlockCache, prev_max) end)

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

    assert EtsLru.size(Chain.BlockCache) <= 50
    assert EtsLru.get(Chain.BlockCache, <<1::256>>) == nil
    assert EtsLru.get(Chain.BlockCache, <<200::256>>).difficulty == 200

    Chain.BlockCache.reset()
    assert EtsLru.size(Chain.BlockCache) == 0
    assert EtsLru.max_size(Chain.BlockCache) == 50
  end
end
