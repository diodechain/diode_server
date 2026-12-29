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

    :persistent_term.put({Stats, :show}, 0)
    {:ok, stats: pid}
  end

  test "tc/2 and tc!/2 skip instrumentation when printing is disabled (0)", %{stats: pid} do
    assert Stats.tc(:noop, fn -> :result end) == :result
    assert {0, :result} = Stats.tc!(:noop, fn -> :result end)

    Process.sleep(20)
    state = :sys.get_state(pid)
    assert state.counters == %{}
    assert state.done_counters == %{}
    assert Process.get(Stats) == nil
  end

  test "tc/2 and tc!/2 record metrics and restore process dict when enabled", %{stats: pid} do
    Stats.toggle_print(1)
    Process.sleep(20)
    assert :persistent_term.get({Stats, :show}) == 1

    assert Stats.tc(:outer, fn ->
             assert {time, :inner_ok} = Stats.tc!(:inner, fn -> :inner_ok end)
             assert is_integer(time) and time >= 0
             :outer_ok
           end) == :outer_ok

    Process.sleep(20)
    state = :sys.get_state(pid)
    assert state.counters["/outer_cnt"] == 1
    assert state.counters["/outer/inner_cnt"] == 1
    assert Process.get(Stats) == nil

    # Exception inside tc/2 still restores process dict
    assert_raise RuntimeError, "boom", fn ->
      Stats.tc(:failing, fn -> raise "boom" end)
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
