# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Network.PeerHandler do
  use Network.Handler
  alias Chain.BlockCache, as: Block
  alias Object.Server, as: Server
  alias Model.KademliaSql

  # @hello 0
  # @response 1
  # @find_node 2
  # @find_value 3
  # @store 4
  # @publish 5
  @hello :hello
  @response :response
  @find_node :find_node
  @find_value :find_value
  @store :store

  @publish :publish
  @ping :ping
  @pong :pong

  @default_sync_batch_bytes 2_000_000
  @wire_zlib_level 1

  def find_node, do: @find_node
  def find_value, do: @find_value
  def store, do: @store
  def publish, do: @publish
  def ping, do: @ping
  def pong, do: @pong

  def do_init(state) do
    send_hello(
      Map.merge(state, %{
        blocks: nil,
        calls: :queue.new(),
        job: nil,
        last_publish: nil,
        last_send: nil,
        msg_count: 0,
        random_blocks: 0,
        server: nil,
        stable: false,
        start_time: System.os_time(:second)
      })
    )
  end

  defp publish_peak(state = %{last_publish: last}) do
    if Chain.peak_hash() != last do
      GenServer.cast(self(), {:rpc, [@publish, Chain.with_peak(&Block.export/1)]})
    end

    state
  end

  def ssl_options(opts) do
    Network.Server.default_ssl_options(opts)
    |> Keyword.put(:packet, 4)
  end

  # Catching any block publication and comparing to the last one
  def handle_cast(
        {:rpc, call = [@publish, %Chain.Block{} = block]},
        state = %{last_publish: last}
      ) do
    if Block.hash(block) != last do
      calls = :queue.in({call, nil}, state.calls)
      ssl_send(%{state | calls: calls, last_publish: Block.hash(block)}, call)
    else
      {:noreply, state}
    end
  end

  def handle_cast({:rpc, call}, state) do
    calls = :queue.in({call, nil}, state.calls)
    ssl_send(%{state | calls: calls}, call)
  end

  def handle_cast({:sync_done, ret}, state = %{blocks: blocks, job: job}) do
    if match?({_pid, _ref}, job) do
      {_pid, ref} = job
      Process.demonitor(ref, [:flush])
    end

    state = %{state | job: nil}

    case ret do
      :ok ->
        {:noreply, %{state | blocks: nil, random_blocks: 0}}

      :busy ->
        {:noreply, state}

      <<block_hash::binary-size(32)>> ->
        if blocks == nil or
             Chain.Block.number(blocks.peak) <=
               BlockProcess.with_block(block_hash, &Chain.Block.number/1) do
          # delete backup list on first successfull block
          {:noreply, %{state | blocks: nil, random_blocks: 0}}
        else
          # received a new block(s) in the meantime re-trigger sync
          handle_block(
            # TODO: Check raw block handling here
            Chain.Block.with_parent(blocks.peak, fn parent -> parent end),
            blocks.peak,
            state
          )
          |> case do
            {[@response, @publish, "ok"], state} ->
              {:noreply, state}

            other ->
              other
          end
        end

      err ->
        release_active_sync(self())
        log(state, "received invalid blocks: #{inspect(err)}")
        {:noreply, %{state | blocks: nil, random_blocks: 0}}
    end
  end

  def handle_cast(:stop, state) do
    log(state, "connection closed because of handshake anomaly.")
    {:stop, :normal, state}
  end

  def handle_call({:rpc, call}, from, state) do
    calls = :queue.in({call, from}, state.calls)
    ssl_send(%{state | calls: calls}, call)
  end

  defp encode(msg) do
    BertInt.encode!(msg, @wire_zlib_level)
  end

  defp decode(msg) do
    BertInt.decode!(msg)
  end

  defp send_hello(state) do
    hostname =
      Diode.get_env("HOST", fn ->
        {:ok, {addr, _port}} = :ssl.sockname(state.socket)
        :erlang.list_to_binary(:inet.ntoa(addr))
      end)

    hello = Diode.self(hostname)

    case ssl_send(state, [@hello, Object.encode!(hello), Chain.genesis_hash()]) do
      {:noreply, state} ->
        receive do
          {:ssl, _socket, msg} ->
            msg = decode(msg)

            case msg do
              [@hello, _server, _genesis_hash] ->
                handle_msg(msg, state)

              _ ->
                log(state, "expected hello message, but got #{inspect(msg)}")
                {:stop, :normal, state}
            end
        after
          3_000 ->
            log(state, "expected hello message, timeout")
            {:stop, :normal, state}
        end

      other ->
        other
    end
  end

  def handle_info({:ssl, _sock, omsg}, state) do
    msg = decode(omsg)

    # log(state, format("Received ~p bytes on ~p: ~180p", [byte_size(omsg), _sock, msg]))

    state = %{state | msg_count: state.msg_count + 1}

    # We consider this connection stable after at least 5 minutes and 10 messages
    state =
      if state.stable == false and
           state.msg_count > 10 and
           state.start_time + 300 < System.os_time(:second) do
        GenServer.cast(Kademlia, {:stable_node, state.node_id, state.server})
        %{state | stable: true}
      else
        state
      end

    case handle_msg(msg, state) do
      {reply, state} when not is_atom(reply) ->
        ssl_send(state, reply)

      other ->
        other
    end
  end

  def handle_info({:ssl_closed, info}, state) do
    log(state, "Connection closed by remote. info: #{inspect(info)}")
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state = %{job: {pid, ref}}) do
    if reason != :normal do
      log(state, "sync job exited abnormally: #{inspect(reason)}")
      release_active_sync(self())
    end

    {:noreply, %{state | job: nil}}
  end

  def handle_info(msg, state) do
    log(state, "unhandled info: #{inspect(msg)}")
    {:noreply, state}
  end

  defp handle_msg([@hello, server, genesis_hash], state) do
    genesis = Chain.genesis_hash()

    if genesis != genesis_hash do
      log(state, "wrong genesis: #{Base16.encode(genesis)}, #{Base16.encode(genesis_hash)}")
      {:stop, :normal, state}
    else
      state = publish_peak(state)

      if Map.has_key?(state, :peer_port) do
        {:noreply, state}
      else
        server = Object.decode!(server)
        id = Wallet.address!(state.node_id)
        ^id = Object.key(server)

        port = Server.peer_port(server)

        log(state, "hello from: #{Wallet.printable(state.node_id)}")
        state = Map.put(state, :peer_port, port)
        GenServer.cast(Kademlia, {:register_node, state.node_id, server})
        {:noreply, %{state | server: server}}
      end
    end
  end

  defp handle_msg([@find_node, id], state) do
    nodes =
      Kademlia.find_node_lookup(id)
      |> Enum.filter(fn node -> not KBuckets.is_self(node) end)
      |> map_network_items()

    {[@response, @find_node | nodes], state}
  end

  defp handle_msg([@find_value, id], state) do
    reply =
      case KademliaSql.object(id) do
        nil ->
          nodes =
            Kademlia.find_node_lookup(id)
            |> Enum.filter(fn node -> not KBuckets.is_self(node) end)
            |> map_network_items()

          [@response, @find_node | nodes]

        value ->
          [@response, @find_value, value]
      end

    {reply, state}
  end

  defp handle_msg([@store, key, value], state) do
    # Checks are made within KademliaSql
    KademliaSql.maybe_update_object(key, value)
    {[@response, @store, "ok"], state}
  end

  defp handle_msg([@ping], state) do
    {[@response, @ping, @pong], state}
  end

  defp handle_msg([@pong], state) do
    {[@response, @pong, @ping], state}
  end

  defp handle_msg([@publish, %Chain.Transaction{} = tx], state) do
    within_gap? =
      Chain.Transaction.valid?(tx) and
        Chain.Transaction.valid_chain_id?(tx) and
        Chain.with_peak_state(fn peak_state -> Chain.Pool.within_nonce_gap?(tx, peak_state) end)

    if within_gap? do
      case Chain.Pool.add_transaction(tx) do
        {:error, _reason} -> {[@response, @publish, "error"], state}
        _tx -> {[@response, @publish, "ok"], state}
      end
    else
      {[@response, @publish, "error"], state}
    end
  end

  defp handle_msg([@publish, blocks], state) when is_list(blocks) do
    # Only one peer drives full-throttle catch-up sync at a time; never sleep
    # inside the PeerHandler GenServer (that freezes heartbeats and RPCs).
    active? =
      case state.blocks do
        %{peak: peak, oldest: oldest} ->
          len = Block.number(peak) - Block.number(oldest)

          if Chain.is_active_sync(len > 10) do
            if len > 10 do
              log(
                state,
                "Downloading block #{Block.number(oldest)}/#{Block.number(peak)} (#{len})"
              )
            end

            true
          else
            false
          end

        nil ->
          true
      end

    if not active? do
      {[@response, @publish, "ok"], state}
    else
      # Actual syncing
      prev_oldest = get_in(state, [:blocks, :oldest])

      Enum.reduce_while(blocks, {"ok", state, false}, fn block, {_, state, last_valid_known?} ->
        case handle_msg([@publish, block], state) do
          {response, state} ->
            known? =
              if is_struct(block, Chain.Block) and
                   Chain.Block.miner_signature_valid?(block) and
                   not Chain.block_by_hash?(Chain.Block.hash(block)) do
                Chain.block_by_hash?(Chain.Block.parent_hash(block))
              else
                last_valid_known?
              end

            {:cont, {response, state, known?}}

          other ->
            {:halt, other}
        end
      end)
      |> case do
        {response, state, last_valid_known?} ->
          cond do
            state.blocks == nil or state.blocks.oldest == prev_oldest ->
              {[@response, @publish, "ok"], state}

            match?([@response, @publish, "missing_parent", _], response) or state.job != nil or
                last_valid_known? ->
              {response, state}

            not Chain.block_by_hash?(Block.parent_hash(state.blocks.oldest)) ->
              # Ensure progress continues even if the tail block in the batch was
              # already known or rejected by miner_signature_valid?.
              {[@response, @publish, "missing_parent", Block.parent_hash(state.blocks.oldest)],
               state}

            true ->
              {response, state}
          end

        other ->
          other
      end
    end
  end

  defp handle_msg([@publish, %Chain.Block{} = block], state) do
    block = Block.export(block)

    if Chain.Block.miner_signature_valid?(block) do
      case Chain.block_by_hash?(Chain.Block.hash(block)) do
        false ->
          handle_block(Block.with_parent(block, fn parent -> parent end), block, state)

        true ->
          # log(state, "Chain.add_block: Skipping existing block #{Block.printable(block)}")
          {[@response, @publish, "ok"], state}
      end
    else
      log(state, "rejecting sync block: #{Chain.Block.sync_wire_reject_reason(block)}")
      {[@response, @publish, "ok"], state}
    end
  end

  defp handle_msg([@response, @publish, "missing_parent", parent_hash], state) do
    case :queue.out(state.calls) do
      {:empty, _rest} ->
        log(state, "ignoring unsolicited missing_parent response")
        {:noreply, state}

      {{:value, call}, rest} ->
        parents = build_sync_batch(Chain.blocks(parent_hash), sync_batch_bytes())

        case parents do
          [] ->
            # Responding to initial call, removing it from the stack
            # e.g. from kademlia.ex `GenServer.cast(pid, {:rpc, msg})`
            err = :io_lib.format("missing_parent ~p but there is no such parent", [parent_hash])
            :io.format("~s~n", [err])
            respond(state, err)

          _other ->
            # Re-queue at the tail to match the strictly FIFO TLS wire protocol:
            # any entries remaining in `rest` were already sent before `parents`.
            calls = :queue.in(call, rest)
            ssl_send(%{state | calls: calls}, [@publish, parents])
        end
    end
  end

  defp handle_msg([@response, @find_value, value], state) do
    respond(state, {:value, value})
  end

  defp handle_msg([@response, @publish, "ok"], state) do
    state = publish_peak(state)
    respond(state, ["ok"])
  end

  defp handle_msg([@response, _cmd | rest], state) do
    respond(state, rest)
  end

  defp handle_msg(msg, state) do
    log(state, "Unhandled: #{inspect(msg)}")
    {:noreply, state}
  end

  @doc false
  def build_sync_batch(blocks, max_bytes \\ @default_sync_batch_bytes) do
    {parents, _bytes} =
      Enum.reduce_while(blocks, {[], 0}, fn block, {acc, size} ->
        block = Block.export(block)

        if Chain.Block.miner_signature_valid?(block) do
          block_bytes = :erlang.external_size(block)

          if acc != [] and size + block_bytes > max_bytes do
            {:halt, {acc, size}}
          else
            {:cont, {[block | acc], size + block_bytes}}
          end
        else
          {:cont, {acc, size}}
        end
      end)

    Enum.reverse(parents)
  end

  defp sync_batch_bytes() do
    Diode.get_env_int("SYNC_BATCH_BYTES", @default_sync_batch_bytes)
  end

  # Block is based on unknown predecessor
  # keep block in block backup list
  defp handle_block(nil, block = %Chain.Block{}, state = %{blocks: blocks}) do
    case blocks do
      nil ->
        parent = Model.SyncSql.search_parent(block)
        Stages.probable_peak(Block.number(block))
        {0, %{peak: block, oldest: parent}}

      %{peak: peak, oldest: oldest} ->
        if Block.number(oldest) <= Block.number(block) and
             Block.number(block) <= Block.number(peak) do
          {0, blocks}
        else
          parent = Model.SyncSql.search_parent(block)

          if Block.number(oldest) > Block.number(parent) do
            {0, %{blocks | oldest: parent}}
          else
            # this happens when there is a new top block created on the remote side
            if Block.parent_hash(block) == Block.hash(peak) do
              {0, %{blocks | peak: block}}
            else
              # is this a randomly broadcasted block or a chain re-org?
              # assuming reorg after n blocks
              if state.random_blocks < 100 do
                log(state, "ignoring wrong ordered block [#{state.random_blocks + 1}]")
                {state.random_blocks + 1, blocks}
              else
                log(
                  state,
                  "restarting sync because of random blocks [#{state.random_blocks + 1}]"
                )

                {:error, :too_many_random_blocks}
              end
            end
          end
        end
    end
    |> case do
      {:error, reason} ->
        {:stop, {:sync_error, reason}, state}

      {random_blocks, blocks} ->
        # if a search_parent() returns a known block we start the syncs
        if Chain.block_by_hash?(Chain.Block.parent_hash(blocks.oldest)) do
          do_handle_block(
            blocks.oldest,
            %{state | blocks: blocks, random_blocks: random_blocks}
          )

          # otherwise keep asking for more blocks
        else
          {[@response, @publish, "missing_parent", Block.parent_hash(blocks.oldest)],
           %{state | blocks: blocks, random_blocks: random_blocks}}
        end
    end
  end

  defp handle_block(parent, block, state) when parent != nil do
    do_handle_block(block, state)
  end

  defp do_handle_block(block, state = %{job: job}) do
    if Chain.is_active_sync(true) and Process.whereis(:active_sync_job) == nil and job == nil do
      me = self()
      blocks = state.blocks

      job =
        spawn_monitor(fn ->
          ret =
            if register_active_sync_job() do
              try do
                count = Model.SyncSql.count(blocks)
                validate_fast? = count > 100
                log(state, "Importing #{count} blocks fastmode=#{validate_fast?}")

                Stream.concat([block], Model.SyncSql.resolve(blocks))
                |> Chain.import_blocks(validate_fast?)
              catch
                kind, reason ->
                  unregister_active_sync_job()
                  release_active_sync(me)
                  {:error, {kind, reason}}
              after
                unregister_active_sync_job()
              end
            else
              :busy
            end

          GenServer.cast(me, {:sync_done, ret})
        end)

      {[@response, @publish, "ok"], %{state | job: job}}
    else
      {[@response, @publish, "ok"], state}
    end
  end

  defp register_active_sync_job() do
    Process.register(self(), :active_sync_job)
    true
  rescue
    ArgumentError -> false
  end

  defp unregister_active_sync_job() do
    if Process.whereis(:active_sync_job) == self() do
      try do
        Process.unregister(:active_sync_job)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  defp release_active_sync(owner_pid) do
    if Process.whereis(:active_sync) == owner_pid and Process.whereis(:active_sync_job) == nil do
      try do
        Process.unregister(:active_sync)
      rescue
        ArgumentError -> :ok
      end

      PubSub.publish(:rpc, {:rpc, :syncing, false})
    end
  end

  defp respond(state, msg) do
    case :queue.out(state.calls) do
      {{:value, {_call, from}}, calls} ->
        if from != nil do
          :ok = GenServer.reply(from, msg)
        end

        {:noreply, %{state | calls: calls}}

      {:empty, _calls} ->
        log(state, "ignoring unsolicited response: #{inspect(msg)}")
        {:noreply, state}
    end
  end

  defp ssl_send(state = %{socket: socket, last_send: prev}, data) do
    raw = encode(data)

    case :ssl.send(socket, raw) do
      :ok ->
        {:noreply, %{state | last_send: data}}

      {:error, reason} ->
        :io.format("connection dropped for ~p last message I sent was: ~180p", [reason, prev])
        {:stop, :normal, state}
    end
  end

  def on_nodeid(nil) do
    :ok
  end

  def on_nodeid(node) do
    OnCrash.call(fn reason ->
      :io.format("Node ~p down for: ~180p~n", [Wallet.printable(node), reason])
      GenServer.cast(Kademlia, {:failed_node, node})
    end)
  end

  defp map_network_items(items) do
    Enum.map(items, &map_network_item/1)
  end

  defp map_network_item(
         item = %KBuckets.Item{
           last_connected: last_seen,
           node_id: node_id
         }
       ) do
    %{
      __struct__: KBuckets.Item,
      last_seen: last_seen,
      node_id: node_id,
      object: KBuckets.object(item),
      retries: 0
    }
  end
end
