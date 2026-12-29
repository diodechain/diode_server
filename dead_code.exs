[
  otp_app: Diode,
  max_score: 0,
  max_test_only: 35,
  ignore: [
    # Mix tasks are invoked by task name rather than direct Elixir calls
    "path:lib/mix/tasks/**"
  ],
  module_callbacks: [
    # ChainDefinition modules are selected dynamically via CHAINDEF env var
    {"ChainDefinition.",
     [
       genesis_accounts: 0,
       genesis_miner: 0,
       genesis_pre_hash: 0,
       genesis_storage: 0,
       genesis_timestamp: 0,
       genesis_transactions: 1,
       hardforks: 1,
       network: 1
     ]}
  ],
  entry_points: [
    # Invoked via @on_load :load_nifs
    {CMerkleTree, :load_nifs, 0},
    # Dynamic JSON-RPC namespace dispatch
    {Network.Rpc, :execute_dev, 3},
    {Network.Rpc, :execute_dio, 3},
    {Network.Rpc, :execute_private, 3},
    {Network.Rpc, :execute_std, 3},
    # Optional Cowboy websocket callback
    {Network.RpcWs, :websocket_terminate, 3},
    # Interactive benchmark helpers invoked from scripts/evmbench.exs
    {Bench, :create_contract, 2},
    {Bench, :increment, 1},
    # Interactive iex shell helpers documented in guides/running_your_miner.md
    {Shell, :_, :_},
    # Runtime debug / manual ops helpers
    {Diode, :trace, 1},
    {Model.ChainSql, :recompress_blocks, 2}
  ]
]
