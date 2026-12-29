# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule SecurityNetworkTest do
  use ExUnit.Case, async: false
  import Plug.Test

  alias Chain.Transaction
  alias Network.{EdgeV2, Rpc, RpcHttp, RpcWs}

  setup_all do
    TestHelper.reset()
  end

  setup do
    Chain.Pool.flush()
    :ok
  end

  test "Rpc.handle_jsonrpc rejects empty, oversized, and nested batches" do
    assert {400, %{"error" => %{"message" => msg}}} = Rpc.handle_jsonrpc([])
    assert msg =~ "Empty batch"

    big = List.duplicate(%{"method" => "eth_blockNumber", "params" => [], "id" => 1}, 101)
    assert {400, %{"error" => %{"message" => msg2}}} = Rpc.handle_jsonrpc(big)
    assert msg2 =~ "exceeds max size"

    nested =
      List.duplicate(
        List.duplicate(%{"method" => "eth_blockNumber", "params" => [], "id" => 1}, 10),
        2
      )

    assert {200, [%{"error" => %{"code" => -32600, "message" => nested_msg}} | _]} =
             Rpc.handle_jsonrpc(nested)

    assert nested_msg =~ "Nested batch"

    nested_json = [
      %{"_json" => [%{"method" => "eth_blockNumber", "params" => [], "id" => 1}]}
    ]

    assert {200, [%{"error" => %{"code" => -32600, "message" => nested_msg2}}]} =
             Rpc.handle_jsonrpc(nested_json)

    assert nested_msg2 =~ "Nested batch"

    small = List.duplicate(%{"method" => "eth_blockNumber", "params" => [], "id" => 1}, 2)
    assert {200, [_, _]} = Rpc.handle_jsonrpc(small)
  end

  test "eth_getLogs handles blockHash, short hex, invalid hex, and malformed params safely" do
    block_hash = Chain.blockhash(0) |> Base16.encode()

    assert {200, %{"result" => logs}} =
             Rpc.handle_jsonrpc(%{
               "method" => "eth_getLogs",
               "params" => [%{"blockHash" => block_hash}],
               "id" => 1
             })

    assert is_list(logs)

    # Valid odd-length hex Ethereum block quantities must be accepted (F12)
    for ok_ref <- ["0x0", "0x1", "0x00", "0x01"] do
      assert {200, %{"result" => list}} =
               Rpc.handle_jsonrpc(%{
                 "method" => "eth_getLogs",
                 "params" => [%{"fromBlock" => ok_ref}],
                 "id" => 1
               })

      assert is_list(list)
    end

    for bad <- [
          %{"badKey" => 1},
          %{"blockHash" => "invalid"},
          %{"blockHash" => ""},
          %{"blockHash" => "0x123"},
          %{"blockHash" => "0x" <> String.duplicate("z", 64)},
          %{"blockHash" => "0x" <> String.duplicate("a", 66)},
          %{"fromBlock" => "invalid"},
          %{"fromBlock" => "0xzz"}
        ] do
      assert {400, %{"code" => -32602}} =
               Rpc.handle_jsonrpc(%{
                 "method" => "eth_getLogs",
                 "params" => [bad],
                 "id" => 2
               })
    end
  end

  test "eth_sendRawTransaction enforces nonce gap boundary (64 ok, 65 rejected)" do
    wallet = Wallet.new()
    [to] = Diode.wallets() |> Enum.take(1)

    ok_tx =
      Rpc.create_transaction(wallet, <<>>, %{
        "value" => 0,
        "nonce" => 64,
        "to" => Wallet.address!(to),
        "gasPrice" => 0
      })

    ok_hex = ok_tx |> Transaction.to_rlp() |> Rlp.encode!() |> Base16.encode()

    assert {200, %{"result" => _}} =
             Rpc.handle_jsonrpc(%{
               "method" => "eth_sendRawTransaction",
               "params" => [ok_hex],
               "id" => 1
             })

    bad_tx =
      Rpc.create_transaction(wallet, <<>>, %{
        "value" => 0,
        "nonce" => 65,
        "to" => Wallet.address!(to),
        "gasPrice" => 0
      })

    bad_hex = bad_tx |> Transaction.to_rlp() |> Rlp.encode!() |> Base16.encode()
    bad_hash = Transaction.hash(bad_tx)

    assert {400, %{"code" => -32001, "message" => msg}} =
             Rpc.handle_jsonrpc(%{
               "method" => "eth_sendRawTransaction",
               "params" => [bad_hex],
               "id" => 2
             })

    assert msg =~ "nonce gap too large"
    refute Enum.any?(Chain.Pool.transactions(), fn tx -> Transaction.hash(tx) == bad_hash end)
  end

  test "Chain.Pool enforces per-sender cap and higher-fee eviction" do
    wallet = Wallet.new()
    priv = Wallet.privkey!(wallet)
    to = Wallet.address!(Wallet.new())

    for n <- 0..63 do
      tx =
        %Transaction{
          chain_id: Diode.chain_id(),
          nonce: n,
          gasPrice: 0,
          gasLimit: 21_000,
          to: to,
          value: 0,
          data: <<>>
        }
        |> Transaction.sign(priv)

      assert %Transaction{} = Chain.Pool.add_transaction(tx, false)
    end

    overflow =
      %Transaction{
        chain_id: Diode.chain_id(),
        nonce: 64,
        gasPrice: 0,
        gasLimit: 21_000,
        to: to,
        value: 0,
        data: <<>>
      }
      |> Transaction.sign(priv)

    assert {:error, :sender_pool_full} = Chain.Pool.add_transaction(overflow, false)
  end

  test "Chain.Pool evicts unaffordable high-gasPrice future-nonce spam before executable tx (F1-R2)" do
    to = Wallet.address!(Wallet.new())

    # Inject 10_000 unexecutable zero-balance txs with astronomical gasPrice directly into Pool state
    # (equivalent to 157 fresh zero-balance wallets x 64 future nonces, running fast in unit test).
    spam_entries =
      for i <- 1..Chain.Pool.max_pool_size() do
        from = <<i::160>>
        key = <<i::256>>
        gp = 1_000_000_000_000_000_000_000_000_000_000

        tx = %Transaction{
          chain_id: Diode.chain_id(),
          nonce: 1,
          gasPrice: gp,
          gasLimit: 21_000,
          to: to,
          value: 0,
          data: <<>>
        }

        {key, tx, from, gp, i}
      end

    :sys.replace_state(Chain.Pool, fn _state ->
      now = System.os_time(:second)

      Enum.reduce(spam_entries, %Chain.Pool{}, fn {key, tx, from, gp, seq}, acc ->
        entry = {0, gp, seq, key}

        %{
          acc
          | transactions: Map.put(acc.transactions, key, tx),
            meta: Map.put(acc.meta, key, {from, gp, seq, now, {:unexec, entry}}),
            sender_counts: Map.update(acc.sender_counts, from, 1, &(&1 + 1)),
            unexec_set: :gb_sets.add(entry, acc.unexec_set),
            expiry_q: :queue.in({now, seq, key}, acc.expiry_q),
            expiry_len: acc.expiry_len + 1,
            next_seq: seq
        }
      end)
    end)

    # A valid executable nonce-0 tx with gasPrice 0 must evict unexecutable spam instead of 503
    fresh_wallet = Wallet.new()

    good_tx =
      %Transaction{
        chain_id: Diode.chain_id(),
        nonce: 0,
        gasPrice: 0,
        gasLimit: 21_000,
        to: to,
        value: 0,
        data: <<>>
      }
      |> Transaction.sign(Wallet.privkey!(fresh_wallet))

    assert %Transaction{} = Chain.Pool.add_transaction(good_tx, false)
    st = Chain.Pool.debug_state()
    assert st.size == Chain.Pool.max_pool_size()
    assert st.exec_size == 1
    assert st.unexec_size == Chain.Pool.max_pool_size() - 1
  end

  test "Chain.Pool.classify_tx charges intrinsic gas, fails closed, and rejects gasLimit 0 spoofing (F1-R3)" do
    wallet = Wallet.new()
    priv = Wallet.privkey!(wallet)
    to = Wallet.address!(Wallet.new())

    mk = fn nonce, gas_limit, gas_price ->
      %Transaction{
        chain_id: Diode.chain_id(),
        nonce: nonce,
        gasPrice: gas_price,
        gasLimit: gas_limit,
        to: to,
        value: 0,
        data: <<>>
      }
      |> Transaction.sign(priv)
    end

    from = Transaction.from(mk.(0, 21_000, 0))
    huge = 1_000_000_000_000_000_000_000_000_000_000

    # Zero balance + gasLimit 0 + astronomical gasPrice must NOT be affordable
    assert {false, false} == Chain.Pool.classify_tx(mk.(1, 0, huge), from)
    assert {false, false} == Chain.Pool.classify_tx(mk.(0, 0, huge), from)
    # Zero-fee nonce-0 tx from an empty account is affordable and executable
    assert {true, true} == Chain.Pool.classify_tx(mk.(0, 21_000, 0), from)
    # Zero-fee future-nonce tx is affordable but not executable
    assert {false, true} == Chain.Pool.classify_tx(mk.(5, 21_000, 0), from)

    # Transient peak-state failures fail closed (never classify as executable/affordable)
    assert {false, false} ==
             Chain.Pool.classify_tx(mk.(0, 21_000, 0), from, fn _fun ->
               raise "peak unavailable"
             end)

    assert {false, false} ==
             Chain.Pool.classify_tx(mk.(0, 21_000, 0), from, fn _fun -> exit(:noproc) end)

    assert {false, false} == Chain.Pool.classify_tx(mk.(0, 21_000, 0), nil)
  end

  test "Chain.Pool bounds expiry_q under add/remove churn (F16)" do
    to = Wallet.address!(Wallet.new())
    limit = 2 * Chain.Pool.max_pool_size()

    # Pre-seed a queue full of stale entries (as left behind by drop_keys/2 churn)
    :sys.replace_state(Chain.Pool, fn state ->
      stale =
        Enum.reduce(1..(limit + 10), :queue.new(), fn i, q ->
          :queue.in({System.os_time(:second), i, <<i::256>>}, q)
        end)

      %{state | expiry_q: stale, expiry_len: limit + 10}
    end)

    wallet = Wallet.new()

    tx =
      %Transaction{
        chain_id: Diode.chain_id(),
        nonce: 0,
        gasPrice: 0,
        gasLimit: 21_000,
        to: to,
        value: 0,
        data: <<>>
      }
      |> Transaction.sign(Wallet.privkey!(wallet))

    assert %Transaction{} = Chain.Pool.add_transaction(tx, false)
    st = Chain.Pool.debug_state()
    assert st.size == 1
    assert st.expiry_len <= 1
  end

  test "Chain.Pool.replace_transaction does not double-count sender_counts when new_key exists (F14)" do
    wallet = Wallet.new()
    priv = Wallet.privkey!(wallet)
    from = Wallet.address!(wallet)
    to = Wallet.address!(Wallet.new())

    tx1 =
      %Transaction{
        chain_id: Diode.chain_id(),
        nonce: 0,
        gasPrice: 0,
        gasLimit: 21_000,
        to: to,
        value: 0,
        data: <<>>
      }
      |> Transaction.sign(priv)

    tx2 =
      %Transaction{
        chain_id: Diode.chain_id(),
        nonce: 1,
        gasPrice: 0,
        gasLimit: 21_000,
        to: to,
        value: 0,
        data: <<>>
      }
      |> Transaction.sign(priv)

    assert %Transaction{} = Chain.Pool.add_transaction(tx1, false)
    assert %Transaction{} = Chain.Pool.add_transaction(tx2, false)
    assert Map.get(Chain.Pool.debug_state().sender_counts, from) == 2

    Chain.Pool.replace_transaction(tx1, tx2)
    # Sync with GenServer
    st = Chain.Pool.debug_state()
    assert st.size == 1
    assert Map.get(st.sender_counts, from) == 1
  end

  test "EdgeV2 bounds window_size, keys, nonce gap, and avoids infinite recursion" do
    assert ["error", 400, "invalid window_size"] =
             EdgeV2.handle_rpc(["getblockquick", <<1>>, <<10_000::unsigned-size(16)>>])

    assert ["error", 400, "invalid window_size"] =
             EdgeV2.handle_rpc(["getblockquick2", <<1>>, <<>>])

    too_many_keys = List.duplicate(<<0::256>>, 300)

    assert ["error", 400, "too many keys"] =
             EdgeV2.handle_rpc(["getaccountvalues", <<0>>, <<0::160>> | too_many_keys])

    # Non-existent block in getblockquick2 must throw :notfound instead of looping forever
    assert :notfound ==
             catch_throw(
               EdgeV2.handle_rpc(["getblockquick2", <<999_999::unsigned-size(32)>>, <<1>>])
             )

    # last_block < window_size terminates cleanly
    assert is_list(EdgeV2.get_blockquick_window(1, 5))

    # sendtransaction rejects extreme nonce gap
    wallet = Wallet.new()
    [to] = Diode.wallets() |> Enum.take(1)

    spam_tx =
      Rpc.create_transaction(wallet, <<>>, %{
        "value" => 0,
        "nonce" => 1_000_000,
        "to" => Wallet.address!(to),
        "gasPrice" => 0
      })

    rlp = spam_tx |> Transaction.to_rlp() |> Rlp.encode!()
    assert ["error", 400, msg] = EdgeV2.handle_rpc(["sendtransaction", rlp])
    assert msg =~ "nonce gap too large"
  end

  test "RpcWs validates subscribe/unsubscribe params, rejects batched subscribe, and caps subs" do
    assert {nil, 400, %{"code" => -32602}} = RpcWs.execute_rpc("eth_subscribe", ["bogus"], [])

    assert {nil, 400, %{"code" => -32602}} =
             RpcWs.execute_rpc(
               "eth_subscribe",
               ["newHeads", %{"includeTransactions" => "yes"}],
               []
             )

    assert {nil, 400, %{"code" => -32602}} = RpcWs.execute_rpc("eth_unsubscribe", [], [])

    batched_sub =
      Poison.encode!([
        %{"jsonrpc" => "2.0", "id" => 1, "method" => "eth_subscribe", "params" => ["syncing"]}
      ])

    assert {:reply, {:text, reply}, _state} = RpcWs.websocket_handle({:text, batched_sub}, %{})
    assert reply =~ "Subscriptions cannot be batched"

    ids =
      for _ <- 1..64 do
        {id, 200, nil} = RpcWs.execute_rpc("eth_subscribe", ["syncing"], [])
        id
      end

    assert {nil, 429, %{"code" => -32005}} = RpcWs.execute_rpc("eth_subscribe", ["syncing"], [])

    Enum.each(ids, fn id ->
      assert {true, 200, nil} = RpcWs.execute_rpc("eth_unsubscribe", [id], [])
    end)

    # Inflight cap + :DOWN cleanup
    fake_refs = for i <- 1..16, into: %{}, do: {make_ref(), i}
    Process.put(:rpc_inflight, fake_refs)

    req =
      Poison.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 9,
        "method" => "eth_blockNumber",
        "params" => []
      })

    assert {:reply, {:text, busy_reply}, _state} = RpcWs.websocket_handle({:text, req}, %{})
    assert busy_reply =~ "Too many concurrent requests"

    [one_ref | _] = Map.keys(fake_refs)
    assert {:ok, %{}} = RpcWs.websocket_info({:DOWN, one_ref, :process, self(), :normal}, %{})
    assert map_size(Process.get(:rpc_inflight)) == 15
    Process.delete(:rpc_inflight)
  end

  test "RpcHttp /status honors STATUS_TOKEN with Authorization CORS header" do
    prev = System.get_env("STATUS_TOKEN")

    on_exit(fn ->
      if prev, do: System.put_env("STATUS_TOKEN", prev), else: System.delete_env("STATUS_TOKEN")
    end)

    System.delete_env("STATUS_TOKEN")

    c0 = conn(:options, "/status") |> RpcHttp.call([])
    assert c0.status == 204
    [allow_headers] = Plug.Conn.get_resp_header(c0, "access-control-allow-headers")
    assert allow_headers =~ "Authorization"

    c1 = conn(:get, "/status") |> Map.put(:remote_ip, {203, 0, 113, 10}) |> RpcHttp.call([])
    assert c1.status == 200

    System.put_env("STATUS_TOKEN", "secret-token")

    c2 = conn(:get, "/status") |> Map.put(:remote_ip, {203, 0, 113, 10}) |> RpcHttp.call([])
    assert c2.status == 401

    c3 =
      conn(:get, "/status")
      |> Map.put(:remote_ip, {203, 0, 113, 10})
      |> Plug.Conn.put_req_header("authorization", "Bearer secret-token")
      |> RpcHttp.call([])

    assert c3.status == 200

    c4 = conn(:get, "/status") |> Map.put(:remote_ip, {127, 0, 0, 1}) |> RpcHttp.call([])
    assert c4.status == 200
  end

  test "PeerHandler disconnects on malformed hello frames" do
    # Connect directly over TLS using node's own cert to PeerHandler on localhost
    ssl_opts = Network.Server.default_ssl_options(role: :client) |> Keyword.put(:packet, 4)
    {:ok, sock} = :ssl.connect(~c"127.0.0.1", Diode.peer_port(), ssl_opts, 5_000)

    # First frame sent by server is :hello; reply with malformed [:hello]
    assert :ok = :ssl.send(sock, BertInt.encode!([:hello]))

    # Drain server hello and expect remote close
    closed =
      Stream.repeatedly(fn -> :ssl.recv(sock, 0, 2_000) end)
      |> Enum.take(5)
      |> Enum.any?(fn res -> res == {:error, :closed} end)

    :ssl.close(sock)
    assert closed
  end
end
