# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Model.ChainSql do
  alias Model.{Ets, Sql, ChainSql.Writer}
  alias Chain.{Block, Transaction}
  require Logger

  import Model.Sql
  # esqlite doesn't support :infinity
  @infinity 300_000_000

  # :timer.tc + Chain.State paths: Dialyzer no_return noise.
  @dialyzer [
    {:nowarn_function, state: 1},
    {:nowarn_function, do_state: 1}
  ]

  defmodule Writer do
    @moduledoc """
      Asynchonsouly writes new blocks
    """

    use GenServer
    alias Model.ChainSql
    alias Model.ChainSql.Writer
    defstruct blocks: :queue.new(), db: nil

    def start_link([]) do
      GenServer.start_link(__MODULE__, %Writer{}, name: __MODULE__, hibernate_after: 5_000)
    end

    def submit_block_number(block_ref) do
      Process.whereis(__MODULE__) || raise "Writer not started"
      [hash, number] = BlockProcess.fetch(block_ref, [:hash, :number])
      Ets.put(__MODULE__, {:num, number}, hash)
      cast({:submit, {:num, block_ref}})
    end

    def cast(cmd) do
      Process.whereis(__MODULE__) || raise "Writer not started"
      GenServer.cast(__MODULE__, cmd)
    end

    @write_batch_size 64
    @write_buffer_high_water 128

    def submit_new_block(block) do
      Ets.put(__MODULE__, Block.hash(block), block)

      cond do
        ChainSql.is_jumpblock(block) ->
          IO.puts("block write buffer pause")
          GenServer.call(__MODULE__, {:submit_and_flush, {:hash, Block.hash(block)}}, :infinity)

        Ets.size(__MODULE__) > @write_buffer_high_water ->
          IO.puts("block write buffer pause")
          GenServer.call(__MODULE__, {:submit, {:hash, Block.hash(block)}}, :infinity)

        true ->
          task =
            spawn(fn ->
              Process.link(Process.whereis(__MODULE__))
              encoded_state = ChainSql.prepare_state(block)
              encoded_data = ChainSql.prepare_data(block)

              receive do
                :fetch -> send(__MODULE__, {self(), encoded_state, encoded_data})
              end
            end)

          cast({:submit, {:task, Block.hash(block), task}})
      end
    end

    def wait_for_done() do
      if Ets.size(__MODULE__) > 0 do
        IO.puts("waiting for write buffer to clean")
        Process.sleep(1000)
        wait_for_done()
      else
        case GenServer.call(__MODULE__, :wait_for_done, :infinity) do
          :ok -> :ok
          :more -> wait_for_done()
        end
      end
    end

    def query(hash) do
      Ets.lookup(__MODULE__, hash, fn -> ChainSql.query_block_by_hash(hash) end)
    end

    def peek(hash) do
      Ets.lookup(__MODULE__, hash)
    end

    def peek_number(number) do
      Ets.lookup(__MODULE__, {:num, number})
    end

    def wait_for_flush(hash, from \\ "") do
      if peek(hash) != nil do
        Process.sleep(100)
        if from != nil, do: IO.puts("wait_for_flush #{from}")
        wait_for_flush(hash, nil)
      end
    end

    @impl true
    def init(state = %Writer{}) do
      # After a Writer crash, drop orphaned {:num, _} pending-number entries (which
      # cannot be replayed without their block_ref and would otherwise deadlock
      # wait_for_done/0 and serve stale hashes forever) and re-queue pending blocks in
      # ascending block number order so jumpblocks precede their descendants.
      {nums, hashes} = Enum.split_with(Ets.keys(__MODULE__), &match?({:num, _}, &1))
      Enum.each(nums, &Ets.remove(__MODULE__, &1))

      hashes
      |> Enum.map(fn hash -> {hash, peek(hash)} end)
      |> Enum.sort_by(fn
        {_hash, %Block{} = block} -> Block.number(block)
        {_hash, _} -> 0
      end)
      |> Enum.each(fn {hash, _block} ->
        GenServer.cast(self(), {:submit, {:hash, hash}})
      end)

      {:ok, db} = Sql.start_database(Db.Default)
      {:ok, %Writer{state | db: db}, {:continue, :prepare}}
    end

    @impl true
    def handle_continue(:prepare, state) do
      case :ets.whereis(Chain) do
        :undefined ->
          Process.sleep(1_000)
          handle_continue(:prepare, state)

        _pid ->
          {:noreply, state}
      end
    end

    @impl true
    def handle_call({:submit, block}, _from, state = %Writer{blocks: blocks}) do
      {:reply, :ok, write(%Writer{state | blocks: :queue.in(block, blocks)})}
    end

    def handle_call({:submit_and_flush, block}, _from, state = %Writer{blocks: blocks}) do
      {:reply, :ok, flush_all(%Writer{state | blocks: :queue.in(block, blocks)})}
    end

    def handle_call(:wait_for_done, _from, state = %Writer{blocks: blocks}) do
      if :queue.is_empty(blocks) do
        {:reply, :ok, state}
      else
        {:reply, :more, write(state)}
      end
    end

    defp flush_all(%Writer{blocks: blocks} = state) do
      if :queue.is_empty(blocks), do: state, else: state |> write() |> flush_all()
    end

    @impl true
    def handle_cast({:submit, block}, state = %Writer{blocks: blocks}) do
      GenServer.cast(self(), :write)
      {:noreply, %Writer{state | blocks: :queue.in(block, blocks)}}
    end

    def handle_cast(:write, state) do
      {:noreply, write(state)}
    end

    defp write(state = %Writer{blocks: blocks, db: db}) do
      if :queue.is_empty(blocks) do
        state
      else
        {batch_q, rest} =
          if :queue.len(blocks) > @write_batch_size,
            do: :queue.split(@write_batch_size, blocks),
            else: {blocks, :queue.new()}

        prepared =
          Enum.map(:queue.to_list(batch_q), fn
            {:task, hash, task} ->
              case peek(hash) do
                nil ->
                  :skip

                block ->
                  send(task, :fetch)

                  receive do
                    {^task, encoded_state, encoded_data} ->
                      {:new_block, block, encoded_state, encoded_data}
                  end
              end

            {:hash, hash} ->
              case peek(hash) do
                nil ->
                  :skip

                block ->
                  {:new_block, block, ChainSql.prepare_state(block), ChainSql.prepare_data(block)}
              end

            {:num, block_ref} ->
              [hash, number] = BlockProcess.fetch(block_ref, [:hash, :number])
              {:num, hash, number}
          end)

        {inserted_hashes, written_nums} =
          Sql.with_transaction(db, fn tx_db ->
            Enum.reduce(prepared, {[], []}, fn
              {:num, hash, number}, {hashes, nums} ->
                Sql.query!(tx_db, "UPDATE blocks SET number = ?2 WHERE hash = ?1",
                  bind: [hash, number]
                )

                {hashes, [{number, hash} | nums]}

              {:new_block, block, encoded_state, encoded_data}, {hashes, nums} ->
                ChainSql.do_put_new_block_in_tx(tx_db, block, encoded_state, encoded_data)
                {[Block.hash(block) | hashes], nums}

              :skip, acc ->
                acc
            end)
          end)

        Enum.each(inserted_hashes, fn hash -> Ets.remove(__MODULE__, hash) end)

        # Clear pending {:num, number} markers only if they still point at the written hash
        Enum.each(written_nums, fn {number, hash} ->
          if Ets.lookup(__MODULE__, {:num, number}) == hash do
            Ets.remove(__MODULE__, {:num, number})
          end
        end)

        if not :queue.is_empty(rest) do
          GenServer.cast(self(), :write)
        end

        %Writer{state | blocks: rest}
      end
    end
  end

  def fetch!(sql, param1 \\ nil) do
    Sql.fetch!(__MODULE__, sql, param1)
    |> repair_loaded_block()
  end

  defp repair_loaded_block(%Block{} = block), do: Block.repair_transaction_hash(block)
  defp repair_loaded_block(other), do: other

  def init() do
    Ets.init(Model.ChainSql.Writer)
    EtsLru.new(__MODULE__, 4_000)
    ensure_jump_state_lru()

    with_transaction(__MODULE__, &init_tables/1)

    with %Chain.Block{} = block <- peak_block() do
      Model.SyncSql.clean_before(Chain.Block.number(block))
    end
  end

  def init_tables(db) do
    query!(db, """
        CREATE TABLE IF NOT EXISTS blocks (
          hash BLOB PRIMARY KEY,
          miner BLOB,
          parent BLOB,
          number INTEGER NULL,
          final BOOL DEFAULT false,
          data BLOB,
          state BLOB
        )
    """)

    query!(db, """
        CREATE INDEX IF NOT EXISTS block_number ON blocks (
          number
        )
    """)

    query!(db, """
        CREATE INDEX IF NOT EXISTS block_parent ON blocks (
          parent
        )
    """)

    query!(db, """
        CREATE INDEX IF NOT EXISTS block_miner ON blocks (miner, number)
    """)

    query!(db, """
        CREATE TABLE IF NOT EXISTS transactions (
          txhash BLOB PRIMARY KEY,
          blhash BLOB,
          FOREIGN KEY(blhash) REFERENCES blocks(hash) ON DELETE CASCADE
        )
    """)

    query!(db, """
        CREATE INDEX IF NOT EXISTS tx_block ON transactions (
          blhash
        )
    """)
  end

  def set_final(block) do
    with_transaction(__MODULE__, fn db ->
      query!(db, "UPDATE blocks SET final = true WHERE hash = ?1", bind: [Block.hash(block)])
    end)
  end

  def set_normative_all() do
    peak = peak_block()
    query!(__MODULE__, "UPDATE blocks SET number = null", [])
    set_normative_all(__MODULE__, peak)
  end

  defp set_normative_all(_db, nil) do
    :ok
  end

  defp set_normative_all(db, block_ref) do
    hash = BlockProcess.with_block(block_ref, &Block.number/1)
    Writer.wait_for_flush(hash, "set_normative_all")

    parent_hash =
      BlockProcess.with_block(block_ref, fn block ->
        do_put_block_number(db, block)
        Block.parent_hash(block)
      end)

    set_normative_all(db, parent_hash)
  end

  defp set_normative(db, block_ref) do
    {parent_hash, hash, number} =
      BlockProcess.with_block(block_ref, fn block ->
        {Block.parent_hash(block), Block.hash(block), Block.number(block)}
      end)

    Logger.debug("set_normative: #{number}")
    Writer.wait_for_flush(hash, "set_normative")

    case query!(db, "SELECT hash FROM blocks WHERE number = ?1", bind: [number]) do
      [[hash: ^hash]] ->
        :done

      [] ->
        BlockProcess.with_block(block_ref, fn block -> do_put_block_number(db, block) end)
        set_normative(db, parent_hash)

      _others ->
        query!(db, "UPDATE blocks SET number = null WHERE number = ?1", bind: [number])
        BlockProcess.with_block(block_ref, fn block -> do_put_block_number(db, block) end)
        set_normative(db, parent_hash)
    end
  end

  def put_block_number(block_ref) do
    Writer.submit_block_number(block_ref)
  end

  # public because the writer needs to call it
  def do_put_block_number(db, block_ref) do
    [hash, number] = BlockProcess.fetch(block_ref, [:hash, :number])
    query!(db, "UPDATE blocks SET number = ?2 WHERE hash = ?1", bind: [hash, number])
  end

  def put_new_block(block) do
    Writer.submit_new_block(block)
    true
  end

  def do_put_new_block(db, block, encoded_state \\ nil) do
    encoded_state = encoded_state || prepare_state(block)
    encoded_data = prepare_data(block)

    with_transaction(
      db,
      fn tx_db -> do_put_new_block_in_tx(tx_db, block, encoded_state, encoded_data) end
    )
  end

  def do_put_new_block_in_tx(db, block, encoded_state, encoded_data \\ nil) do
    encoded_data = encoded_data || prepare_data(block)

    query(
      db,
      "INSERT OR FAIL INTO blocks (hash, parent, miner, data, state) VALUES(?1, ?2, ?3, ?4, ?5)",
      bind: [
        Block.hash(block),
        Block.parent_hash(block),
        Block.miner(block) |> Wallet.pubkey!(),
        encoded_data,
        encoded_state
      ]
    )
    |> case do
      {:ok, _some} ->
        put_transactions(db, block)
        true

      {:error, reason} ->
        if constraint_error?(reason) do
          false
        else
          raise "ChainSql.do_put_new_block_in_tx failed: #{inspect(reason)}"
        end
    end
  end

  defp constraint_error?({:constraint, _}), do: true

  defp constraint_error?({:sqlite_error, msg}) when is_list(msg) or is_binary(msg) do
    msg
    |> to_string()
    |> String.downcase()
    |> String.contains?("constraint")
  end

  defp constraint_error?(_), do: false

  @spec put_block(Chain.Block.t()) :: Chain.Block.t()
  def put_block(block) do
    encoded_data = prepare_data(block)
    encoded_state = prepare_state(block)
    Writer.wait_for_flush(Block.hash(block), "put_block")

    with_transaction(
      __MODULE__,
      fn db ->
        query(
          db,
          "REPLACE INTO blocks (hash, parent, miner, number, data, state) VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
          bind: [
            Block.hash(block),
            Block.parent_hash(block),
            Block.miner(block) |> Wallet.pubkey!(),
            Block.number(block),
            encoded_data,
            encoded_state
          ]
        )
        |> case do
          {:ok, _some} ->
            put_transactions(db, block)
            true

          {:error, _some} ->
            false
        end
      end
    )

    block
  end

  @doc """
  Rewrites the serialized block `data` column after an on-demand header repair.
  """
  @spec repair_block_data(Chain.Block.t()) :: Chain.Block.t()
  def repair_block_data(%Block{} = block) do
    case Block.hash(block) do
      <<hash::binary-size(32)>> ->
        Writer.wait_for_flush(hash, "repair_block_data")

        case Writer.peek(hash) do
          nil -> :ok
          _ -> Ets.put(Writer, hash, block)
        end

        query!(__MODULE__, "UPDATE blocks SET data = ?2 WHERE hash = ?1",
          bind: [hash, prepare_data(block)]
        )

        block

      _ ->
        block
    end
  end

  def put_peak(block_hash) do
    Writer.wait_for_done()
    [number] = BlockProcess.fetch(block_hash, [:number])
    # query!(__MODULE__, "DELETE FROM blocks WHERE number > ?1", bind: [number])
    query!(__MODULE__, "UPDATE blocks SET number = NULL WHERE number > ?1", bind: [number])
    set_normative(__MODULE__, block_hash)
  end

  defp put_transactions(db, block) do
    block_hash = Block.hash(block)

    for tx <- block.transactions do
      query(db, "INSERT INTO transactions (txhash, blhash) VALUES(?1, ?2)",
        bind: [Transaction.hash(tx), block_hash]
      )
    end
  end

  def block(number) when is_integer(number) do
    fetch!("SELECT data FROM blocks WHERE number = ?1", number)
  end

  def peak_block() do
    fetch!("SELECT data FROM blocks ORDER BY number DESC LIMIT 1")
  end

  def final_block() do
    fetch!("SELECT data FROM blocks WHERE final = true ORDER BY number DESC LIMIT 1")
  end

  def block_by_hash(hash) do
    Writer.query(hash)
    |> Block.repair_transaction_hash()
  end

  def query_last_blocks_by_miners(min_block, max_block, miners) do
    Enum.flat_map(miners, fn miner ->
      query!(
        Chain.BlockQuickPool.next_partition(),
        "SELECT MAX(number) as number FROM blocks WHERE miner = ?1 AND number >= ?2 AND number <= ?3",
        bind: [miner, min_block, max_block]
      )
      |> Enum.map(fn [number: number] -> {number, miner} end)
    end)
  end

  def query_last_blocks_by_miners_forward(min_block, max_block, miners) do
    Enum.flat_map(miners, fn miner ->
      query!(
        Chain.BlockQuickPool.next_partition(),
        "SELECT MIN(number) as number FROM blocks WHERE miner = ?2 AND number >= ?1 AND number <= ?3",
        bind: [min_block, miner, max_block]
      )
      |> Enum.map(fn [number: number] -> {number, miner} end)
    end)
  end

  def query_block_by_hash(hash) do
    fetch!("SELECT data FROM blocks WHERE hash = ?1", hash)
  end

  def blocks_by_hash(hash, count) when is_integer(count) do
    # 25/05/2020: 8ms with count=100 per execution
    query!(
      __MODULE__,
      """
      WITH RECURSIVE parents_of(n, level) AS (
        VALUES(?1, 0) UNION SELECT parent, parents_of.level+1 FROM blocks, parents_of
          WHERE blocks.hash=parents_of.n LIMIT #{count}
      )
      SELECT data FROM parents_of JOIN blocks WHERE hash=n ORDER BY level ASC
      """,
      bind: [hash]
    )
    |> Enum.map(fn [data: raw] -> raw |> BertInt.decode!() |> Block.repair_transaction_hash() end)
  end

  def blockquick_window(hash) do
    EtsLru.fetch(__MODULE__, {:blockquick_window, hash}, fn -> query_blockquick_window(hash) end)
  end

  def query_blockquick_window(hash) do
    case Writer.peek(hash) do
      nil ->
        do_query_blockquick_window(hash)

      block ->
        [_ | window] = blockquick_window(Block.parent_hash(block))
        window ++ [Block.miner_pubkey(block)]
    end
  end

  defp do_query_blockquick_window(hash) do
    # 25/05/2020: 5ms per exec
    query!(
      Chain.BlockQuickPool.next_partition(),
      """
      WITH RECURSIVE parents_of(n, level) AS (
        VALUES(?1, 0) UNION SELECT parent, parents_of.level+1 FROM blocks, parents_of
          WHERE blocks.hash=parents_of.n LIMIT #{Chain.window_size()}
      )
      SELECT miner FROM parents_of JOIN blocks WHERE hash=n ORDER BY level DESC
      """,
      bind: [hash]
    )
    |> Enum.map(fn [miner: pubkey] -> pubkey end)
  end

  def state(block_hash) do
    Writer.wait_for_flush(block_hash, "state")

    {time, {type, result}} =
      :timer.tc(fn ->
        do_state(block_hash)
      end)

    time_ms = div(time, 1000)

    if time_ms > 2000 do
      Logger.warning("state(#{type}:#{Base16.encode(block_hash)}) took #{time_ms}ms")
    end

    result
  end

  defp do_state(block_hash) do
    case fetch!("SELECT state FROM blocks WHERE hash = ?1", block_hash) do
      %Chain.State{} = state ->
        # IO.inspect(state, label: "preuncompact")
        # if Base16.encode(block_hash) ==
        #      "0x000001134c7d9061db42392110d51896442ed9202b330d9776e1a2ea4cf4e8a8" do
        #   IO.inspect(Profiler.stacktrace())
        # end

        {:uncompact, Chain.State.uncompact(state)}

      {prev_hash, delta} ->
        # Fix bug on demand
        if length(delta) > 10_000 do
          Debouncer.apply({__MODULE__, :fix_bug}, fn ->
            recompress_block(Chain.blocknumber(block_hash))
          end)
        end

        # For non-jump blocks we assume the jump block is cached for performance
        result =
          EtsLru.fetch(__MODULE__.JumpState, {:state, prev_hash}, fn -> state(prev_hash) end)
          |> Chain.State.clone()
          |> Chain.State.apply_difference(delta)
          |> Chain.State.normalize()

        {:delta, result}
    end
  end

  def state_variant(block_hash) do
    case fetch!("SELECT state FROM blocks WHERE hash = ?1", block_hash) do
      %Chain.State{} = state ->
        state

      {prev_hash, delta} ->
        delta = Enum.filter(delta, fn {_id, report} -> map_size(report) > 0 end)
        Chain.State.apply_difference(state(prev_hash), delta)
    end
  end

  def block_by_txhash(txhash) do
    fetch!(
      "SELECT data FROM blocks WHERE hash = (SELECT blhash FROM transactions WHERE txhash = ?1)",
      txhash
    )
  end

  def truncate_blocks() do
    # Delete in this order to avoid cascading
    with_transaction(__MODULE__, fn db ->
      query!(db, "DELETE FROM transactions")
      query!(db, "DELETE FROM blocks")
    end)
  end

  def top_blocks(count) when is_integer(count) do
    Sql.query!(
      __MODULE__,
      "SELECT data FROM blocks WHERE number NOT NULL ORDER BY number DESC LIMIT #{count}",
      call_timeout: @infinity
    )
    |> Enum.map(fn [data: data] -> BertInt.decode!(data) end)
  end

  @split_size 500_000
  def all_block_hashes() do
    case query!("SELECT MAX(number) as number FROM blocks") do
      [] ->
        []

      [[number: num]] ->
        partitions = floor(num / @split_size)

        Enum.map(0..partitions, fn n ->
          from = n * @split_size
          to = (n + 1) * @split_size
          Task.async(fn -> select_hashes(from, to) end)
        end)
        |> Stream.map(fn task -> Task.await(task, :infinity) end)
        |> Stream.concat()
    end
  end

  def prefetch_name(number, hash) do
    Diode.data_dir("prefetch_cache_#{number}_#{Base.encode16(hash, case: :lower)}")
  end

  def select_hashes(from, to) do
    with [[hash: hash]] <-
           query!(__MODULE__, "SELECT hash FROM blocks WHERE number = ?1", bind: [to - 1]),
         {:ok, binary} <- File.read(prefetch_name(to, hash)) do
      [BertInt.safe_binary_to_term!(binary)]
    else
      _ ->
        {:ok, db} = Sql.start_database(Db.Default)

        ret =
          Sql.query!(
            db,
            "SELECT parent, hash, number FROM blocks WHERE number >= ?1 AND number < ?2 ORDER BY number",
            bind: [from, to]
          )

        Sqlitex.Server.stop(db)

        if length(ret) == @split_size do
          [parent: _, hash: hash, number: _] = List.last(ret)

          prefetch =
            {:prefetch,
             Enum.flat_map(ret, fn [parent: _, hash: hash, number: number] ->
               [{hash, number}, {number, hash}]
             end)}

          File.write!(prefetch_name(to, hash), :erlang.term_to_binary(prefetch, [:compressed]))
        end

        ret
    end
  end

  def query!(sql) do
    Sql.query!(__MODULE__, sql)
  end

  def alt_blocks() do
    Sql.query!(__MODULE__, "SELECT data FROM blocks WHERE number IS NULL",
      call_timeout: @infinity
    )
    |> Enum.map(fn [data: data] ->
      data |> BertInt.decode!() |> Block.repair_transaction_hash()
    end)
  end

  def clear_alt_blocks() do
    Sql.query!(__MODULE__, "DELETE FROM blocks WHERE number IS NULL", call_timeout: @infinity)
    Sql.query!(__MODULE__, "PRAGMA OPTIMIZE", call_timeout: @infinity)
    :ok
  end

  @doc """
  Drops and recreates the jump-state replay LRU (used while unrolling deltas to `state/1`).

  Call after rolling the peak back so stale cached replay paths cannot survive recovery.
  """
  def reset_jump_state_cache do
    name = __MODULE__.JumpState

    if :ets.whereis(name) != :undefined do
      :ets.delete(name)
    end

    ensure_jump_state_lru()
    :ok
  end

  defp ensure_jump_state_lru do
    if :ets.whereis(__MODULE__.JumpState) == :undefined do
      EtsLru.new(__MODULE__.JumpState, 5)
    end
  end

  def transaction(txhash) do
    case block_by_txhash(txhash) do
      %Chain.Block{} = block -> Block.transaction(block, txhash)
      nil -> nil
    end
  end

  @jump_size 500
  def is_jumpblock(block) do
    nr = Block.number(block)
    nr <= @jump_size or rem(nr, @jump_size) == 1
  end

  def prepare_state(block, level \\ 3) do
    state = %Chain.State{} = Block.state(block)

    if is_jumpblock(block) do
      state
      |> Chain.State.normalize()
      |> Chain.State.compact()
      |> BertInt.encode_zstd!(level)
    else
      nr = Block.number(block)

      prev =
        case rem(nr, @jump_size) do
          0 -> nr - (@jump_size - 1)
          x -> nr - x + 1
        end

      prev_hash = Chain.blockhash(prev)

      prev_state =
        case Writer.peek(prev_hash) do
          %Block{header: %{state_hash: %Chain.State{} = s}} -> s
          _ -> BlockProcess.fetch_state(prev_hash)
        end

      {prev_hash, Chain.State.difference(prev_state, state)}
      |> BertInt.encode_zstd!(level)
    end
  end

  def prepare_data(block, level \\ 3) do
    Block.strip_state(block) |> BertInt.encode_zstd!(level)
  end

  defp compress_state(db, block, level) when is_integer(level) do
    encoded_data = prepare_data(block, level)
    encoded_state = prepare_state(block, level)

    Sql.query_async!(db, "UPDATE blocks SET data = ?2, state = ?3 WHERE hash = ?1",
      bind: [Block.hash(block), encoded_data, encoded_state]
    )

    byte_size(encoded_state) + byte_size(encoded_data)
  end

  def state_size(db \\ Db.Default, block_number) do
    [[size: size]] =
      Sql.query!(
        db,
        "SELECT octet_length(state)+octet_length(data) AS size FROM blocks WHERE number = ?1",
        bind: [block_number]
      )

    size
  end

  def state_exists?(db \\ Db.Default, block_number) do
    [[state: state]] =
      Sql.query!(
        db,
        "SELECT state FROM blocks WHERE number = ?1",
        bind: [block_number]
      )

    case BertInt.decode!(state) do
      {prev_hash, _delta} -> Chain.block_by_hash?(prev_hash)
      %Chain.State{} -> true
    end
  end

  def recompress_block(db \\ Db.Default, block_number) do
    BlockProcess.with_block(block_number, fn block ->
      pre = state_size(block_number)
      compression_level = if pre > 20_000, do: 22, else: 20

      if state_exists?(db, block_number) do
        post = compress_state(db, block, compression_level)
        {:recompressed, block_number, pre, post}
      else
        {:skipped, block_number, pre}
      end
    end)
  end

  def recompress_blocks(start \\ 501, stop \\ Chain.peak()) do
    query!("PRAGMA AUTO_VACUUM = 1")

    Task.async_stream(
      start..stop,
      &recompress_block/1,
      timeout: :infinity,
      max_concurrency: 8,
      ordered: true
    )
    |> Enum.each(fn {:ok, row} ->
      case row do
        {:recompressed, block_number, pre, post} ->
          IO.puts("recompressed #{block_number} = #{pre} => #{post}")

        {:skipped, _block_number, _pre} ->
          :ok
      end
    end)
  end

  @doc """
  Returns up to `limit` most recent normative block headers as `[parent: ..., hash: ..., number: ...]`
  ordered descending by `number` (uses the `block_number` index).
  """
  def recent_block_hashes(limit) when is_integer(limit) and limit > 0 do
    query!(
      __MODULE__,
      "SELECT parent, hash, number FROM blocks WHERE number NOT NULL ORDER BY number DESC LIMIT ?1",
      bind: [limit]
    )
  end

  @doc """
  Indexed lookup of a normative block hash by block number (`block_number` index).
  Uses `Chain.BlockQuickPool` to avoid blocking behind heavy `Db.Default` queries.
  """
  def block_hash_by_number(number) when is_integer(number) do
    case query!(
           Chain.BlockQuickPool.next_partition(),
           "SELECT hash FROM blocks WHERE number = ?1 LIMIT 1",
           bind: [number]
         ) do
      [[hash: hash]] -> hash
      [] -> nil
    end
  end

  @doc """
  Indexed lookup of a block number by hash (PRIMARY KEY).
  Uses `Chain.BlockQuickPool` to avoid blocking behind heavy `Db.Default` queries.
  Returns `nil` when absent, `true` when stored as an alt block (`number IS NULL`), or the integer number.
  """
  def block_number_by_hash(hash) when is_binary(hash) do
    case query!(
           Chain.BlockQuickPool.next_partition(),
           "SELECT number FROM blocks WHERE hash = ?1 LIMIT 1",
           bind: [hash]
         ) do
      [[number: nil]] -> true
      [[number: number]] -> number
      [] -> nil
    end
  end
end
