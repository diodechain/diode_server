rpcs = File.read!("test/data/stress.json") |> JSON.decode!()
Network.Rpc.handle_jsonrpc(rpcs, [])
