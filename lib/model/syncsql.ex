# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Model.SyncSql do
  alias Model.SyncSql
  alias Model.Sql
  use GenServer
  require Logger

  @parent_search_depth 10_000
  @max_cache_size 4_096
  @worker_batch_size 500
  @worker_idle_ms 50
  @resolve_fetch_batch_size 200
  @resolve_chunk_size 10_000
  @clean_batch_size 10_000
  @purge_batch_size 500
  @max_vacuum_pages 100_000
  @sync_zstd_level 1
  @async_index_rowid_threshold 100_000
  @index_db_timeout_ms 3_600_000
  @index_retry_ms 5_000
  @index_wait_poll_ms 100

  defstruct queue: %{},
            worker: nil,
            cache: %{},
            cache_order: :queue.new(),
            cache_size: 0,
            indexes_ready: true,
            index_builder: nil,
            index_retry: nil

  defp query!(sql, params) do
    Sql.query!(__MODULE__, sql, bind: params)
  end

  defp with_transaction(fun) do
    Sql.with_transaction(__MODULE__, fun)
  end

  @spec start_link([]) :: :ignore | {:error, any()} | {:ok, pid()}
  def start_link([]) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  def init(_args) do
    Sql.query!(
      __MODULE__,
      """
          CREATE TABLE IF NOT EXISTS blocks (
            hash BLOB PRIMARY KEY,
            parent_hash BLOB,
            number INTEGER,
            data BLOB
          )
      """,
      []
    )

    indexes_ready = ensure_indexes()

    # Never full-scan/decode the entire sync.sq3 table on startup (a 18+ GB table
    # OOMs/hangs BEAM). Invalid wire blocks are rejected on insert, skipped on
    # resolve, and can be purged on demand in bounded rowid batches via
    # purge_blocks_without_miner_signature/0.
    set_indexes_flag(indexes_ready)
    {:ok, %SyncSql{worker: spawn_link(&worker/0), indexes_ready: indexes_ready}}
  end

  # Visible to the worker process (which must never call back into this GenServer,
  # see purge_blocks_without_miner_signature/0 flush handshake).
  defp set_indexes_flag(ready?), do: :persistent_term.put({__MODULE__, :indexes_ready}, ready?)

  defp indexes_flag?(), do: :persistent_term.get({__MODULE__, :indexes_ready}, true)

  defp ensure_indexes() do
    missing =
      [
        {"idx_blocks_parent_hash",
         "CREATE INDEX IF NOT EXISTS idx_blocks_parent_hash ON blocks (parent_hash)"},
        {"idx_blocks_number", "CREATE INDEX IF NOT EXISTS idx_blocks_number ON blocks (number)"}
      ]
      |> Enum.reject(fn {name, _sql} -> index_exists?(name) end)

    if missing == [] do
      true
    else
      max_rowid =
        case query!("SELECT MAX(rowid) AS max_rowid FROM blocks", []) do
          [[max_rowid: n]] when is_integer(n) -> n
          _ -> 0
        end

      if max_rowid > @async_index_rowid_threshold do
        Logger.info(
          "SyncSql: scheduling #{length(missing)} missing index(es) on dedicated connection (max_rowid=#{max_rowid})"
        )

        Process.send_after(self(), {:build_async_indexes, missing}, 1_000)
        false
      else
        build_indexes_sequentially(__MODULE__, missing)
        true
      end
    end
  end

  defp index_exists?(name) do
    query!("SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ?1 LIMIT 1", [name]) != []
  end

  defp build_indexes_sequentially(db, indexes) do
    Enum.each(indexes, fn {name, sql} ->
      Logger.info("SyncSql: creating index #{name}...")
      Sql.query!(db, sql, [])
      Logger.info("SyncSql: index #{name} ready")
    end)
  end

  defp build_async_indexes(missing) do
    path = Diode.data_dir("sync.sq3") |> to_charlist()
    # NOTE: esqlite3:receive_answer/2 raises badarith on :infinity, so use a finite timeout.
    {:ok, conn} = Sqlitex.Server.start_link(path, db_timeout: @index_db_timeout_ms)

    try do
      # busy_timeout must be set first: switching journal_mode itself needs a lock.
      Sql.query!(conn, "PRAGMA busy_timeout = 30000", [])
      Sql.query!(conn, "PRAGMA journal_mode = WAL", [])
      build_indexes_sequentially(conn, missing)
      :ok
    after
      GenServer.stop(conn)
    end
  end

  def handle_cast({:done_batch, hashes}, state = %SyncSql{queue: queue}) do
    {:noreply, %SyncSql{state | queue: Map.drop(queue, hashes)}}
  end

  def handle_cast({:done, hash}, state = %SyncSql{queue: queue}) do
    {:noreply, %SyncSql{state | queue: Map.delete(queue, hash)}}
  end

  def handle_cast(:clear_cache, %SyncSql{} = state) do
    {:noreply, %SyncSql{state | cache: %{}, cache_order: :queue.new(), cache_size: 0}}
  end

  def handle_info({:build_async_indexes, missing}, %SyncSql{index_builder: nil} = state) do
    owner = self()

    {pid, ref} =
      spawn_monitor(fn ->
        build_async_indexes(missing)
        send(owner, :async_indexes_ready)
      end)

    {:noreply, %SyncSql{state | index_builder: {pid, ref, missing}, index_retry: nil}}
  end

  # a builder is already running
  def handle_info({:build_async_indexes, _missing}, %SyncSql{} = state) do
    {:noreply, state}
  end

  def handle_info(:async_indexes_ready, %SyncSql{} = state) do
    set_indexes_flag(true)
    {:noreply, %SyncSql{state | indexes_ready: true}}
  end

  # ANY exit of the builder other than a completed build (exception, connection exit,
  # kill) must schedule a retry, otherwise indexes_ready would stay false forever.
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %SyncSql{index_builder: {_, ref, missing}} = state
      ) do
    state = %SyncSql{state | index_builder: nil}

    if state.indexes_ready do
      {:noreply, state}
    else
      Logger.error(
        "SyncSql: async index build exited (#{inspect(reason)}) before completion; retrying in #{@index_retry_ms}ms"
      )

      timer = Process.send_after(self(), {:build_async_indexes, missing}, @index_retry_ms)
      {:noreply, %SyncSql{state | index_retry: timer}}
    end
  end

  def handle_info(_msg, %SyncSql{} = state), do: {:noreply, state}

  @doc """
  Remove SyncSql rows (and queued blocks) whose wire header has no usable miner signature.
  Streams in bounded rowid batches so large sync databases do not exhaust RAM.
  Returns the number of rows deleted from the database.
  """
  def purge_blocks_without_miner_signature do
    GenServer.call(__MODULE__, :purge_blocks_without_miner_signature, :infinity)
  end

  defp worker_collect() do
    receive do
      {:insert_block, block} ->
        worker_collect([block], 1)

      {:flush, from} ->
        send(from, :flush_done)
        worker_collect()
    end
  end

  defp worker_collect(blocks, count) when count < @worker_batch_size do
    receive do
      {:insert_block, block} ->
        worker_collect([block | blocks], count + 1)

      {:flush, from} ->
        worker_flush(blocks)
        send(from, :flush_done)
        worker_collect()
    after
      @worker_idle_ms -> blocks
    end
  end

  defp worker_collect(blocks, _count) do
    blocks
  end

  # While a background CREATE INDEX holds SQLite's write lock on sync.sq3, flushing would
  # hit SQLITE_BUSY. Blocks stay queued in SyncSql.state.queue (so search_parent keeps
  # working) and in this process' mailbox/batch until the build completes.
  defp worker_wait_for_indexes() do
    if not indexes_flag?() do
      Process.sleep(@index_wait_poll_ms)
      worker_wait_for_indexes()
    end
  end

  defp worker_flush(blocks) do
    worker_wait_for_indexes()
    all_hashes = Enum.map(blocks, &Chain.Block.hash/1)

    encoded_rows =
      blocks
      |> Enum.filter(&accept_sync_block/1)
      |> Enum.map(fn block ->
        # Compress outside the SQLite write transaction so Db.Sync is not
        # blocked on CPU-bound zstd encoding.
        {
          Chain.Block.hash(block),
          Chain.Block.parent_hash(block),
          Chain.Block.number(block),
          BertInt.encode_zstd!(block, @sync_zstd_level)
        }
      end)

    if encoded_rows != [] do
      with_transaction(fn db ->
        encoded_rows
        |> Enum.chunk_every(50)
        |> Enum.each(fn chunk ->
          {placeholders, params} =
            chunk
            |> Enum.with_index()
            |> Enum.map_reduce([], fn {{hash, parent_hash, number, data}, idx}, acc ->
              base = idx * 4

              {"(?#{base + 1}, ?#{base + 2}, ?#{base + 3}, ?#{base + 4})",
               [data, number, parent_hash, hash | acc]}
            end)

          Sql.query!(
            db,
            "INSERT OR IGNORE INTO blocks (hash, parent_hash, number, data) VALUES " <>
              Enum.join(placeholders, ","),
            bind: Enum.reverse(params)
          )
        end)
      end)
    end

    GenServer.cast(__MODULE__, {:done_batch, all_hashes})
  end

  defp accept_sync_block(%Chain.Block{} = block) do
    if Chain.Block.miner_signature_valid?(block) do
      true
    else
      Logger.warning("SyncSql: skipping insert (#{Chain.Block.sync_wire_reject_reason(block)})")
      false
    end
  end

  def worker() do
    blocks = worker_collect()
    worker_flush(blocks)
    worker()
  end

  def search_parent(block) do
    GenServer.call(__MODULE__, {:search_parent, block}, :infinity)
  end

  def clean_before(peaknumber) do
    if indexes_ready?() do
      clean_before_loop(peaknumber)

      if Process.whereis(__MODULE__) != nil do
        GenServer.cast(__MODULE__, :clear_cache)
      end
    else
      Logger.info("SyncSql: skipping clean_before(#{peaknumber}) while indexes build")
    end

    :ok
  end

  def indexes_ready?() do
    case Process.whereis(__MODULE__) do
      nil -> true
      _pid -> GenServer.call(__MODULE__, :indexes_ready?, :infinity)
    end
  end

  defp clean_before_loop(peaknumber) do
    deleted =
      with_transaction(fn db ->
        Sql.query!(
          db,
          "DELETE FROM blocks WHERE rowid IN (SELECT rowid FROM blocks WHERE number < ?1 LIMIT ?2)",
          bind: [peaknumber, @clean_batch_size]
        )

        case Sql.query!(db, "SELECT changes() AS deleted", bind: []) do
          [[deleted: n]] -> n
          _ -> 0
        end
      end)

    if deleted >= @clean_batch_size do
      clean_before_loop(peaknumber)
    else
      :ok
    end
  end

  def free_space() do
    with [[page_count: pages]] <- query!("PRAGMA page_count", []),
         [[freelist_count: free]] <- query!("PRAGMA freelist_count", []),
         true <- pages > 0 and pages <= @max_vacuum_pages and free * 2 >= pages do
      query!("VACUUM", [])
    else
      _ -> :skipped
    end
  end

  def handle_call(:flush_worker, _from, state = %SyncSql{worker: worker}) do
    send(worker, {:flush, self()})

    receive do
      :flush_done -> :ok
    end

    {:reply, :ok, state}
  end

  def handle_call(:indexes_ready?, _from, %SyncSql{indexes_ready: ready?} = state) do
    {:reply, ready?, state}
  end

  def handle_call({:search_parent, oblock}, _from, state) do
    {block2, state} = search_parent(state, oblock, oblock, %{})
    {:reply, block2, state}
  end

  def handle_call(:purge_blocks_without_miner_signature, _from, state = %SyncSql{queue: queue}) do
    send(state.worker, {:flush, self()})

    receive do
      :flush_done -> :ok
    end

    {deleted, queue} = purge_invalid_blocks_from_db_and_queue(queue)

    {:reply, deleted,
     %SyncSql{state | queue: queue, cache: %{}, cache_order: :queue.new(), cache_size: 0}}
  end

  defp search_parent(%SyncSql{} = state, oblock, block, visited) do
    hash = Chain.Block.hash(block)

    if Map.has_key?(visited, hash) do
      {block, state}
    else
      visited = Map.put(visited, hash, true)

      case Map.get(state.cache, hash) do
        cached when cached != nil ->
          if Chain.Block.hash(cached) != hash and
               not Map.has_key?(visited, Chain.Block.hash(cached)) do
            search_parent(state, oblock, cached, visited)
          else
            {cached, state}
          end

        nil ->
          parent_search_depth =
            @parent_search_depth + rem(Chain.Block.number(block), @parent_search_depth)

          cond do
            Map.has_key?(state.queue, hash) ->
              top = queue_top(block, state.queue, visited)
              maybe_walk_db_parent(state, oblock, top, parent_search_depth, visited)

            true ->
              parent_hash = Chain.Block.parent_hash(block)
              {has_self?, has_parent?} = db_exists_pair(hash, parent_hash)

              if has_self? do
                # walk_db_ancestor marks `hash` visited itself
                walk_db_ancestor(
                  state,
                  oblock,
                  hash,
                  parent_search_depth,
                  Map.delete(visited, hash)
                )
              else
                search_parent_missing_in_db(
                  state,
                  oblock,
                  block,
                  hash,
                  has_parent?,
                  parent_hash,
                  parent_search_depth,
                  visited
                )
              end
          end
      end
    end
  end

  defp db_exists_pair(hash, nil) do
    {block_exists_in_db?(hash), false}
  end

  defp db_exists_pair(hash, parent_hash) do
    rows = query!("SELECT hash FROM blocks WHERE hash IN (?1, ?2)", [hash, parent_hash])
    found = MapSet.new(rows, fn [hash: h] -> h end)
    {MapSet.member?(found, hash), MapSet.member?(found, parent_hash)}
  end

  defp block_exists_in_db?(nil), do: false

  defp block_exists_in_db?(hash) do
    case query!("SELECT 1 FROM blocks WHERE hash = ?1 LIMIT 1", [hash]) do
      [] -> false
      [_] -> true
    end
  end

  defp maybe_walk_db_parent(state, oblock, top, parent_search_depth, visited) do
    parent_hash = Chain.Block.parent_hash(top)

    if parent_hash != nil and not Map.has_key?(visited, parent_hash) and
         block_exists_in_db?(parent_hash) do
      walk_db_ancestor(state, oblock, parent_hash, parent_search_depth, visited)
    else
      {top, state}
    end
  end

  defp walk_db_ancestor(state, oblock, hash, parent_search_depth, visited) do
    if Map.has_key?(visited, hash) do
      {oblock, state}
    else
      visited = Map.put(visited, hash, true)

      case fetch_ancestor_within_depth(hash, parent_search_depth) do
        nil ->
          {oblock, state}

        {ancestor, depth} ->
          ancestor2 = queue_top(ancestor, state.queue, visited)
          ancestor2_hash = Chain.Block.hash(ancestor2)

          Logger.info(
            "SyncSql: search_parent query found ancestor: #{Chain.Block.number(ancestor2)}"
          )

          # Never insert a self-loop or cycle back into a visited hash into state.cache.
          # Cache depth-limit jumps as well as 1000-block anchors so tip broadcasts do not
          # re-scan the first 10k-20k rows on every call.
          state =
            if depth > 0 and ancestor2_hash != hash and
                 not Map.has_key?(visited, ancestor2_hash) and
                 (depth == parent_search_depth or rem(Chain.Block.number(ancestor2), 1000) == 0) do
              put_cache(state, hash, ancestor2)
            else
              state
            end

          cond do
            Map.has_key?(visited, ancestor2_hash) ->
              {ancestor2, state}

            depth == parent_search_depth ->
              search_parent(state, oblock, ancestor2, visited)

            ancestor2 != ancestor ->
              visited = Map.put(visited, ancestor2_hash, true)
              maybe_walk_db_parent(state, oblock, ancestor2, parent_search_depth, visited)

            true ->
              {ancestor2, state}
          end
      end
    end
  end

  defp put_cache(%SyncSql{cache: cache, cache_order: order, cache_size: size} = state, key, val) do
    if Map.has_key?(cache, key) do
      %{state | cache: Map.put(cache, key, val)}
    else
      {cache, order, size} =
        if size >= @max_cache_size do
          {{:value, old_key}, order} = :queue.out(order)
          {Map.delete(cache, old_key), order, size - 1}
        else
          {cache, order, size}
        end

      %{
        state
        | cache: Map.put(cache, key, val),
          cache_order: :queue.in(key, order),
          cache_size: size + 1
      }
    end
  end

  defp fetch_ancestor_within_depth(hash, max_depth) do
    sql = """
    WITH RECURSIVE parents_of(n, num, depth) AS (
      SELECT b.hash, b.number + 1, 0 FROM blocks b WHERE b.hash = ?1
      UNION ALL
      SELECT b.parent_hash, b.number, p.depth + 1
      FROM parents_of p
      CROSS JOIN blocks b ON b.hash = p.n
      WHERE b.parent_hash IS NOT NULL
        AND b.number < p.num
        AND p.depth < ?2
    ),
    picked AS (
      SELECT blocks.data AS data, parents_of.depth AS depth
      FROM parents_of
      CROSS JOIN blocks ON blocks.hash = parents_of.n
      ORDER BY blocks.number ASC
      LIMIT 1
    )
    SELECT data, depth FROM picked
    """

    case Sql.query!(__MODULE__, sql, bind: [hash, max_depth]) do
      [] ->
        nil

      [row] ->
        {BertInt.decode!(row[:data]), row[:depth]}
    end
  end

  defp search_parent_missing_in_db(
         state = %SyncSql{queue: queue},
         oblock,
         block,
         hash,
         has_parent?,
         parent_hash,
         parent_search_depth,
         visited
       ) do
    if Chain.Block.miner_signature_valid?(block) do
      send(state.worker, {:insert_block, block})
      queue = Map.put(queue, hash, block)
      state = %SyncSql{state | queue: queue}
      top = queue_top(block, queue, visited)

      cond do
        top != block ->
          visited = Map.put(visited, Chain.Block.hash(top), true)
          maybe_walk_db_parent(state, oblock, top, parent_search_depth, visited)

        has_parent? ->
          walk_db_ancestor(state, oblock, parent_hash, parent_search_depth, visited)

        true ->
          {top, state}
      end
    else
      Logger.warning("SyncSql: rejecting block (#{Chain.Block.sync_wire_reject_reason(block)})")
      {block, state}
    end
  end

  defp purge_invalid_blocks_from_db_and_queue(queue) do
    {deleted, queue} = purge_db_batches(0, 0, queue)

    queue =
      Enum.reduce(queue, %{}, fn {hash, block}, acc ->
        if Chain.Block.miner_signature_valid?(block) do
          Map.put(acc, hash, block)
        else
          Logger.warning(
            "SyncSql: dropping queued block (#{Chain.Block.sync_wire_reject_reason(block)})"
          )

          acc
        end
      end)

    {deleted, queue}
  end

  defp purge_db_batches(last_rowid, deleted_acc, queue) do
    rows =
      query!(
        "SELECT rowid, hash, data FROM blocks WHERE rowid > ?1 ORDER BY rowid ASC LIMIT ?2",
        [last_rowid, @purge_batch_size]
      )

    case rows do
      [] ->
        {deleted_acc, queue}

      _ ->
        {next_rowid, invalid_hashes, queue} =
          Enum.reduce(rows, {last_rowid, [], queue}, fn
            [rowid: rowid, hash: hash, data: data], {_prev, bad, q} ->
              case BertInt.decode!(data) do
                %Chain.Block{} = block ->
                  if Chain.Block.miner_signature_valid?(block) do
                    {rowid, bad, q}
                  else
                    Logger.warning(
                      "SyncSql: purged invalid block (#{Chain.Block.sync_wire_reject_reason(block)})"
                    )

                    {rowid, [hash | bad], Map.delete(q, hash)}
                  end

                other ->
                  Logger.warning(
                    "SyncSql: purged non-block sync row (hash=#{Base16.encode(hash, false)}, got=#{inspect(other)})"
                  )

                  {rowid, [hash | bad], Map.delete(q, hash)}
              end
          end)

        if invalid_hashes != [] do
          with_transaction(fn db ->
            Enum.each(invalid_hashes, fn hash ->
              Sql.query!(db, "DELETE FROM blocks WHERE hash = ?1", bind: [hash])
            end)
          end)
        end

        purge_db_batches(next_rowid, deleted_acc + length(invalid_hashes), queue)
    end
  end

  defp queue_top(block, queue, visited) do
    parent_hash = Chain.Block.parent_hash(block)

    if Map.has_key?(visited, parent_hash) do
      block
    else
      case Map.get(queue, parent_hash) do
        nil ->
          block

        parent ->
          visited = Map.put(visited, Chain.Block.hash(block), true)
          queue_top(parent, queue, visited)
      end
    end
  end

  def count(nil) do
    0
  end

  def count(%{oldest: oldest, peak: peak}) do
    Chain.Block.number(peak) - Chain.Block.number(oldest)
  end

  def resolve(nil) do
    []
  end

  def resolve(%{oldest: oldest, peak: peak}) do
    Stream.resource(
      fn ->
        GenServer.call(__MODULE__, :flush_worker, :infinity)

        peak_num = Chain.Block.number(peak)

        {min_num, max_depth} =
          case oldest do
            %Chain.Block{} = oldest_blk ->
              oldest_num = Chain.Block.number(oldest_blk)

              if peak_num >= oldest_num do
                {max(oldest_num - 1, 0), max(peak_num - oldest_num + 100, 1_000)}
              else
                {0, 1_000_000}
              end

            _ ->
              {0, 1_000_000}
          end

        init_resolve_source(Chain.Block.hash(peak), peak_num + 1, min_num, max_depth)
      end,
      &next_resolve_hashes/1,
      &close_resolve_source/1
    )
    |> Stream.chunk_every(@resolve_fetch_batch_size)
    |> Stream.flat_map(&fetch_sync_blocks_batch/1)
    # Cause we select .parent_hash the corresponding data will not be present for the
    # first block
    |> Stream.drop_while(fn block -> block == nil end)
  end

  defp init_resolve_source(start_hash, upper_num, min_num, max_depth) do
    chunk_limit = min(max_depth, @resolve_chunk_size)
    {rows, last_info} = fetch_resolve_chunk(start_hash, upper_num, min_num, chunk_limit)
    hashes_desc = Enum.map(rows, fn row -> row[:hash] end)

    if continue_resolve?(last_info, chunk_limit, min_num, max_depth) do
      token = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      path = Path.join(System.tmp_dir!(), "diode_sync_resolve_#{:os.getpid()}_#{token}.bin")

      {:ok, fd} = :file.open(path, [:write, :exclusive, :raw, :binary])

      try do
        count =
          try do
            initial_count = write_hashes_chunk(fd, hashes_desc, 0)
            {_, last_parent, last_num} = last_info

            spill_remaining_chunks(
              fd,
              last_parent,
              last_num,
              min_num,
              max_depth - chunk_limit - 1,
              initial_count
            )
          after
            :file.close(fd)
          end

        {:ok, read_fd} = :file.open(path, [:read, :raw, :binary])
        {:file, path, read_fd, count}
      catch
        kind, reason ->
          File.rm(path)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    else
      {:mem, Enum.reverse(hashes_desc)}
    end
  end

  defp next_resolve_hashes({:mem, []}), do: {:halt, {:mem, []}}
  defp next_resolve_hashes({:mem, hashes}), do: {hashes, {:mem, []}}
  defp next_resolve_hashes({:file, _path, _fd, 0} = acc), do: {:halt, acc}

  defp next_resolve_hashes({:file, path, fd, pos}) do
    take = min(@resolve_fetch_batch_size, pos)
    new_pos = pos - take
    {:ok, data} = :file.pread(fd, new_pos * 32, take * 32)
    hashes = for <<h::binary-size(32) <- data>>, do: h
    {Enum.reverse(hashes), {:file, path, fd, new_pos}}
  end

  defp close_resolve_source({:mem, _}), do: :ok

  defp close_resolve_source({:file, path, fd, _pos}) do
    :file.close(fd)
    File.rm(path)
    :ok
  end

  defp fetch_resolve_chunk(start_hash, upper_num, min_num, chunk_limit) do
    rows =
      query!(
        """
        WITH RECURSIVE parents_of(n, num, depth) AS (
          VALUES(?1, ?4, 0)
          UNION ALL
          SELECT b.parent_hash, b.number, p.depth + 1
          FROM parents_of p
          CROSS JOIN blocks b ON b.hash = p.n
          WHERE b.parent_hash IS NOT NULL
            AND b.number >= ?2
            AND b.number < p.num
            AND p.depth < ?3
        )
        SELECT p.depth AS depth, b.hash AS hash, b.parent_hash AS parent_hash, b.number AS number
        FROM parents_of p
        CROSS JOIN blocks b ON b.hash = p.n
        ORDER BY p.depth ASC
        """,
        [start_hash, min_num, chunk_limit, upper_num]
      )

    case List.last(rows) do
      nil -> {[], nil}
      last -> {rows, {last[:depth], last[:parent_hash], last[:number]}}
    end
  end

  defp continue_resolve?(nil, _chunk_limit, _min_num, _remaining), do: false

  defp continue_resolve?(
         {last_depth, last_parent, last_num},
         chunk_limit,
         min_num,
         remaining
       ) do
    last_depth >= chunk_limit and remaining - chunk_limit - 1 >= 0 and
      is_binary(last_parent) and is_integer(last_num) and last_num > min_num
  end

  defp spill_remaining_chunks(_fd, _cursor, _upper_num, _min_num, remaining, count)
       when remaining < 0 do
    count
  end

  defp spill_remaining_chunks(fd, cursor, upper_num, min_num, remaining, count) do
    chunk_limit = min(remaining, @resolve_chunk_size)
    {rows, last_info} = fetch_resolve_chunk(cursor, upper_num, min_num, chunk_limit)
    count = write_hashes_chunk(fd, Enum.map(rows, fn row -> row[:hash] end), count)

    if continue_resolve?(last_info, chunk_limit, min_num, remaining) do
      {_, last_parent, last_num} = last_info

      spill_remaining_chunks(
        fd,
        last_parent,
        last_num,
        min_num,
        remaining - chunk_limit - 1,
        count
      )
    else
      count
    end
  end

  defp write_hashes_chunk(fd, hashes_desc, count) do
    valid_hashes = Enum.filter(hashes_desc, &(is_binary(&1) and byte_size(&1) == 32))
    :ok = :file.write(fd, IO.iodata_to_binary(valid_hashes))
    count + length(valid_hashes)
  end

  defp fetch_sync_blocks_batch([]), do: []

  defp fetch_sync_blocks_batch(hashes) do
    placeholders =
      1..length(hashes)
      |> Enum.map_join(",", fn i -> "?#{i}" end)

    by_hash =
      query!("SELECT hash, data FROM blocks WHERE hash IN (#{placeholders})", hashes)
      |> Enum.reduce(%{}, fn [hash: hash, data: data], acc ->
        Map.put(acc, hash, decode_sync_block(data))
      end)

    Enum.map(hashes, fn hash -> Map.get(by_hash, hash) end)
  end

  defp decode_sync_block(binary) do
    case BertInt.decode!(binary) do
      %Chain.Block{} = block ->
        if Chain.Block.miner_signature_valid?(block) do
          block
        else
          Logger.warning(
            "SyncSql: skipping resolve (#{Chain.Block.sync_wire_reject_reason(block)})"
          )

          nil
        end

      other ->
        other
    end
  end
end
