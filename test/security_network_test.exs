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

  test "Rpc.handle_jsonrpc rejects empty and oversized batches" do
    assert {400, %{"error" => %{"message" => msg}}} = Rpc.handle_jsonrpc([])
    assert msg =~ "Empty batch"

    big = List.duplicate(%{"method" => "eth_blockNumber", "params" => [], "id" => 1}, 101)
    assert {400, %{"error" => %{"message" => msg2}}} = Rpc.handle_jsonrpc(big)
    assert msg2 =~ "exceeds max size"

    small = List.duplicate(%{"method" => "eth_blockNumber", "params" => [], "id" => 1}, 2)
    assert {200, [_, _]} = Rpc.handle_jsonrpc(small)
  end

  test "eth_getLogs handles blockHash and malformed params without crashing" do
    block_hash = Chain.blockhash(0) |> Base16.encode()

    assert {200, %{"result" => logs}} =
             Rpc.handle_jsonrpc(%{
               "method" => "eth_getLogs",
               "params" => [%{"blockHash" => block_hash}],
               "id" => 1
             })

    assert is_list(logs)

    assert {400, %{"code" => -32602}} =
             Rpc.handle_jsonrpc(%{
               "method" => "eth_getLogs",
               "params" => [%{"badKey" => 1}],
               "id" => 2
             })
  end

  test "eth_sendRawTransaction rejects extreme nonce_too_high spam" do
    wallet = Wallet.new()
    [to] = Diode.wallets() |> Enum.take(1)

    spam_tx =
      Rpc.create_transaction(wallet, <<>>, %{
        "value" => 0,
        "nonce" => 1_000_000,
        "to" => Wallet.address!(to),
        "gasPrice" => 0
      })

    hex = spam_tx |> Transaction.to_rlp() |> Rlp.encode!() |> Base16.encode()
    spam_hash = Transaction.hash(spam_tx)

    assert {400, %{"code" => -32001, "message" => msg}} =
             Rpc.handle_jsonrpc(%{
               "method" => "eth_sendRawTransaction",
               "params" => [hex],
               "id" => 1
             })

    assert msg =~ "nonce gap too large"
    refute Enum.any?(Chain.Pool.transactions(), fn tx -> Transaction.hash(tx) == spam_hash end)
  end

  test "EdgeV2 bounds getblockquick window_size and getaccountvalues key count" do
    assert ["error", 400, "invalid window_size"] =
             EdgeV2.handle_rpc(["getblockquick", <<1>>, <<10_000::unsigned-size(16)>>])

    assert ["error", 400, "invalid window_size"] =
             EdgeV2.handle_rpc(["getblockquick2", <<1>>, <<>>])

    too_many_keys = List.duplicate(<<0::256>>, 300)

    assert ["error", 400, "too many keys"] =
             EdgeV2.handle_rpc(["getaccountvalues", <<0>>, <<0::160>> | too_many_keys])
  end

  test "EdgeV2 sendtransaction rejects extreme nonce_too_high spam" do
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

  test "RpcWs validates subscribe/unsubscribe params and caps subscriptions" do
    assert {nil, 400, %{"code" => -32602}} = RpcWs.execute_rpc("eth_subscribe", ["bogus"], [])
    assert {nil, 400, %{"code" => -32602}} = RpcWs.execute_rpc("eth_unsubscribe", [], [])

    ids =
      for _ <- 1..64 do
        {id, 200, nil} = RpcWs.execute_rpc("eth_subscribe", ["syncing"], [])
        id
      end

    assert {nil, 429, %{"code" => -32005}} = RpcWs.execute_rpc("eth_subscribe", ["syncing"], [])

    Enum.each(ids, fn id ->
      assert {true, 200, nil} = RpcWs.execute_rpc("eth_unsubscribe", [id], [])
    end)
  end

  test "RpcHttp /status honors optional STATUS_TOKEN for non-local requests" do
    prev = System.get_env("STATUS_TOKEN")

    on_exit(fn ->
      if prev, do: System.put_env("STATUS_TOKEN", prev), else: System.delete_env("STATUS_TOKEN")
    end)

    System.delete_env("STATUS_TOKEN")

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
end
