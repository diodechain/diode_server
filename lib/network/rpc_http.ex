# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Network.RpcHttp do
  use Plug.Router

  plug(
    Plug.Parsers,
    parsers: [:urlencoded, :json],
    json_decoder: Poison
  )

  plug(:match)
  plug(:dispatch)

  defp cors(conn) do
    headers = %{
      # "access-control-allow-credentials" => "true",
      "access-control-allow-origin" => "*",
      "access-control-allow-methods" => "POST, GET",
      "access-control-allow-headers" => "Content-Type, Authorization",
      # "access-control-expose-headers" => "content-type",
      "content-type" => "application/json"
    }

    conn
    |> merge_resp_headers(headers)
  end

  options "/" do
    cors(conn) |> send_resp(204, "")
  end

  options "/status" do
    cors(conn) |> send_resp(204, "")
  end

  get "/status" do
    conn = cors(conn)

    if status_authorized?(conn) do
      json_resp(conn, 200, Network.Status.summary())
    else
      json_resp(conn, 401, %{"error" => "unauthorized"})
    end
  end

  post "/" do
    conn = cors(conn)
    local = is_local(conn.remote_ip)

    user_agent =
      Enum.find_value(conn.req_headers, fn {key, value} -> if key == "user-agent", do: value end)

    strip_nonce = String.contains?(user_agent || "", "foundry")

    {status, body} =
      Network.Rpc.handle_jsonrpc(conn.body_params, private: local, strip_nonce: strip_nonce)

    json_resp(conn, status, body)
  end

  match _ do
    json_resp(conn, 404, "not found")
  end

  defp json_resp(conn, status, body) do
    send_resp(conn, status, Poison.encode!(body))
  end

  defp status_authorized?(conn) do
    case System.get_env("STATUS_TOKEN") do
      nil ->
        true

      "" ->
        true

      token ->
        is_local(conn.remote_ip) or
          case Plug.Conn.get_req_header(conn, "authorization") do
            ["Bearer " <> supplied] -> Plug.Crypto.secure_compare(supplied, token)
            _ -> false
          end
    end
  end

  defp is_local({127, 0, 0, _any}), do: true
  defp is_local(_conn), do: false
end
