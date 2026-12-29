# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule PeerSyncTest do
  use ExUnit.Case, async: false

  alias Chain.{Block, Header}
  alias Network.PeerHandler

  # Since #60 miner signatures must be cryptographically recoverable, so fixtures are
  # signed with a fixed test wallet. `nil` still produces an unsigned (invalid) block.
  defp signer() do
    case :persistent_term.get({__MODULE__, :signer}, nil) do
      nil ->
        w = Wallet.from_privkey(:crypto.hash(:sha256, "peer_sync_test_signer"))
        :persistent_term.put({__MODULE__, :signer}, w)
        w

      w ->
        w
    end
  end

  defp make_block(num, hash, parent_hash, sig \\ :signed) do
    header = %Header{
      number: num,
      block_hash: hash,
      previous_block: parent_hash,
      miner_signature: nil,
      transaction_hash: <<2::256>>,
      state_hash: <<3::256>>,
      timestamp: 1_700_000_000 + num,
      nonce: num
    }

    header =
      case sig do
        :signed -> Header.sign(header, signer())
        other -> %{header | miner_signature: other}
      end

    %Block{coinbase: nil, header: header, transactions: []}
  end

  test "default_ssl_options disables Nagle and delayed send" do
    opts = Network.Server.default_ssl_options(role: :server)
    assert Keyword.fetch!(opts, :nodelay) == true
    assert Keyword.fetch!(opts, :delay_send) == false
  end

  test "Block.validate returns {:has_parent, false} instead of crashing on missing parent" do
    orphan =
      make_block(
        999_999,
        :crypto.hash(:sha256, "orphan_block"),
        :crypto.hash(:sha256, "nonexistent_parent")
      )

    assert {:has_parent, false} = Block.validate(orphan, false)
    assert {:has_parent, false} = Block.validate(orphan, true)
  end

  test "build_sync_batch preserves descending order, skips invalid sigs, and respects max_bytes" do
    valid =
      for i <- 10..1//-1 do
        make_block(i, :crypto.hash(:sha256, "b_#{i}"), :crypto.hash(:sha256, "b_#{i - 1}"))
      end

    invalid = make_block(6, :crypto.hash(:sha256, "bad_6"), :crypto.hash(:sha256, "b_5"), nil)
    input = Enum.flat_map(valid, fn b -> if Block.number(b) == 6, do: [invalid, b], else: [b] end)

    single_size = :erlang.external_size(hd(valid))
    batch = PeerHandler.build_sync_batch(input, single_size * 3)

    assert length(batch) == 3
    assert Enum.map(batch, &Block.number/1) == [10, 9, 8]
    assert Enum.all?(batch, &Block.miner_signature_valid?/1)

    # Always includes at least one block even when max_bytes < single block size
    assert [first] = PeerHandler.build_sync_batch(input, 1)
    assert Block.number(first) == 10

    # Skips invalid signatures even inside larger batch
    full = PeerHandler.build_sync_batch(input, 2_000_000)
    assert length(full) == 10
    assert Enum.map(full, &Block.number/1) == Enum.to_list(10..1//-1)
  end

  test "sync_done handles :ok cleanly without logging error or keeping stale blocks" do
    state = %{
      blocks: %{peak: :dummy, oldest: :dummy},
      job: {self(), make_ref()},
      random_blocks: 5
    }

    assert {:noreply, next} = PeerHandler.handle_cast({:sync_done, :ok}, state)
    assert next.job == nil
    assert next.blocks == nil
    assert next.random_blocks == 0
  end

  test "peer publish batch does not sleep when another process holds :active_sync" do
    {port, server_pid} = start_loopback_peer_server()

    on_exit(fn ->
      Process.exit(server_pid, :kill)
    end)

    sock = loopback_peer_connect(port)
    on_exit(fn -> :ssl.close(sock) end)

    # Handshake and reply ok to initial publish_peak
    recv_hello!(sock)
    _recv_peak = recv_msg!(sock)
    :ok = :ssl.send(sock, BertInt.encode!([:response, :publish, "ok"], 1))

    # First batch seeds state.blocks with len > 10 (500 - 450 = 50)
    peak = make_block(500, :crypto.hash(:sha256, "t_500"), :crypto.hash(:sha256, "t_499"))
    older = make_block(450, :crypto.hash(:sha256, "t_450"), :crypto.hash(:sha256, "t_449"))
    :ok = :ssl.send(sock, BertInt.encode!([:publish, [peak, older]], 1))
    assert [:response, :publish, "missing_parent", _] = recv_msg!(sock)

    # Release :active_sync from server if it registered it, then hold externally
    holder =
      spawn(fn ->
        Process.register(self(), :active_sync)
        receive do: (:release -> :ok)
      end)

    on_exit(fn ->
      send(holder, :release)
      Process.sleep(10)
    end)

    wait_until(fn -> Process.whereis(:active_sync) == holder end)

    [peer_pid] = Map.values(Network.Server.get_connections(:"peer_sync_test_srv_#{port}"))
    blocks_before = :sys.get_state(peer_pid).blocks

    # Second batch with state.blocks populated (len > 10) must take the active? == false
    # fast path immediately without sleeping 30s or mutating state.blocks
    even_older = make_block(400, :crypto.hash(:sha256, "t_400"), :crypto.hash(:sha256, "t_399"))
    t0 = System.monotonic_time(:millisecond)
    :ok = :ssl.send(sock, BertInt.encode!([:publish, [even_older]], 1))
    reply = recv_msg!(sock)
    elapsed = System.monotonic_time(:millisecond) - t0

    assert elapsed < 2_000
    assert reply == [:response, :publish, "ok"]
    assert :sys.get_state(peer_pid).blocks == blocks_before
  end

  test "publish batch ending with invalid-signature block still requests missing_parent" do
    {port, server_pid} = start_loopback_peer_server()

    on_exit(fn ->
      Process.exit(server_pid, :kill)
    end)

    sock = loopback_peer_connect(port)
    on_exit(fn -> :ssl.close(sock) end)

    recv_hello!(sock)
    _recv_peak = recv_msg!(sock)

    b200 = make_block(200, :crypto.hash(:sha256, "st_200"), :crypto.hash(:sha256, "st_199"))
    b199 = make_block(199, :crypto.hash(:sha256, "st_199"), :crypto.hash(:sha256, "st_198"))

    bad_tail =
      make_block(198, :crypto.hash(:sha256, "st_198"), :crypto.hash(:sha256, "st_197"), nil)

    :ok = :ssl.send(sock, BertInt.encode!([:publish, [b200, b199, bad_tail]], 1))
    expected_parent = Block.parent_hash(b199)
    assert [:response, :publish, "missing_parent", ^expected_parent] = recv_msg!(sock)
  end

  test "unsolicited missing_parent does not crash PeerHandler when calls queue is empty" do
    {port, server_pid} = start_loopback_peer_server()

    on_exit(fn ->
      Process.exit(server_pid, :kill)
    end)

    sock = loopback_peer_connect(port)
    on_exit(fn -> :ssl.close(sock) end)

    recv_hello!(sock)
    _recv_peak = recv_msg!(sock)
    # Drain server's publish_peak call so state.calls is guaranteed empty
    :ok = :ssl.send(sock, BertInt.encode!([:response, :publish, "ok"], 1))

    [peer_pid] = Map.values(Network.Server.get_connections(:"peer_sync_test_srv_#{port}"))
    wait_until(fn -> :queue.is_empty(:sys.get_state(peer_pid).calls) end)

    # Ensure we have a mined block >= 1 (valid miner signature) so build_sync_batch would return non-empty
    parent_blk =
      case Chain.with_peak(& &1) do
        b when b.header.number >= 1 ->
          b

        _ ->
          Chain.Worker.work()
          Chain.with_peak(& &1)
      end

    # Send unsolicited missing_parent with an empty calls queue: must send NOTHING
    :ok =
      :ssl.send(
        sock,
        BertInt.encode!([:response, :publish, "missing_parent", Block.hash(parent_blk)], 1)
      )

    # Connection stays alive, emits zero outbound publish bytes, and replies [:response, :ping, :pong]
    :ok = :ssl.send(sock, BertInt.encode!([:ping], 1))
    assert recv_msg!(sock) == [:response, :ping, :pong]
    assert :queue.is_empty(:sys.get_state(peer_pid).calls)
  end

  test "F1: missing_parent preserves FIFO ordering for pipelined RPC calls" do
    {port, server_pid} = start_loopback_peer_server()

    on_exit(fn ->
      Process.exit(server_pid, :kill)
    end)

    sock = loopback_peer_connect(port)
    on_exit(fn -> :ssl.close(sock) end)

    recv_hello!(sock)
    _recv_peak = recv_msg!(sock)
    :ok = :ssl.send(sock, BertInt.encode!([:response, :publish, "ok"], 1))

    [peer_pid] = Map.values(Network.Server.get_connections(:"peer_sync_test_srv_#{port}"))
    wait_until(fn -> :queue.is_empty(:sys.get_state(peer_pid).calls) end)

    # Ensure we have a block >= 1 (valid miner signature) so missing_parent sends a batch
    parent_blk =
      case Chain.with_peak(& &1) do
        b when b.header.number >= 1 ->
          b

        _ ->
          Chain.Worker.work()
          Chain.with_peak(& &1)
      end

    # 1. Server sends publish (from = nil); use list form to bypass last_publish dedup
    GenServer.cast(peer_pid, {:rpc, [:publish, [Block.export(parent_blk)]]})
    assert [:publish, _] = recv_msg!(sock)

    # 2. Pipeline a synchronous :ping call behind publish
    ping_task = Task.async(fn -> GenServer.call(peer_pid, {:rpc, [:ping]}, 5_000) end)
    assert [:ping] = recv_msg!(sock)

    # 3. Respond with missing_parent for publish -> server retries publish AFTER :ping on wire
    :ok =
      :ssl.send(
        sock,
        BertInt.encode!([:response, :publish, "missing_parent", Block.hash(parent_blk)], 1)
      )

    # Drain retried publish batch
    assert [:publish, _parents] = recv_msg!(sock)

    # 4. Wire responses arrive strictly FIFO: pong for :ping first, then ok for retried publish
    :ok = :ssl.send(sock, BertInt.encode!([:response, :ping, :pong], 1))
    :ok = :ssl.send(sock, BertInt.encode!([:response, :publish, "ok"], 1))

    assert Task.await(ping_task, 5_000) == [:pong]
  end

  test "F2: handle_info(:DOWN) clears :active_sync when sync job is killed abnormally" do
    me = self()
    true = Process.register(me, :active_sync)

    on_exit(fn ->
      if Process.whereis(:active_sync) == me do
        Process.unregister(:active_sync)
      end
    end)

    {job_pid, ref} = spawn_monitor(fn -> receive do: (:never -> :ok) end)

    state = %{
      blocks: %{peak: :dummy, oldest: :dummy},
      job: {job_pid, ref},
      random_blocks: 0,
      node_id: <<1::160>>,
      node_address: {127, 0, 0, 1}
    }

    Process.exit(job_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^job_pid, :killed}, 1_000

    assert {:noreply, next} =
             PeerHandler.handle_info({:DOWN, ref, :process, job_pid, :killed}, state)

    assert next.job == nil
    assert Process.whereis(:active_sync) == nil
  end

  test "F4: batch ending on a known-parent block does not emit wasted missing_parent when job is busy" do
    # Occupy :active_sync_job so do_handle_block defers without starting a job
    job_holder =
      spawn(fn ->
        Process.register(self(), :active_sync_job)
        receive do: (:release -> :ok)
      end)

    on_exit(fn ->
      send(job_holder, :release)
      Process.sleep(10)
    end)

    wait_until(fn -> Process.whereis(:active_sync_job) == job_holder end)

    {port, server_pid} = start_loopback_peer_server()

    on_exit(fn ->
      Process.exit(server_pid, :kill)
    end)

    sock = loopback_peer_connect(port)
    on_exit(fn -> :ssl.close(sock) end)

    recv_hello!(sock)
    _recv_peak = recv_msg!(sock)

    b10 = make_block(10, :crypto.hash(:sha256, "kp_10"), :crypto.hash(:sha256, "kp_9"))
    b1_known_parent = make_block(1, :crypto.hash(:sha256, "kp_1"), Chain.genesis_hash())

    :ok = :ssl.send(sock, BertInt.encode!([:publish, [b10, b1_known_parent]], 1))
    assert recv_msg!(sock) == [:response, :publish, "ok"]
  end

  test "F5: sync job crash after registering :active_sync_job releases :active_sync and publishes syncing=false" do
    PubSub.subscribe(:rpc)

    on_exit(fn ->
      for name <- [:active_sync, :active_sync_job] do
        if pid = Process.whereis(name) do
          if pid == self(), do: Process.unregister(name)
        end
      end
    end)

    {port, server_pid} = start_loopback_peer_server()

    on_exit(fn ->
      Process.exit(server_pid, :kill)
    end)

    sock = loopback_peer_connect(port)
    on_exit(fn -> :ssl.close(sock) end)

    recv_hello!(sock)
    _recv_peak = recv_msg!(sock)

    # Send a block whose parent is genesis (known) with invalid blocks map / raising import:
    # We directly trigger handle_block with a valid parent and poisoned blocks struct via state,
    # using a fake peer GenServer state through handle_cast / send? Easier: send a block whose
    # parent is genesis with `state.blocks = :invalid_struct` so Model.SyncSql.count/1 raises
    # inside the spawned job after Process.register(self(), :active_sync_job).
    [peer_pid] = Map.values(Network.Server.get_connections(:"peer_sync_test_srv_#{port}"))

    :sys.replace_state(peer_pid, fn s ->
      %{s | blocks: :corrupt_blocks_to_trigger_job_raise}
    end)

    b1 = make_block(1, :crypto.hash(:sha256, "f5_b1"), Chain.genesis_hash())
    :ok = :ssl.send(sock, BertInt.encode!([:publish, b1], 1))
    assert recv_msg!(sock) == [:response, :publish, "ok"]

    wait_until(fn ->
      s = :sys.get_state(peer_pid)
      s.job == nil and Process.whereis(:active_sync_job) == nil
    end)

    assert Process.whereis(:active_sync) == nil
    assert Process.whereis(:active_sync_job) == nil
    assert_receive {:rpc, :syncing, false}, 1_000
  end

  test "F7: known-parent block earlier in batch does not suppress missing_parent for later orphan" do
    job_holder =
      spawn(fn ->
        Process.register(self(), :active_sync_job)
        receive do: (:release -> :ok)
      end)

    on_exit(fn ->
      send(job_holder, :release)
      Process.sleep(10)
    end)

    wait_until(fn -> Process.whereis(:active_sync_job) == job_holder end)

    {port, server_pid} = start_loopback_peer_server()

    on_exit(fn ->
      Process.exit(server_pid, :kill)
    end)

    sock = loopback_peer_connect(port)
    on_exit(fn -> :ssl.close(sock) end)

    recv_hello!(sock)
    _recv_peak = recv_msg!(sock)

    b200_known = make_block(200, :crypto.hash(:sha256, "f7_200"), Chain.genesis_hash())

    b199_orphan =
      make_block(199, :crypto.hash(:sha256, "f7_199"), :crypto.hash(:sha256, "f7_198"))

    b198_bad =
      make_block(198, :crypto.hash(:sha256, "f7_198"), :crypto.hash(:sha256, "f7_197"), nil)

    :ok = :ssl.send(sock, BertInt.encode!([:publish, [b200_known, b199_orphan, b198_bad]], 1))
    expected_parent = Block.parent_hash(b199_orphan)
    assert [:response, :publish, "missing_parent", ^expected_parent] = recv_msg!(sock)
  end

  test "F8: sync_done(:busy) clears job without dropping state.blocks" do
    blocks = %{peak: :p, oldest: :o}

    state = %{
      blocks: blocks,
      job: {self(), make_ref()},
      random_blocks: 3
    }

    assert {:noreply, next} = PeerHandler.handle_cast({:sync_done, :busy}, state)
    assert next.job == nil
    assert next.blocks == blocks
    assert next.random_blocks == 3
  end

  defp wait_until(fun) do
    Stream.repeatedly(fn ->
      if fun.() do
        :ok
      else
        Process.sleep(5)
        :wait
      end
    end)
    |> Enum.find(&(&1 == :ok))
  end

  defp start_loopback_peer_server do
    port = 19_450 + :rand.uniform(400)
    opts = %{name: :"peer_sync_test_srv_#{port}"}
    {:ok, pid} = Network.Server.start_link({[port], Network.PeerHandler, opts})
    {port, pid}
  end

  defp loopback_peer_connect(port) do
    w = Wallet.new()
    pub = Wallet.pubkey_long!(w)
    priv = Wallet.privkey!(w)
    cert = Secp256k1.selfsigned(priv, pub)

    opts = [
      mode: :binary,
      packet: 4,
      cert: cert,
      cacerts: [cert],
      versions: [:"tlsv1.2"],
      verify: :verify_peer,
      verify_fun: {&Network.Server.check/3, nil},
      eccs: [:secp256k1],
      active: false,
      key: {:ECPrivateKey, Secp256k1.der_encode_private(priv, pub)},
      nodelay: true
    ]

    {:ok, sock} = :ssl.connect(~c"127.0.0.1", port, opts, 5_000)

    hello =
      Object.Server.new("127.0.0.1", 41046, port, "test", [
        ["tickets", 0],
        ["uptime", 0],
        ["block", 0]
      ])
      |> Object.Server.sign(priv)

    :ok =
      :ssl.send(sock, BertInt.encode!([:hello, Object.encode!(hello), Chain.genesis_hash()], 1))

    sock
  end

  defp recv_hello!(sock) do
    [:hello, _srv, genesis] = recv_msg!(sock)
    assert genesis == Chain.genesis_hash()
  end

  defp recv_msg!(sock) do
    {:ok, raw} = :ssl.recv(sock, 0, 5_000)
    BertInt.decode!(raw)
  end
end
