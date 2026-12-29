# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule EtsLruTest do
  use ExUnit.Case

  test "base" do
    lru = EtsLru.new(nil, 10)
    assert EtsLru.size(lru) == 0

    EtsLru.put(lru, "key", "value")
    assert EtsLru.size(lru) == 1

    assert EtsLru.get(lru, "key") == "value"

    # EtsLru should not cache nil return values
    assert EtsLru.fetch(lru, "nothing", fn -> nil end) == nil
    assert EtsLru.fetch(lru, "nothing", fn -> "yay" end) == "yay"
    assert EtsLru.get(lru, "nothing") == "yay"
  end

  test "limit" do
    lru = EtsLru.new(nil, 3)
    assert EtsLru.size(lru) == 0

    EtsLru.put(lru, "a", "avalue")
    EtsLru.put(lru, "b", "bvalue")
    EtsLru.put(lru, "c", "cvalue")

    assert EtsLru.size(lru) == 3
    assert EtsLru.get(lru, "a") == "avalue"
    assert EtsLru.get(lru, "b") == "bvalue"
    assert EtsLru.get(lru, "c") == "cvalue"

    EtsLru.put(lru, "d", "dvalue")

    assert EtsLru.size(lru) == 3
    assert EtsLru.get(lru, "a") == nil
    assert EtsLru.get(lru, "b") == "bvalue"
    assert EtsLru.get(lru, "c") == "cvalue"
    assert EtsLru.get(lru, "d") == "dvalue"
  end

  test "set_max_size" do
    lru = EtsLru.new(nil, 3)
    assert EtsLru.max_size(lru) == 3

    EtsLru.set_max_size(lru, 10)
    assert EtsLru.max_size(lru) == 10
  end

  test "repeat" do
    lru = EtsLru.new(nil, 3)
    assert EtsLru.size(lru) == 0

    EtsLru.put(lru, "a", "avalue")
    EtsLru.put(lru, "b", "bvalue")
    EtsLru.put(lru, "c", "cvalue")

    assert EtsLru.size(lru) == 3
    assert EtsLru.get(lru, "a") == "avalue"
    assert EtsLru.get(lru, "b") == "bvalue"
    assert EtsLru.get(lru, "c") == "cvalue"

    EtsLru.put(lru, "a", "avalue2")

    assert EtsLru.size(lru) == 3
    assert EtsLru.get(lru, "a") == "avalue2"
    assert EtsLru.get(lru, "b") == "bvalue"
    assert EtsLru.get(lru, "c") == "cvalue"
  end

  test "updating non-oldest key does not leak slots or shrink capacity" do
    lru = EtsLru.new(nil, 3)

    EtsLru.put(lru, "a", "a1")
    EtsLru.put(lru, "b", "b1")
    EtsLru.put(lru, "c", "c1")

    for i <- 2..20 do
      EtsLru.put(lru, "b", "b#{i}")
      assert EtsLru.size(lru) == 3
      assert length(EtsLru.to_list(lru)) == 3
      assert EtsLru.get(lru, "a") == "a1"
      assert EtsLru.get(lru, "b") == "b#{i}"
      assert EtsLru.get(lru, "c") == "c1"
    end
  end

  test "delete removes both key and slot index" do
    lru = EtsLru.new(nil, 3)

    EtsLru.put(lru, "a", 1)
    EtsLru.put(lru, "b", 2)
    assert EtsLru.size(lru) == 2

    EtsLru.delete(lru, "a")
    assert EtsLru.get(lru, "a") == nil
    assert EtsLru.size(lru) == 1
    assert :ets.info(lru, :size) == 3
  end

  test "shrinking set_max_size evicts oldest entries" do
    lru = EtsLru.new(nil, 5)

    for i <- 1..5, do: EtsLru.put(lru, "k#{i}", i)
    assert EtsLru.size(lru) == 5

    EtsLru.set_max_size(lru, 2)
    assert EtsLru.max_size(lru) == 2
    assert EtsLru.size(lru) == 2
    assert EtsLru.get(lru, "k1") == nil
    assert EtsLru.get(lru, "k2") == nil
    assert EtsLru.get(lru, "k3") == nil
    assert EtsLru.get(lru, "k4") == 4
    assert EtsLru.get(lru, "k5") == 5
  end

  test "extra_opts forwards :compressed" do
    lru = EtsLru.new(nil, 10, fn _ -> true end, [:compressed])
    assert :ets.info(lru, :compressed) == true
    EtsLru.put(lru, "k", "v")
    assert EtsLru.get(lru, "k") == "v"
  end
end
