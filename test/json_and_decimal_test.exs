# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule JsonAndDecimalTest do
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias Network.{RpcHttp, RpcWs}

  test "Json.decode/1 decodes hex binaries and returns {:error, _} on invalid JSON" do
    assert {:ok, %{"addr" => <<0xAB, 0xCD>>, "label" => "ok"}} =
             Json.decode(~s({"addr":"0xabcd","label":"ok"}))

    assert {:error, _reason} = Json.decode("{not json")
    assert_raise MatchError, fn -> Json.decode!("{not json") end
  end

  test "RpcHttp encodes /status and JSON-RPC responses with Elixir JSON" do
    prev = System.get_env("STATUS_TOKEN")

    on_exit(fn ->
      if prev, do: System.put_env("STATUS_TOKEN", prev), else: System.delete_env("STATUS_TOKEN")
    end)

    System.delete_env("STATUS_TOKEN")

    status_conn = conn(:get, "/status") |> RpcHttp.call([])
    assert status_conn.status == 200
    status_body = JSON.decode!(status_conn.resp_body)
    assert status_body["status"] in ["ok", "degraded"]
    assert is_binary(status_body["node"])
    assert is_integer(status_body["uptime_ms"])
    assert is_binary(status_body["version"])
    assert is_map(status_body["schedulers"])
    assert is_map(status_body["memory"])
    assert is_map(status_body["nif"])

    payload = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 7, "method" => "net_version"})

    rpc_conn =
      conn(:post, "/", payload)
      |> put_req_header("content-type", "application/json")
      |> RpcHttp.call([])

    assert rpc_conn.status == 200
    assert %{"jsonrpc" => "2.0", "id" => 7, "result" => ver} = JSON.decode!(rpc_conn.resp_body)
    assert is_binary(ver)
  end

  test "RpcHttp Plug.Parsers rejects malformed JSON with ParseError (400)" do
    error =
      assert_raise Plug.Parsers.ParseError, fn ->
        conn(:post, "/", "{bad")
        |> put_req_header("content-type", "application/json")
        |> RpcHttp.call([])
      end

    assert Plug.Exception.status(error) == 400
    assert %JSON.DecodeError{} = error.exception
  end

  test "RpcWs decodes requests and encodes replies and subscription events with Elixir JSON" do
    assert {:reply, {:text, "\"what?\""}, %{}} = RpcWs.websocket_handle({:text, "{bad"}, %{})

    sub_req =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "eth_subscribe",
        "params" => ["syncing"]
      })

    assert {:reply, {:text, sub_reply}, %{}} = RpcWs.websocket_handle({:text, sub_req}, %{})
    assert %{"id" => 1, "jsonrpc" => "2.0", "result" => sub_id} = JSON.decode!(sub_reply)

    assert {:reply, [{:text, event_json}], %{}} =
             RpcWs.websocket_info({:rpc, :syncing, true}, %{})

    assert %{
             "jsonrpc" => "2.0",
             "method" => "eth_subscription",
             "params" => %{"subscription" => ^sub_id, "result" => %{"syncing" => true}}
           } = JSON.decode!(event_json)

    block_sub_req =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 2,
        "method" => "eth_subscribe",
        "params" => ["newHeads", %{"includeTransactions" => false}]
      })

    assert {:reply, {:text, block_sub_reply}, %{}} =
             RpcWs.websocket_handle({:text, block_sub_req}, %{})

    assert %{"result" => block_sub_id} = JSON.decode!(block_sub_reply)

    assert {:reply, [{:text, block_event_json}], %{}} =
             RpcWs.websocket_info({:rpc, :block, Chain.genesis_hash()}, %{})

    assert %{
             "jsonrpc" => "2.0",
             "method" => "eth_subscription",
             "params" => %{"subscription" => ^block_sub_id, "result" => %{"hash" => hash}}
           } = JSON.decode!(block_event_json)

    assert hash == Base16.encode(Chain.genesis_hash())

    unsub_req =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 3,
        "method" => "eth_unsubscribe",
        "params" => [sub_id]
      })

    assert {:reply, {:text, unsub_reply}, %{}} = RpcWs.websocket_handle({:text, unsub_req}, %{})
    assert %{"id" => 3, "result" => true} = JSON.decode!(unsub_reply)

    block_unsub_req =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 4,
        "method" => "eth_unsubscribe",
        "params" => [block_sub_id]
      })

    assert {:reply, {:text, block_unsub_reply}, %{}} =
             RpcWs.websocket_handle({:text, block_unsub_req}, %{})

    assert %{"id" => 4, "result" => true} = JSON.decode!(block_unsub_reply)
  end

  test "Decimal 3.x round-trips via Sqlitex.Statement binding and Sqlitex.Row :decimal" do
    {:ok, db} = Sqlitex.open(":memory:")
    on_exit(fn -> Sqlitex.close(db) end)

    assert {:ok, []} = Sqlitex.query(db, "CREATE TABLE amounts (id INTEGER, value DECIMAL)")

    samples = [
      {1, Decimal.new("123.45")},
      {2, Decimal.new("-0.5")},
      {3, Decimal.new("42")},
      {4, nil}
    ]

    {:ok, insert_stmt} = Sqlitex.Statement.prepare(db, "INSERT INTO amounts VALUES (?, ?)")

    Enum.each(samples, fn {id, value} ->
      assert {:ok, _} = Sqlitex.Statement.bind_values(insert_stmt, [id, value])
      assert :ok = Sqlitex.Statement.exec(insert_stmt)
    end)

    assert {:ok, rows} = Sqlitex.query(db, "SELECT id, value FROM amounts ORDER BY id")

    Enum.zip(rows, samples)
    |> Enum.each(fn {[id: row_id, value: row_val], {expected_id, expected_val}} ->
      assert row_id == expected_id

      if is_nil(expected_val) do
        assert is_nil(row_val)
      else
        assert Decimal.equal?(row_val, expected_val)
      end
    end)
  end
end
