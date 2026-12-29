# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Network.RpcWs do
  @behaviour :cowboy_websocket
  require Logger

  @max_frame_size 1_048_576
  @max_inflight_rpcs 16
  @max_subscriptions 64

  def init(req, state) do
    {:cowboy_websocket, req, state,
     %{compress: true, idle_timeout: 60 * 60_000, max_frame_size: @max_frame_size}}
  end

  def websocket_init(state) do
    PubSub.subscribe(:rpc)
    {:ok, state}
  end

  def websocket_handle({:ping, message}, state) do
    {:reply, {:pong, message}, state}
  end

  def websocket_handle(:ping, state) do
    {:reply, :pong, state}
  end

  def websocket_handle({:binary, message}, state) do
    websocket_handle({:text, message}, state)
  end

  def websocket_handle({:text, message}, state) do
    with {:ok, message} <- Poison.decode(message) do
      case message do
        %{"method" => method} when method in ["eth_subscribe", "eth_unsubscribe"] ->
          {_status, response} =
            Network.Rpc.handle_jsonrpc(message, extra: {__MODULE__, :execute_rpc})

          {:reply, {:text, Poison.encode!(response)}, state}

        list when is_list(list) ->
          handle_ws_batch(message, list, state)

        %{"_json" => list} when is_list(list) ->
          handle_ws_batch(message, list, state)

        _other ->
          dispatch_async_ws_rpc(message, state)
      end
    else
      _ ->
        {:reply, {:text, Poison.encode!("what?")}, state}
    end
  end

  def execute_rpc(method, params, _opts) do
    case method do
      "eth_subscribe" ->
        case params do
          ["newHeads", %{"includeTransactions" => includeTransactions}]
          when is_boolean(includeTransactions) ->
            subscribe({:block, includeTransactions})

          ["newHeads", %{"includeTransactions" => _invalid}] ->
            {nil, 400, %{"message" => "Invalid eth_subscribe params", "code" => -32602}}

          ["newHeads" | _] ->
            subscribe({:block, false})

          ["syncing"] ->
            subscribe(:syncing)

          _ ->
            {nil, 400, %{"message" => "Invalid eth_subscribe params", "code" => -32602}}
        end

      "eth_unsubscribe" ->
        case params do
          [id] when is_binary(id) ->
            ret =
              case Process.delete({:subs, id}) do
                nil -> false
                _ -> true
              end

            {ret, 200, nil}

          _ ->
            {nil, 400, %{"message" => "Invalid eth_unsubscribe params", "code" => -32602}}
        end

      _ ->
        nil
    end
  end

  defp handle_ws_batch(message, list, state) do
    if Enum.any?(list, fn
         %{"method" => m} when m in ["eth_subscribe", "eth_unsubscribe"] -> true
         _ -> false
       end) do
      resp =
        Poison.encode!(%{
          "jsonrpc" => "2.0",
          "id" => nil,
          "error" => %{
            "message" => "Subscriptions cannot be batched",
            "code" => -32600
          }
        })

      {:reply, {:text, resp}, state}
    else
      dispatch_async_ws_rpc(message, state)
    end
  end

  defp dispatch_async_ws_rpc(message, state) do
    inflight = Process.get(:rpc_inflight, %{})

    if map_size(inflight) >= @max_inflight_rpcs do
      resp =
        Poison.encode!(%{
          "jsonrpc" => "2.0",
          "id" => if(is_map(message), do: message["id"], else: nil),
          "error" => %{"message" => "Too many concurrent requests", "code" => -32005}
        })

      {:reply, {:text, resp}, state}
    else
      pid = self()

      {_task_pid, ref} =
        spawn_monitor(fn ->
          {_status, response} =
            Network.Rpc.handle_jsonrpc(message, extra: {__MODULE__, :execute_rpc})

          send(pid, {:reply, {:text, Poison.encode!(response)}})
        end)

      Process.put(:rpc_inflight, Map.put(inflight, ref, true))
      {:ok, state}
    end
  end

  defp subscribe(what) do
    count =
      Enum.count(Process.get(), fn
        {{:subs, _id}, _val} -> true
        _ -> false
      end)

    if count >= @max_subscriptions do
      {nil, 429, %{"message" => "Too many subscriptions", "code" => -32005}}
    else
      id = Base16.encode(Random.uint63h(), false)
      Process.put({:subs, id}, what)

      # Netowrk.Rpc.result() format
      {id, 200, nil}
    end
  end

  def websocket_terminate(_terminate_reason, _arg1, _state) do
    :ok
  end

  def websocket_info({:reply, reply}, state) do
    {:reply, reply, state}
  end

  def websocket_info({:DOWN, ref, :process, _pid, _reason}, state) do
    inflight = Process.get(:rpc_inflight, %{})
    Process.put(:rpc_inflight, Map.delete(inflight, ref))
    {:ok, state}
  end

  def websocket_info(any, state) do
    case any do
      {:rpc, :block, block_hash} ->
        reply =
          Enum.filter(Process.get(), fn
            {{:subs, _id}, {:block, _includeTransactions}} -> true
            _ -> false
          end)
          |> Enum.map(fn {{:subs, id}, {:block, includeTransactions}} ->
            {block, _, _} =
              Network.Rpc.execute_rpc("eth_getBlockByHash", [block_hash, includeTransactions], [])

            {:text,
             Poison.encode!(%{
               "jsonrpc" => "2.0",
               "method" => "eth_subscription",
               "params" => %{
                 "subscription" => id,
                 "result" => Json.prepare!(block)
               }
             })}
          end)

        if reply != [] do
          {:reply, reply, state}
        else
          {:ok, state}
        end

      {:rpc, :syncing, bool} ->
        reply =
          Enum.filter(Process.get(), fn
            {{:subs, _id}, :syncing} -> true
            _ -> false
          end)
          |> Enum.map(fn {{:subs, id}, _} ->
            {:text,
             Poison.encode!(%{
               "jsonrpc" => "2.0",
               "method" => "eth_subscription",
               "params" => %{
                 "subscription" => id,
                 "result" => %{
                   "syncing" => bool,
                   "status" => %{
                     "startingBlock" => Chain.peak(),
                     "currentBlock" => Chain.peak(),
                     "highestBlock" => Chain.peak(),
                     "pulledStates" => 0,
                     "knownStates" => 0
                   }
                 }
               }
             })}
          end)

        if reply != [] do
          {:reply, reply, state}
        else
          {:ok, state}
        end

      {:EXIT, _pid, :normal} ->
        {:ok, state}

      _ ->
        Logger.info("rpc_ws:websocket_info(#{inspect(any)})", [any])
        {:ok, state}
    end
  end
end
