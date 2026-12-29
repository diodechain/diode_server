# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Chain do
  alias Chain.BlockCache, as: Block
  alias Chain.Transaction
  alias Model.ChainSql
  require Logger
  use GenServer

  @dialyzer [
    {:nowarn_function, reset_state: 0},
    {:nowarn_function, genesis_state: 0},
    {:nowarn_function, genesis: 0}
  ]
  defstruct peak_hash: nil, peak_num: nil, by_hash: %{}, states: %{}

  @type t :: %Chain{
          peak_hash: binary(),
          peak_num: integer(),
          by_hash: %{binary() => Chain.Block.t()} | nil,
          states: map()
        }

  @spec start_link(any()) :: :ignore | {:error, any()} | {:ok, pid()}
  def start_link(ets_extra) do
    case GenServer.start_link(__MODULE__, ets_extra, name: __MODULE__, hibernate_after: 5_000) do
      {:ok, pid} ->
        Diode.puts("====== Chain    ======")
        Diode.puts("Peak  Block: #{with_peak(&Block.printable/1)}")
        Chain.BlockCache.warmup()
        Diode.puts("Final Block: #{with_final(&Block.printable/1)}")
        Diode.puts("")

        {:ok, pid}

      error ->
        error
    end
  end

  @spec init(any()) :: {:ok, Chain.t()}
  def init(ets_extra) do
    _create(ets_extra)
    BlockProcess.start_link()
    OnCrash.call(&on_crash/1)
    {:ok, load_blocks()}
  end

  @spec on_crash(any()) :: no_return()
  def on_crash(reason) do
    Logger.error("Chain exited with reason #{inspect(reason)}. Halting system")
    Process.sleep(5000)
    System.halt(1)
  end

  def window_size() do
    100
  end

  def genesis_hash() do
    case :persistent_term.get(:genesis_hash, nil) do
      nil ->
        hash = BlockProcess.with_block(0, &Block.hash/1)
        :persistent_term.put(:genesis_hash, hash)
        hash

      hash ->
        hash
    end
  end

  def sync() do
    call(fn state, _from -> {:reply, :ok, state} end)
  end

  @doc "Function for unit tests, replaces the current state"
  def set_state(state) do
    call(fn _state, _from ->
      {:reply, :ok, seed(state)}
    end)

    Chain.Worker.update_sync()
    :ok
  end

  @doc "Function for unit tests, resets state to genesis state"
  def reset_state() do
    set_state(genesis_state())
    Chain.BlockCache.reset()
  end

  def state() do
    state = call(fn state, _from -> {:reply, state, state} end)

    by_hash =
      Enum.map(blocks(state.peak_hash), fn block ->
        {Block.hash(block), Block.ensure_state(block)}
      end)
      |> Map.new()

    %{state | by_hash: by_hash}
  end

  defp call(fun, timeout \\ 25000) do
    GenServer.call(__MODULE__, {:call, fun}, timeout)
  end

  @doc "Gaslimit for block validation and estimation"
  def gas_limit() do
    20_000_000
  end

  @doc "GasPrice for block validation and estimation"
  def gas_price() do
    0
  end

  @spec average_transaction_gas() :: 200_000
  def average_transaction_gas() do
    200_000
  end

  def blocktime_goal() do
    15
  end

  def epoch_length() do
    if Diode.dev_mode?() do
      4
    else
      40320
    end
  end

  def with_final(fun) do
    final = with_peak(&Block.last_final/1)
    # Block.last_final(peak_hash())
    BlockProcess.with_block(final, fun)
  end

  @spec peak_hash() :: binary()
  def peak_hash() do
    call(fn state, _from -> {:reply, state.peak_hash, state} end)
  end

  @spec peak() :: integer()
  def peak() do
    call(fn state, _from -> {:reply, state.peak_num, state} end)
  end

  def with_peak(fun) do
    BlockProcess.with_block(peak(), fun)
  end

  def with_peak_state(fun) do
    BlockProcess.with_state(peak(), fun)
  end

  @spec blockhash(number()) :: binary() | nil
  def blockhash(n) do
    ets_lookup_hash(n)
  end

  @doc """
    Checks for existance of the given block. This is faster
    than using block_by_hash() as it can be fullfilled with
    a single ets lookoup and no need to ever fetch the full
    block.
  """
  @spec block_by_hash?(any()) :: boolean()
  def block_by_hash?(nil) do
    false
  end

  def block_by_hash?(hash) do
    case ets_lookup(hash) do
      nil -> false
      _ -> true
    end
  end

  def blocknumber(hash) do
    case ets_lookup(hash) do
      nil -> nil
      true -> BlockProcess.with_block(hash, &Block.number/1)
      nr when is_integer(nr) -> nr
    end
  end

  # returns all blocks from the given hash
  @spec blocks(Chain.Block.t() | binary()) :: Enumerable.t()
  def blocks(block_or_hash) do
    Stream.unfold([block_or_hash], fn
      [] ->
        nil

      [hash] when is_binary(hash) ->
        case ChainSql.blocks_by_hash(hash, 100) do
          [] -> nil
          [block | rest] -> {block, rest}
        end

      [block] ->
        case ChainSql.blocks_by_hash(Block.hash(block), 100) do
          [] -> nil
          [block | rest] -> {block, rest}
        end

      [block | rest] ->
        {block, rest}
    end)
  end

  @spec load_blocks() :: Chain.t()
  defp load_blocks() do
    case ChainSql.peak_block() do
      nil ->
        genesis_state() |> seed()

      _block ->
        ets_prefetch()
        block = ChainSql.peak_block()

        block =
          if not Chain.Block.maybe_repair_block(block) do
            # Do not call state(block) here — peak may have corrupt deltas and would raise
            # before find_last_good_block/1 can run.
            Logger.error(
              "Peak block #{Block.number(block)} could not be repaired; rewinding to last good block number"
            )

            good = find_last_good_block(Block.number(block))
            block = ChainSql.block(good)

            Logger.info(
              "Setting #{good} (#{Base16.encode(Block.hash(block))}) as last consistent block"
            )

            ChainSql.put_peak(Block.hash(block))
            # Need to clear alt blocks (number is null) so they are not reloaded
            # again during re-sync and cause an inconsistency loop
            ChainSql.clear_alt_blocks()
            # Drop jump-state LRU so delta replay after rewind does not reuse bad cache lines.
            ChainSql.reset_jump_state_cache()
            ets_prefetch()
            block
          else
            block
          end

        %Chain{peak_hash: Block.hash(block), peak_num: Block.number(block), by_hash: nil}
    end
  end

  defp find_last_good_block(number, step \\ 1) do
    number = number - step

    if number < 1 do
      Logger.error(
        "Corruption recovery: no consistent block found when rewinding from peak (went below block 1)"
      )

      raise "chain state corruption: no consistent block found when rewinding from peak"
    end

    block = ChainSql.block(number)

    if Chain.Block.maybe_repair_block(block) do
      Logger.info("Previous block #{number} is consistent done")
      number
    else
      Logger.warning("Previous block #{number} is inconsistent")
      find_last_good_block(number, step)
    end
  end

  defp seed(state) do
    ChainSql.truncate_blocks()

    Map.values(state.by_hash)
    |> Enum.each(fn block ->
      ChainSql.put_block(block)
    end)

    ets_prefetch()
    peak = ChainSql.peak_block()
    :persistent_term.put(:epoch, Block.epoch(peak))
    %Chain{peak_hash: Block.hash(peak), peak_num: Block.number(peak), by_hash: nil}
  end

  defp genesis_state() do
    {gen, parent} = genesis()
    hash = Block.hash(gen)
    phash = Block.hash(parent)

    %Chain{
      peak_hash: hash,
      peak_num: Block.number(gen),
      by_hash: %{hash => gen, phash => parent},
      states: %{}
    }
  end

  @spec add_block(binary(), boolean(), boolean()) :: :added | :stored
  def add_block(block_hash, relay \\ true, async \\ false) do
    [block_hash, parent_hash, number] =
      BlockProcess.fetch(block_hash, [:hash, :parent_hash, :number])

    cond do
      number < 1 ->
        Logger.info("Chain.add_block: Rejected invalid genesis block")
        :rejected

      true ->
        if async == false do
          ret =
            GenServer.call(__MODULE__, {:add_block, block_hash, parent_hash, relay}, :infinity)

          if ret == :added do
            Chain.Worker.update()
          end

          ret
        else
          GenServer.cast(__MODULE__, {:add_block, block_hash, parent_hash, relay})
          :unknown
        end
    end
  end

  def handle_cast({:add_block, block_hash, parent_hash, relay}, state) do
    {:reply, _reply, state} =
      handle_call({:add_block, block_hash, parent_hash, relay}, nil, state)

    {:noreply, state}
  end

  def handle_call(
        {:add_block, block_hash, parent_hash, relay},
        _from,
        state = %Chain{
          peak_hash: peak_hash
        }
      ) do
    Stats.tc(:addblock, fn ->
      [peak_info, peak_total_difficulty] =
        BlockProcess.fetch(peak_hash, [:printable, :total_difficulty])

      [info, total_difficulty] = BlockProcess.fetch(block_hash, [:printable, :total_difficulty])

      cond do
        peak_hash != parent_hash and total_difficulty <= peak_total_difficulty ->
          Logger.info("Chain.add_block: Extended   alt #{info} | (@#{peak_info}")
          {:reply, :stored, state}

        true ->
          # Update the state
          [number, epoch] = BlockProcess.fetch(block_hash, [:number, :epoch])

          if peak_hash == parent_hash do
            Logger.info("Chain.add_block: Extending main #{info}")

            Stats.incr(:block_cnt)
            ChainSql.put_block_number(block_hash)
            ets_add_placeholder(block_hash, number)
          else
            Logger.info("Chain.add_block: Replacing main #{info}")
            Logger.info("Old Peak: #{peak_info}: #{total_difficulty} > #{peak_total_difficulty}")

            # Recursively makes a new branch normative
            ChainSql.put_peak(block_hash)
            ets_apply_reorg(block_hash, number, state.peak_num)
          end

          state = %{state | peak_hash: block_hash, peak_num: number}
          :persistent_term.put(:epoch, epoch)

          # Printing some debug output per transaction
          if Diode.dev_mode?() do
            BlockProcess.with_block(block_hash, &print_transactions/1)
          end

          # Remove all transactions that have been processed in this block
          # from the outstanding local transaction pool
          BlockProcess.with_block(block_hash, &Chain.Pool.remove_transactions/1)

          # Let the ticketstore know the new block
          PubSub.publish(:rpc, {:rpc, :block, block_hash})

          if relay do
            [export, miner] = BlockProcess.fetch(block_hash, [:export, :miner])

            if Wallet.equal?(miner, Diode.miner()) do
              Kademlia.broadcast(export)
            else
              Kademlia.relay(export)
            end
          end

          {:reply, :added, state}
      end
    end)
  end

  def handle_call(
        {:add_block_bulk, block_hash, parent_hash},
        _from,
        state = %Chain{peak_hash: peak_hash}
      ) do
    [peak_total_difficulty] = BlockProcess.fetch(peak_hash, [:total_difficulty])

    [total_difficulty, number, epoch] =
      BlockProcess.fetch(block_hash, [:total_difficulty, :number, :epoch])

    if peak_hash != parent_hash and total_difficulty <= peak_total_difficulty do
      {:reply, :stored, state}
    else
      if peak_hash == parent_hash do
        Stats.incr(:block_cnt)
        ChainSql.put_block_number(block_hash)
        ets_add_placeholder(block_hash, number)
      else
        ChainSql.put_peak(block_hash)
        ets_apply_reorg(block_hash, number, state.peak_num)
      end

      :persistent_term.put(:epoch, epoch)
      {:reply, :added, %{state | peak_hash: block_hash, peak_num: number}}
    end
  end

  def handle_call({:call, fun}, from, state) when is_function(fun) do
    fun.(state, from)
  end

  defp decode_blocks("") do
    []
  end

  defp decode_blocks(<<size::unsigned-size(32), block::binary-size(size), rest::binary>>) do
    [BertInt.decode!(block)] ++ decode_blocks(rest)
  end

  def import_blocks(filename, validate_fast? \\ false)

  def import_blocks(filename, validate_fast?) when is_binary(filename) do
    File.read!(filename)
    |> decode_blocks()
    |> import_blocks(validate_fast?)
  end

  def import_blocks(blocks, validate_fast?) do
    peak_hash = peak_hash()

    Stream.drop_while(blocks, fn block ->
      hash = Block.hash(block)
      normative_block?(hash) or (block_by_hash?(hash) and Block.parent_hash(block) != peak_hash)
    end)
    |> do_import_blocks(validate_fast?)
  end

  defp do_import_blocks(blocks, validate_fast?) do
    # replay block backup list
    {lastblock, last_added, added_tx_hashes, _count} =
      Enum.reduce_while(
        blocks,
        {:ok, nil, [], 0},
        &do_import_blocks_reduce(&1, validate_fast?, &2)
      )

    if last_added != nil do
      if added_tx_hashes != [] do
        Chain.Pool.remove_transactions(added_tx_hashes)
      end

      PubSub.publish(:rpc, {:rpc, :block, last_added})
      GenServer.cast(Chain.Worker, :update)
    end

    finish_sync()
    lastblock
  end

  defp do_import_blocks_reduce(
         nil,
         validate_fast?,
         {status, last_added, added_tx_hashes, count}
       ) do
    _ = validate_fast?
    Logger.warning("Chain.import_blocks: skipping nil entry in block stream (count=#{count})")
    {:cont, {status, last_added, added_tx_hashes, count}}
  end

  defp do_import_blocks_reduce(
         nextblock,
         validate_fast?,
         {_status, last_added, added_tx_hashes, count}
       ) do
    added_tx_hashes =
      if count > 0 and rem(count, 500) == 0 do
        if added_tx_hashes != [] do
          Chain.Pool.remove_transactions(added_tx_hashes)
        end

        :erlang.garbage_collect()
        []
      else
        added_tx_hashes
      end

    block_hash = Block.hash(nextblock)
    current_peak = last_added || peak_hash()

    cond do
      normative_block?(block_hash) ->
        {:cont, {block_hash, last_added, added_tx_hashes, count + 1}}

      block_by_hash?(block_hash) and Block.parent_hash(nextblock) != current_peak ->
        {:cont, {block_hash, last_added, added_tx_hashes, count + 1}}

      block_by_hash?(block_hash) ->
        case add_block_bulk(block_hash, Block.parent_hash(nextblock)) do
          :added ->
            tx_hashes =
              Enum.reduce(
                Block.transactions(nextblock),
                added_tx_hashes,
                &[Transaction.hash(&1) | &2]
              )

            {:cont, {block_hash, block_hash, tx_hashes, count + 1}}

          :stored ->
            {:cont, {block_hash, last_added, added_tx_hashes, count + 1}}
        end

      true ->
        validate_fast? =
          validate_fast? and count > 10 and rem(Block.number(nextblock), 100) != 0

        Stats.tc(:vldt, fn -> Block.validate(nextblock, validate_fast?) end)
        |> case do
          %Chain.Block{} = block ->
            case import_blocks_resolve_hash(block, nextblock) do
              <<h::binary-size(32)>> ->
                case add_block_bulk(h, Block.parent_hash(block)) do
                  :added ->
                    tx_hashes =
                      Enum.reduce(
                        Block.transactions(block),
                        added_tx_hashes,
                        &[Transaction.hash(&1) | &2]
                      )

                    {:cont, {h, h, tx_hashes, count + 1}}

                  :stored ->
                    {:cont, {h, last_added, added_tx_hashes, count + 1}}
                end

              nil ->
                Logger.error(
                  "Chain.import_blocks: missing block_hash after validate (number=#{Block.number(nextblock)})"
                )

                {:halt, {{:missing_block_hash, block}, last_added, added_tx_hashes, count}}
            end

          nonblock ->
            :io.format("Chain.import_blocks(2): Failed with ~p on: ~p~n", [
              nonblock,
              Block.printable(nextblock)
            ])

            {:halt, {nonblock, last_added, added_tx_hashes, count}}
        end
    end
  end

  defp add_block_bulk(block_hash, parent_hash) do
    GenServer.call(__MODULE__, {:add_block_bulk, block_hash, parent_hash}, :infinity)
  end

  # Fast validation (validate(..., true)) uses finalize_header(..., true) which does not
  # assign header.block_hash; use the wire/imported block hash when present.
  defp import_blocks_resolve_hash(%Chain.Block{} = validated, original) do
    case Block.hash(validated) do
      <<h::binary-size(32)>> ->
        h

      nil ->
        case Block.hash(original) do
          <<h::binary-size(32)>> -> h
          nil -> nil
        end
    end
  end

  def is_active_sync(register \\ false) do
    me = self()

    case Process.whereis(:active_sync) do
      nil ->
        if register do
          Process.register(self(), :active_sync)
          PubSub.publish(:rpc, {:rpc, :syncing, true})
        end

        true

      ^me ->
        true

      other ->
        if Process.whereis(:active_sync_job) == nil and
             Process.info(other, :current_function) ==
               {:current_function, {:erlang, :hibernate, 3}} do
          Process.unregister(:active_sync)

          if register do
            Process.register(self(), :active_sync)
            PubSub.publish(:rpc, {:rpc, :syncing, true})
          end

          true
        else
          false
        end
    end
  end

  defp finish_sync() do
    if Process.whereis(:active_sync) != nil, do: Process.unregister(:active_sync)
    PubSub.publish(:rpc, {:rpc, :syncing, false})

    spawn(fn ->
      Model.SyncSql.clean_before(Chain.peak())
      Model.SyncSql.free_space()
    end)
  end

  def print_transactions(block) do
    for {tx, rcpt} <- Enum.zip([Block.transactions(block), Block.receipts(block)]) do
      status =
        case rcpt.msg do
          :evmc_revert -> ABI.decode_revert(rcpt.evmout)
          _ -> {rcpt.msg, rcpt.evmout}
        end

      Transaction.print(tx)
      IO.puts("\tStatus:      #{inspect(status)}")
    end

    IO.puts("")
  end

  def store_file(filename, term, overwrite \\ false) do
    if overwrite or not File.exists?(filename) do
      content = BertInt.encode!(term)

      with :ok <- File.mkdir_p(Path.dirname(filename)) do
        tmp = "#{filename}.#{:erlang.phash2(self())}"
        File.write!(tmp, content)
        File.rename!(tmp, filename)
      end
    end

    term
  end

  def load_file(filename, default \\ nil) do
    case File.read(filename) do
      {:ok, content} ->
        BertInt.decode!(content)

      {:error, _} ->
        case default do
          fun when is_function(fun) -> fun.()
          _ -> default
        end
    end
  end

  defp genesis() do
    {Chain.GenesisFactory.testnet(), Chain.GenesisFactory.testnet_parent()}
  end

  #######################
  # ETS CACHE FUNCTIONS
  #######################
  @default_cache_size 50_000
  @default_alt_cache_size 1_000

  def cache_size() do
    case :persistent_term.get({__MODULE__, :cache_size}, nil) do
      size when is_integer(size) and size > 0 ->
        size

      _ ->
        configured_cache_size()
    end
  end

  defp configured_cache_size() do
    case Diode.get_env_int("CHAIN_CACHE_SIZE", @default_cache_size) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_cache_size
    end
  end

  defp ets_prefetch() do
    _clear()

    Diode.start_subwork("preloading hashes", fn ->
      _ =
        ChainSql.recent_block_hashes(cache_size())
        |> Enum.reverse()
        |> Enum.reduce_while(nil, fn
          [parent: parent, hash: hash, number: number], prev ->
            if prev != nil and prev != parent do
              Diode.puts(
                "fixing inconsistent block #{number} #{Base16.encode(prev)} != #{Base16.encode(parent)} "
              )

              ChainSql.put_peak(prev)
              {:halt, prev}
            else
              ets_add_placeholder(hash, number)
              {:cont, hash}
            end
        end)
    end)
  end

  defp ets_apply_reorg(new_hash, new_num, old_peak_num) do
    min_num = max(0, new_num - cache_size() + 1)

    cond do
      old_peak_num < min_num ->
        # Disjoint hot window: wipe all stale branch entries and refill only the new window.
        :ets.delete_all_objects(__MODULE__)
        ets_refetch(new_hash, new_num, min_num)

      old_peak_num - new_num > cache_size() ->
        # Much shorter winning fork: full clear is cheaper than sweeping a huge tail.
        :ets.delete_all_objects(__MODULE__)
        ets_refetch(new_hash, new_num, min_num)

      true ->
        # Shallow reorg: delete any heights strictly above new_num, then walk back only
        # until meeting the common ancestor already present in Chain ETS.
        if new_num < old_peak_num do
          for h <- (new_num + 1)..old_peak_num do
            case _lookup(h) do
              [{^h, old_hash}] ->
                :ets.delete(__MODULE__, h)
                :ets.delete(__MODULE__, old_hash)

              [] ->
                :ok
            end
          end
        end

        ets_refetch(new_hash, new_num, min_num)
    end
  end

  # Just fetching blocks of a newly adopted chain branch within the hot window
  defp ets_refetch(nil, _number, _min_num), do: :ok
  defp ets_refetch(_block_hash, number, min_num) when number < min_num, do: :ok

  defp ets_refetch(block_hash, number, min_num) do
    case do_ets_lookup(number) do
      [{^number, ^block_hash}] ->
        :ok

      other ->
        Logger.debug("ets_refetch(#{number}) -> #{inspect(other)}")
        ets_add_placeholder(block_hash, number)
        [parent_hash] = BlockProcess.fetch(block_hash, [:parent_hash])
        ets_refetch(parent_hash, number - 1, min_num)
    end
  end

  def ets_add_alt(block) do
    hash = Block.hash(block)

    if not :ets.member(__MODULE__, hash) do
      maybe_trim_alt_cache()
      :ets.insert(__MODULE__.Alt, {hash, true})
    end
  end

  defp maybe_trim_alt_cache() do
    if :ets.info(__MODULE__.Alt, :size) > @default_alt_cache_size do
      :ets.delete_all_objects(__MODULE__.Alt)
    end
  end

  defp ets_add_placeholder(hash, number) do
    case _lookup(number) do
      [{^number, old_hash}] when old_hash != hash ->
        :ets.delete(__MODULE__, old_hash)

      _ ->
        :ok
    end

    # Insert into Chain before deleting from Chain.Alt to avoid a double-miss gap.
    _insert2(hash, number)
    :ets.delete(__MODULE__.Alt, hash)
    evict = number - cache_size()

    if evict >= 0 do
      case _lookup(evict) do
        [{^evict, old_hash}] ->
          :ets.delete(__MODULE__, evict)
          :ets.delete(__MODULE__, old_hash)

        [] ->
          :ok
      end
    end
  end

  defp ets_lookup_hash(number) when is_integer(number) do
    case do_ets_lookup(number) do
      [{^number, block_hash}] ->
        block_hash

      [] ->
        case ChainSql.Writer.peek_number(number) do
          nil -> ChainSql.block_hash_by_number(number)
          hash -> hash
        end
    end
  end

  defp normative_block?(nil), do: false
  defp normative_block?(hash) when is_binary(hash), do: is_integer(ets_lookup(hash))

  defp ets_lookup(hash) when is_binary(hash) do
    case do_ets_lookup(hash) do
      [{^hash, num_or_true}] ->
        num_or_true

      [] ->
        case :ets.lookup(__MODULE__.Alt, hash) do
          [{^hash, true}] ->
            true

          [] ->
            case ChainSql.Writer.peek(hash) do
              nil -> ChainSql.block_number_by_hash(hash)
              _block -> true
            end
        end
    end
  end

  defp do_ets_lookup(number) do
    _lookup(number)
  end

  defp _create(ets_extra) do
    :persistent_term.put({__MODULE__, :cache_size}, configured_cache_size())

    __MODULE__ =
      :ets.new(__MODULE__, [:named_table, :public, {:read_concurrency, true}] ++ ets_extra)

    :ets.new(__MODULE__.Alt, [:named_table, :public, {:read_concurrency, true}] ++ ets_extra)
  end

  defp _lookup(number), do: :ets.lookup(__MODULE__, number)
  defp _insert2(key, value), do: :ets.insert(__MODULE__, [{key, value}, {value, key}])

  defp _clear() do
    :ets.delete_all_objects(__MODULE__)
    :ets.delete_all_objects(__MODULE__.Alt)
  end
end
