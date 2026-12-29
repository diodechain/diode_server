# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule KademliaTest do
  use ExUnit.Case, async: false
  alias Network.Server, as: Server
  alias Network.PeerHandler, as: PeerHandler
  import TestHelper
  import While

  # Enough peers to exceed Kademlia's replication factor (@k = 3) without spawning 50 BEAM nodes
  @network_size 5
  setup_all do
    reset()

    on_exit(fn ->
      kill_clones()
      File.rm_rf!(clone_dir())
    end)

    :io.format("Kademlia starting clones~n")
    start_clones(@network_size)
    Enum.each(1..@network_size, &wait_for_peer_port/1)
  end

  defp wait_for_peer_port(num) do
    port = peer_port(num)

    wait_for(
      fn ->
        case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 200) do
          {:ok, sock} ->
            :gen_tcp.close(sock)
            true

          {:error, _} ->
            false
        end
      end,
      "clone #{num} peer port #{port}",
      30
    )
  end

  defp new_value(label, block_number \\ Chain.peak()) do
    wallet = Wallet.new()

    Object.Server.new("127.0.0.1", 0, 0, label, [["block", block_number]])
    |> Object.Server.sign(Wallet.privkey!(wallet))
  end

  defp find_value(key) do
    case Kademlia.find_value(key) do
      nil -> nil
      other -> Object.decode!(other)
    end
  end

  defp connected_peer_ports() do
    online = Server.get_connections(PeerHandler)

    Kademlia.network()
    |> KBuckets.to_list()
    |> Enum.reduce(%{}, fn item, acc ->
      if not KBuckets.is_self(item) and Map.has_key?(online, Wallet.address!(item.node_id)) do
        Map.put(acc, Object.Server.peer_port(KBuckets.object(item)), item.node_id)
      else
        acc
      end
    end)
  end

  defp connect_clones(range) do
    connected = connected_peer_ports()

    pid =
      Server.ensure_node_connection(PeerHandler, Diode.miner(), "localhost", Diode.peer_port())

    assert GenServer.call(pid, {:rpc, [PeerHandler.ping()]}) == [PeerHandler.pong()]

    for n <- range do
      port = peer_port(n)
      node_id = Map.get(connected, port)
      pid = Server.ensure_node_connection(PeerHandler, node_id, "localhost", port)
      assert GenServer.call(pid, {:rpc, [PeerHandler.ping()]}) == [PeerHandler.pong()]
    end

    expected = Enum.count(range)

    wait_for(
      fn ->
        map_size(Server.get_connections(PeerHandler)) == expected and
          KBuckets.size(Kademlia.network()) >= expected + 1
      end,
      "kademlia peers #{expected}",
      30
    )
  end

  test "connect" do
    wait_for(
      fn -> Server.get_connections(PeerHandler) == %{} end,
      "connections to drain"
    )

    conns = Server.get_connections(PeerHandler)
    assert map_size(conns) == 0
    connect_clones(1..@network_size)
    assert map_size(Server.get_connections(PeerHandler)) == @network_size

    # For network size > k() not all nodes might be stored
    if @network_size < KBuckets.k(),
      do: assert(KBuckets.size(Kademlia.network()) == @network_size + 1)
  end

  test "send/receive" do
    connect_clones(1..@network_size)

    values = Enum.map(1..20, fn idx -> new_value("value_#{idx}") end)
    before = Process.list()

    :io.format("Kademlia store")

    for value <- values do
      :io.format(" #{elem(value, 4)}")
      Kademlia.store(value)
    end

    :io.format("~nKademlia find_value ")

    for value <- values do
      :io.format(" #{elem(value, 4)}")
      assert find_value(Object.key(value)) == value
    end

    for idx <- 1..20 do
      missing = Wallet.new() |> Wallet.address!()
      :io.format(" not_#{idx}")
      assert find_value(missing) == nil
    end

    :io.format("~n")

    assert length(before) >= length(Process.list())
  end

  @tag timeout: 120_000
  test "redistribute" do
    connect_clones(1..@network_size)

    values = Enum.map(1..20, fn idx -> new_value("re_#{idx}") end)
    :io.format("Kademlia store")

    for value <- values do
      :io.format(" #{elem(value, 4)}")
      Kademlia.store(value)
    end

    :io.format("~n")

    before = KBuckets.size(Kademlia.network())

    while KBuckets.size(Kademlia.network()) < before + 1 do
      :io.format("Adding clone~n")
      new_clone = count_clones() + 1
      add_clone(new_clone)
      wait_clones(new_clone, 60)
      wait_for_peer_port(new_clone)
      connect_clones(1..new_clone)
    end

    assert KBuckets.size(Kademlia.network()) == before + 1

    for value <- values do
      :io.format("Kademlia find_value #{elem(value, 4)}~n")
      assert find_value(Object.key(value)) == value
    end
  end

  @tag timeout: 120_000
  test "failed server" do
    connect_clones(1..@network_size)

    values = Enum.map(1..10, fn idx -> new_value("fail_#{idx}") end)

    :io.format("Kademlia store")

    for value <- values do
      :io.format(" #{elem(value, 4)}")
      Kademlia.store(value)
    end

    :io.format("~n")

    freeze_clone(1)

    try do
      :io.format("Kademlia find_value")

      for value <- values do
        :io.format(" #{elem(value, 4)}")
        assert find_value(Object.key(value)) == value
      end

      :io.format("~n")
    after
      unfreeze_clone(1)
    end
  end
end
