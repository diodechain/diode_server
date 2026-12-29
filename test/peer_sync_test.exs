# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule PeerSyncTest do
  use ExUnit.Case, async: false

  alias Chain.{Block, Header}
  alias Network.PeerHandler

  defp make_block(num, hash, parent_hash, sig \\ <<1::520>>) do
    %Block{
      coinbase: nil,
      header: %Header{
        number: num,
        block_hash: hash,
        previous_block: parent_hash,
        miner_signature: sig,
        transaction_hash: <<2::256>>,
        state_hash: <<3::256>>,
        timestamp: 1_700_000_000 + num,
        nonce: num
      },
      transactions: []
    }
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
    # Hold :active_sync in a separate process
    holder =
      spawn(fn ->
        Process.register(self(), :active_sync)
        receive do: (:release -> :ok)
      end)

    on_exit(fn ->
      send(holder, :release)
      Process.sleep(10)
    end)

    wait_until_registered = fn ->
      Stream.repeatedly(fn ->
        if Process.whereis(:active_sync) == holder,
          do: :ok,
          else:
            (
              Process.sleep(5)
              :wait
            )
      end)
      |> Enum.find(&(&1 == :ok))
    end

    wait_until_registered.()

    {port, server_pid} = start_loopback_peer_server()

    on_exit(fn ->
      Process.exit(server_pid, :kill)
    end)

    sock = loopback_peer_connect(port)
    on_exit(fn -> :ssl.close(sock) end)

    # Handshake
    recv_hello!(sock)
    _recv_peak = recv_msg!(sock)

    peak = make_block(500, :crypto.hash(:sha256, "t_500"), :crypto.hash(:sha256, "t_499"))
    older = make_block(450, :crypto.hash(:sha256, "t_450"), :crypto.hash(:sha256, "t_449"))
    batch = [peak, older]

    t0 = System.monotonic_time(:millisecond)
    :ok = :ssl.send(sock, BertInt.encode!([:publish, batch], 1))
    reply = recv_msg!(sock)
    elapsed = System.monotonic_time(:millisecond) - t0

    # Must respond immediately (previously slept 30,000ms inside PeerHandler)
    assert elapsed < 2_000
    assert is_list(reply)
    assert hd(reply) == :response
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

  test "unsolicited missing_parent does not crash PeerHandler" do
    {port, server_pid} = start_loopback_peer_server()

    on_exit(fn ->
      Process.exit(server_pid, :kill)
    end)

    sock = loopback_peer_connect(port)
    on_exit(fn -> :ssl.close(sock) end)

    recv_hello!(sock)
    _recv_peak = recv_msg!(sock)

    # Send missing_parent for an existing block (genesis) with an empty calls queue
    :ok =
      :ssl.send(
        sock,
        BertInt.encode!([:response, :publish, "missing_parent", Chain.genesis_hash()], 1)
      )

    # Connection stays alive and still serves ping
    :ok = :ssl.send(sock, BertInt.encode!([:ping], 1))
    assert recv_msg!(sock) != nil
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
