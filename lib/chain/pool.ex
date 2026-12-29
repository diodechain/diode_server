# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Chain.Pool do
  alias Chain.Transaction
  use GenServer

  defstruct transactions: %{},
            meta: %{},
            sender_counts: %{},
            exec_set: :gb_sets.new(),
            unexec_set: :gb_sets.new(),
            expiry_q: :queue.new(),
            expiry_len: 0,
            next_seq: 0

  @type t :: %Chain.Pool{}

  @max_pool_size 10_000
  @max_per_sender 64
  @max_nonce_gap 64
  @default_ttl_seconds 3_600
  @min_tx_gas 21_000

  def max_pool_size(), do: @max_pool_size
  def max_per_sender(), do: @max_per_sender
  def max_nonce_gap(), do: @max_nonce_gap

  @spec within_nonce_gap?(Transaction.t(), Chain.State.t(), non_neg_integer()) :: boolean()
  def within_nonce_gap?(%Transaction{} = tx, %Chain.State{} = state, max_gap \\ @max_nonce_gap) do
    from = Transaction.from(tx)
    current = Chain.State.ensure_account(state, from).nonce
    Transaction.nonce(tx) - current <= max_gap
  end

  @spec start_link(any()) :: :ignore | {:error, any()} | {:ok, pid()}
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @spec init(any()) :: {:ok, Chain.Pool.t()}
  def init(_init_arg) do
    {:ok, %Chain.Pool{}}
  end

  def remove_transaction(key) do
    remove_transactions([key])
  end

  def remove_transactions(%Chain.Block{} = block) do
    done = Chain.Block.transactions(block)
    keys = Enum.map(done, &Chain.Transaction.hash/1)
    remove_transactions(keys)
  end

  def remove_transactions(keys) do
    call(fn pool, _from ->
      {:reply, :ok, drop_keys(pool, keys)}
    end)
  end

  @spec add_transaction(Transaction.t(), boolean()) ::
          Transaction.t() | {:error, :pool_full | :sender_pool_full}
  def add_transaction(%Transaction{} = tx, broadcast \\ false) do
    key = Transaction.hash(tx)
    from = safe_from(tx)
    gas_price = Transaction.gas_price(tx)
    {executable?, affordable?} = classify_tx(tx, from)
    now = System.os_time(:second)
    ttl = ttl_seconds()

    result =
      call(fn pool, _from ->
        pool = evict_expired(pool, now - ttl)

        cond do
          Map.has_key?(pool.transactions, key) ->
            {:reply, {:ok, true}, pool}

          from != nil and Map.get(pool.sender_counts, from, 0) >= @max_per_sender ->
            {:reply, {:error, :sender_pool_full}, pool}

          map_size(pool.transactions) >= @max_pool_size ->
            case evict_victim(pool, gas_price, executable?, affordable?) do
              {:ok, pruned} ->
                {:reply, {:ok, false},
                 insert_tx(pruned, key, tx, from, gas_price, executable?, affordable?, now)}

              :full ->
                {:reply, {:error, :pool_full}, pool}
            end

          true ->
            {:reply, {:ok, false},
             insert_tx(pool, key, tx, from, gas_price, executable?, affordable?, now)}
        end
      end)

    case result do
      {:error, reason} ->
        {:error, reason}

      {:ok, exists} ->
        if broadcast do
          Kademlia.broadcast(tx)
        else
          if not exists, do: Kademlia.relay(tx)
        end

        Chain.Worker.update()
        tx
    end
  end

  def replace_transaction(old_tx, new_tx) do
    old_key = Transaction.hash(old_tx)
    new_key = Transaction.hash(new_tx)
    from = safe_from(new_tx)
    gas_price = Transaction.gas_price(new_tx)
    {executable?, affordable?} = classify_tx(new_tx, from)
    now = System.os_time(:second)

    cast(fn pool ->
      pool =
        pool
        |> drop_keys([old_key, new_key])
        |> insert_tx(new_key, new_tx, from, gas_price, executable?, affordable?, now)

      {:noreply, pool}
    end)
  end

  @spec flush() :: [Transaction.t()]
  def flush() do
    call(fn %{transactions: transactions}, _from ->
      {:reply, Map.values(transactions), %Chain.Pool{}}
    end)
  end

  @doc false
  @spec debug_state() :: map()
  def debug_state() do
    call(fn pool, _from ->
      {:reply,
       %{
         size: map_size(pool.transactions),
         sender_counts: pool.sender_counts,
         expiry_len: pool.expiry_len,
         exec_size: :gb_sets.size(pool.exec_set),
         unexec_size: :gb_sets.size(pool.unexec_set)
       }, pool}
    end)
  end

  defp safe_from(tx) do
    Transaction.from(tx)
  rescue
    _ -> nil
  end

  @doc false
  # Returns `{executable?, affordable?}`. Fails closed (`{false, false}`) whenever the peak
  # state can't be read, and charges at least the intrinsic tx gas so `gasLimit: 0` can't
  # spoof affordability.
  @spec classify_tx(Transaction.t(), binary() | nil, (function() -> any())) ::
          {boolean(), boolean()}
  def classify_tx(tx, from, with_state \\ &Chain.with_peak_state/1)

  def classify_tx(_tx, nil, _with_state), do: {false, false}

  def classify_tx(tx, from, with_state) do
    with_state.(fn peak_state ->
      acc = Chain.State.ensure_account(peak_state, from)

      needed =
        Transaction.value(tx) +
          max(Transaction.gas_limit(tx), @min_tx_gas) * Transaction.gas_price(tx)

      affordable? = acc.balance >= needed
      executable? = affordable? and Transaction.nonce(tx) == acc.nonce
      {executable?, affordable?}
    end)
  catch
    _, _ -> {false, false}
  end

  defp ttl_seconds() do
    case System.get_env("TX_POOL_TTL_SECONDS") do
      nil ->
        @default_ttl_seconds

      val ->
        case Integer.parse(val) do
          {n, ""} when n > 0 -> n
          _ -> @default_ttl_seconds
        end
    end
  end

  defp insert_tx(pool, key, tx, from, gas_price, executable?, affordable?, now) do
    seq = pool.next_seq + 1
    rank = if(affordable?, do: 1, else: 0)

    {exec_set, unexec_set, bucket_entry} =
      if executable? do
        entry = {gas_price, seq, key}
        {:gb_sets.add(entry, pool.exec_set), pool.unexec_set, {:exec, entry}}
      else
        entry = {rank, gas_price, seq, key}
        {pool.exec_set, :gb_sets.add(entry, pool.unexec_set), {:unexec, entry}}
      end

    meta = Map.put(pool.meta, key, {from, gas_price, seq, now, bucket_entry})
    txs = Map.put(pool.transactions, key, tx)
    expiry_q = :queue.in({now, seq, key}, pool.expiry_q)
    expiry_len = pool.expiry_len + 1

    sender_counts =
      if from != nil do
        Map.update(pool.sender_counts, from, 1, &(&1 + 1))
      else
        pool.sender_counts
      end

    %{
      pool
      | transactions: txs,
        meta: meta,
        sender_counts: sender_counts,
        exec_set: exec_set,
        unexec_set: unexec_set,
        expiry_q: expiry_q,
        expiry_len: expiry_len,
        next_seq: seq
    }
    |> prune_expiry_q()
  end

  defp drop_keys(pool, keys) do
    Enum.reduce(keys, pool, fn key, acc ->
      case Map.pop(acc.meta, key) do
        {nil, _} ->
          %{acc | transactions: Map.delete(acc.transactions, key)}

        {{from, _gp, _seq, _ts, bucket_entry}, rest_meta} ->
          {exec_set, unexec_set} =
            case bucket_entry do
              {:exec, entry} -> {:gb_sets.delete_any(entry, acc.exec_set), acc.unexec_set}
              {:unexec, entry} -> {acc.exec_set, :gb_sets.delete_any(entry, acc.unexec_set)}
            end

          sender_counts =
            if from != nil do
              case Map.get(acc.sender_counts, from, 0) do
                c when c <= 1 -> Map.delete(acc.sender_counts, from)
                c -> Map.put(acc.sender_counts, from, c - 1)
              end
            else
              acc.sender_counts
            end

          %{
            acc
            | transactions: Map.delete(acc.transactions, key),
              meta: rest_meta,
              sender_counts: sender_counts,
              exec_set: exec_set,
              unexec_set: unexec_set
          }
      end
    end)
  end

  # drop_keys/2 leaves stale `expiry_q` entries behind; bound the queue so churn (add/remove
  # cycles) can't grow it without limit while the oldest entry is still live.
  defp prune_expiry_q(%{expiry_len: len} = pool) when len > 2 * @max_pool_size do
    live =
      :queue.filter(
        fn {_ts, seq, key} ->
          match?({_from, _gp, ^seq, _entry_ts, _bucket}, Map.get(pool.meta, key))
        end,
        pool.expiry_q
      )

    %{pool | expiry_q: live, expiry_len: :queue.len(live)}
  end

  defp prune_expiry_q(pool), do: pool

  defp evict_expired(pool, cutoff) do
    case :queue.out(pool.expiry_q) do
      {{:value, {ts, seq, key}}, rest} when ts < cutoff ->
        pool = %{pool | expiry_q: rest, expiry_len: max(pool.expiry_len - 1, 0)}

        case Map.get(pool.meta, key) do
          {_from, _gp, ^seq, _entry_ts, _bucket} ->
            evict_expired(drop_keys(pool, [key]), cutoff)

          _ ->
            evict_expired(pool, cutoff)
        end

      _ ->
        pool
    end
  end

  defp evict_victim(pool, new_gas_price, new_exec?, new_affordable?) do
    cond do
      not :gb_sets.is_empty(pool.unexec_set) ->
        {victim_rank, victim_gp, _seq, victim_key} = :gb_sets.smallest(pool.unexec_set)
        new_rank = if(new_affordable?, do: 1, else: 0)

        if new_exec? or new_rank > victim_rank or
             (new_rank == victim_rank and victim_gp < new_gas_price) do
          {:ok, drop_keys(pool, [victim_key])}
        else
          :full
        end

      new_exec? and not :gb_sets.is_empty(pool.exec_set) ->
        {victim_gp, _seq, victim_key} = :gb_sets.smallest(pool.exec_set)

        if victim_gp < new_gas_price do
          {:ok, drop_keys(pool, [victim_key])}
        else
          :full
        end

      true ->
        :full
    end
  end

  @doc "Returns the optimal mining proposal"
  def proposal() do
    limit = Chain.gas_limit()
    avg = Chain.average_transaction_gas()

    transactions()
    |> Enum.sort(fn a, b ->
      Transaction.gas_price(a) < Transaction.gas_price(b)
    end)
    |> Enum.take(floor(limit / avg * 1.2))
    |> Enum.sort(fn a, b -> Transaction.nonce(a) < Transaction.nonce(b) end)
  end

  @spec transactions() :: [Transaction.t()]
  def transactions() do
    call(fn pool = %{transactions: transactions}, _from ->
      {:reply, transactions, pool}
    end)
    |> Map.values()
  end

  defp call(fun, timeout \\ 5000) do
    GenServer.call(__MODULE__, fun, timeout)
  end

  def handle_call(fun, from, state) when is_function(fun) do
    fun.(state, from)
  end

  defp cast(fun) do
    GenServer.cast(__MODULE__, fun)
  end

  def handle_cast(fun, state) when is_function(fun) do
    fun.(state)
  end
end
