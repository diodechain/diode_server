# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule StatsTest do
  use ExUnit.Case, async: false

  setup do
    pid =
      case Process.whereis(Stats) do
        nil ->
          {:ok, pid} = Stats.start_link()
          on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
          pid

        pid ->
          pid
      end

    prev_show = :persistent_term.get({Stats, :show}, :__missing__)
    :persistent_term.put({Stats, :show}, 0)
    :sys.replace_state(pid, fn state -> %{state | counters: %{}, done_counters: %{}} end)
    Process.delete(Stats)

    on_exit(fn ->
      case prev_show do
        :__missing__ -> :persistent_term.erase({Stats, :show})
        val -> :persistent_term.put({Stats, :show}, val)
      end

      if Process.alive?(pid) do
        :sys.replace_state(pid, fn state -> %{state | counters: %{}, done_counters: %{}} end)
      end

      Process.delete(Stats)
    end)

    {:ok, stats: pid}
  end

  test "tc/2 and tc!/2 skip instrumentation for 0, negative, missing, and non-integer values", %{
    stats: pid
  } do
    # Seed :batch == 0 as if a prior enabled tick just ran, ensuring disabled :tick neither
    # crashes nor poisons :batch.
    :sys.replace_state(pid, fn state ->
      Process.put(:batch, 0)
      state
    end)

    for disabled <- [0, -1, false, nil, :missing] do
      try do
        if disabled == :missing do
          :persistent_term.erase({Stats, :show})
        else
          :persistent_term.put({Stats, :show}, disabled)
        end

        assert Stats.tc(:noop, fn ->
                 assert Process.get(Stats) == nil
                 :result
               end) == :result

        assert {0, :result} =
                 Stats.tc!(:noop, fn ->
                   assert Process.get(Stats) == nil
                   :result
                 end)

        send(pid, :tick)
        state = :sys.get_state(pid)
        assert Process.alive?(pid)
        assert state.counters == %{}
      after
        :persistent_term.put({Stats, :show}, 0)
      end
    end

    Process.sleep(20)
    state = :sys.get_state(pid)
    assert state.counters == %{}
    assert state.done_counters == %{}
    assert Process.get(Stats) == nil
  end

  test "tc/2 and tc!/2 record metrics and restore process dict on return and nested exceptions",
       %{
         stats: pid
       } do
    Stats.toggle_print(1)
    Process.sleep(20)
    assert :persistent_term.get({Stats, :show}) == 1

    assert Stats.tc(:outer, fn ->
             assert {time, :inner_ok} = Stats.tc!(:inner, fn -> :inner_ok end)
             assert is_integer(time) and time >= 0

             # Exception inside nested tc/2 restores parent prefix ("/outer")
             assert_raise RuntimeError, "inner boom", fn ->
               Stats.tc(:failing_inner, fn ->
                 assert Process.get(Stats) == "/outer/failing_inner"
                 raise "inner boom"
               end)
             end

             assert Process.get(Stats) == "/outer"
             assert Stats.tc(:sibling, fn -> :sibling_ok end) == :sibling_ok
             :outer_ok
           end) == :outer_ok

    Process.sleep(20)
    state = :sys.get_state(pid)
    assert state.counters["/outer_cnt"] == 1
    assert state.counters["/outer/inner_cnt"] == 1
    assert state.counters["/outer/failing_inner_cnt"] == nil
    assert state.counters["/outer/sibling_cnt"] == 1
    assert Process.get(Stats) == nil

    # Exception inside top-level tc/2 deletes process dict key (parent == nil)
    assert_raise RuntimeError, "boom", fn ->
      Stats.tc(:failing, fn ->
        assert Process.get(Stats) == "/failing"
        raise "boom"
      end)
    end

    assert Process.get(Stats) == nil
  end

  test "incr/2 and get/2 still work when printing is disabled" do
    Stats.incr(:hashrate, 42)
    Process.sleep(20)
    send(Stats, :tick)
    Process.sleep(20)
    assert Stats.get(:hashrate, 0) == 42
  end
end
