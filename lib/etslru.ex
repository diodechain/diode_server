# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule EtsLru do
  @moduledoc """
  Provides Least-Recently-Used Queue with a fixed maximum size
  """

  def new(name, max_size, filter \\ fn _ -> true end, extra_opts \\ [])
      when is_integer(max_size) and max_size > 0 do
    name =
      case name do
        nil -> :ets.new(name, [:public] ++ extra_opts)
        _other -> :ets.new(name, [:named_table, :public] ++ extra_opts)
      end

    :ets.insert(name, {:meta, 0, max_size, filter, 0})
    name
  end

  def destroy(name) do
    :ets.delete(name)
  end

  def put(lru, key, value) do
    filter_fun = filter(lru)

    if not is_nil(value) and filter_fun.(value) do
      ekey = {:key, key}

      with_write_lock(lru, fn ->
        case :ets.lookup(lru, ekey) do
          [{^ekey, ^value, _n}] ->
            :ok

          [{^ekey, _old_value, _old_n}] ->
            :ets.update_element(lru, ekey, [{2, value}])

          [] ->
            n = :ets.update_counter(lru, :meta, 1)
            :ets.insert(lru, {ekey, value, n})
            :ets.insert(lru, {n, ekey})
            cur_max = max_size(lru)
            evict_up_to(lru, n - cur_max)
        end
      end)
    end

    value
  end

  def get(lru, key, default \\ nil) do
    case :ets.lookup(lru, {:key, key}) do
      [{_key, value, _n}] -> value
      [] -> default
    end
  end

  def delete(lru, key) do
    ekey = {:key, key}

    with_write_lock(lru, fn ->
      case :ets.lookup(lru, ekey) do
        [{^ekey, _value, n}] ->
          :ets.delete(lru, ekey)
          :ets.select_delete(lru, [{{n, ekey}, [], [true]}])
          true

        [] ->
          true
      end
    end)
  end

  def fetch(lru, key, fun) do
    if is_atom(lru) and :ets.whereis(lru) == :undefined do
      fun.()
    else
      case :ets.lookup(lru, {:key, key}) do
        [{_key, value, _n}] ->
          value

        [] ->
          :global.trans({key, self()}, fn ->
            fetch_nolock(lru, key, fun)
          end)
      end
    end
  end

  def update(lru, key, fun) do
    :global.trans({key, self()}, fn ->
      put(lru, key, eval(fun))
    end)
  end

  def fetch_nolock(lru, key, fun) do
    case :ets.lookup(lru, {:key, key}) do
      [{_key, value, _n}] -> value
      [] -> put(lru, key, eval(fun))
    end
  end

  def size(lru) do
    total_size = :ets.info(lru, :size)
    div(total_size - 1, 2)
  end

  def to_list(lru) do
    for {{:key, key}, value, _n} <- :ets.tab2list(lru), do: {key, value}
  end

  def filter(lru) do
    :ets.lookup_element(lru, :meta, 4)
  end

  def max_size(lru) do
    :ets.lookup_element(lru, :meta, 3)
  end

  def set_max_size(lru, max_size) when is_integer(max_size) and max_size > 0 do
    with_write_lock(lru, fn ->
      :ets.update_element(lru, :meta, [{3, max_size}])
      n = :ets.lookup_element(lru, :meta, 2)
      evict_up_to(lru, n - max_size)
      true
    end)
  end

  def flush(lru) do
    with_write_lock(lru, fn ->
      # Delete 2-tuple slot rows and 3-tuple key rows while keeping the 5-tuple :meta row intact.
      # Never reset slot counter (pos 2) or evicted watermark (pos 5) so slot numbers are
      # strictly monotonic across flushes and stale writers/deleters cannot collide or poison.
      :ets.select_delete(lru, [
        {{:"$1", :_, :_}, [], [true]},
        {{:"$1", :_}, [], [true]}
      ])

      cur_n = :ets.lookup_element(lru, :meta, 2)
      evicted = :ets.lookup_element(lru, :meta, 5)
      if cur_n > evicted, do: :ets.update_element(lru, :meta, [{5, cur_n}])
      true
    end)
  end

  #
  # Private functions below
  #

  # Node-local mutex serializing structural mutations (put/delete/set_max_size/flush)
  # while keeping get/size/to_list/max_size/filter lock-free. Lock order is always
  # fetch/update key lock -> {:etslru_write, lru}; this lock never invokes user callbacks.
  defp with_write_lock(lru, fun) do
    :global.trans({{:etslru_write, lru}, self()}, fun, [node()])
  end

  defp evict_up_to(lru, target) when target > 0 do
    evicted = :ets.lookup_element(lru, :meta, 5)

    if target > evicted do
      for del <- (evicted + 1)..target, do: evict_slot(lru, del)
      :ets.update_element(lru, :meta, [{5, target}])
    end
  end

  defp evict_up_to(_lru, _target), do: :ok

  defp evict_slot(lru, del) when del > 0 do
    with [{^del, key}] <- :ets.lookup(lru, del) do
      :ets.delete(lru, del)

      with [{^key, _value, ^del}] <- :ets.lookup(lru, key) do
        :ets.delete(lru, key)
      end
    end
  end

  defp evict_slot(_lru, _del), do: :ok

  defp eval(fun) when is_function(fun, 0) do
    fun.()
  end

  defp eval({m, f, a}) do
    apply(m, f, a)
  end
end
