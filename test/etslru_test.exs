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

  test "put nil on existing key is a no-op and rejects non-positive max_size" do
    lru = EtsLru.new(nil, 3)
    EtsLru.put(lru, "k", "v")
    assert EtsLru.put(lru, "k", nil) == nil
    assert EtsLru.get(lru, "k") == "v"
    assert EtsLru.size(lru) == 1

    assert_raise FunctionClauseError, fn -> EtsLru.new(nil, 0) end
    assert_raise FunctionClauseError, fn -> EtsLru.new(nil, -1) end
    assert_raise FunctionClauseError, fn -> EtsLru.set_max_size(lru, 0) end
    assert_raise FunctionClauseError, fn -> EtsLru.set_max_size(lru, -5) end
  end

  test "flush preserves :meta and concurrent put/set_max_size stay bounded" do
    lru = EtsLru.new(nil, 20)
    for i <- 1..20, do: EtsLru.put(lru, "init#{i}", i)

    tasks =
      for t <- 1..16 do
        Task.async(fn ->
          for i <- 1..300 do
            EtsLru.put(lru, "k#{rem(i, 40)}_#{t}", i)
            if rem(i, 75) == 0, do: EtsLru.set_max_size(lru, 5 + rem(t + i, 6))
          end
        end)
      end

    Enum.each(tasks, &Task.await(&1, :infinity))
    final_max = EtsLru.max_size(lru)
    assert EtsLru.size(lru) <= final_max
    assert :ets.info(lru, :size) <= 2 * final_max + 1

    # Flush keeps :meta intact and resets size cleanly.
    EtsLru.flush(lru)
    assert EtsLru.size(lru) == 0
    assert EtsLru.max_size(lru) == final_max
    assert :ets.info(lru, :size) == 1
  end

  test "concurrent flush, put, delete, and grow/shrink set_max_size preserve invariants" do
    lru = EtsLru.new(nil, 10)

    tasks =
      [
        Task.async(fn ->
          for _ <- 1..150, do: EtsLru.flush(lru)
        end)
      ] ++
        for t <- 1..8 do
          Task.async(fn ->
            for i <- 1..200 do
              key = "f#{t}_#{rem(i, 30)}"
              EtsLru.put(lru, key, i)
              if rem(i, 17) == 0, do: EtsLru.delete(lru, key)
              if rem(i, 29) == 0, do: EtsLru.set_max_size(lru, 3 + rem(t + i, 12))
              _ = EtsLru.max_size(lru)
            end
          end)
        end

    Enum.each(tasks, &Task.await(&1, :infinity))

    final_max = EtsLru.max_size(lru)
    assert is_integer(final_max) and final_max > 0
    assert EtsLru.size(lru) <= final_max
    assert :ets.info(lru, :size) == 2 * EtsLru.size(lru) + 1

    evicted = :ets.lookup_element(lru, :meta, 5)
    counter = :ets.lookup_element(lru, :meta, 2)
    assert evicted <= counter

    for {{:key, _k}, _v, n} <- :ets.tab2list(lru) do
      assert n > evicted
    end

    # Post-flush puts remain readable and never reuse pre-flush slot numbers.
    EtsLru.flush(lru)
    pre_counter = :ets.lookup_element(lru, :meta, 2)
    pre_evicted = :ets.lookup_element(lru, :meta, 5)
    assert pre_evicted == pre_counter
    assert EtsLru.size(lru) == 0

    EtsLru.put(lru, "after_flush", :ok)
    assert EtsLru.get(lru, "after_flush") == :ok
    assert EtsLru.size(lru) == 1
    assert :ets.info(lru, :size) == 3
    assert [{_, :ok, n_after}] = :ets.lookup(lru, {:key, "after_flush"})
    assert n_after > pre_counter
    assert :ets.lookup(lru, n_after) == [{n_after, {:key, "after_flush"}}]
  end

  test "stale delete after flush and re-insert does not remove new slot index" do
    lru = EtsLru.new(nil, 5)
    EtsLru.put(lru, "same", :v1)
    assert [{_, :v1, n1}] = :ets.lookup(lru, {:key, "same"})

    EtsLru.flush(lru)
    EtsLru.put(lru, "same", :v2)
    assert [{_, :v2, n2}] = :ets.lookup(lru, {:key, "same"})
    assert n2 > n1

    # Simulate deleting an old entry or unrelated key after flush: slot n2 stays intact.
    EtsLru.delete(lru, "other")
    assert :ets.lookup(lru, n2) == [{n2, {:key, "same"}}]
    assert EtsLru.get(lru, "same") == :v2
    assert :ets.info(lru, :size) == 3
  end
end
