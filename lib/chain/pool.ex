# Diode Server
# Copyright 2021-2024 Diode
# Licensed under the Diode License, Version 1.1
defmodule Chain.Pool do
  alias Chain.Transaction
  use GenServer
  defstruct transactions: %{}
  @type t :: %Chain.Pool{}

  @max_pool_size 10_000
  @max_nonce_gap 64

  def max_pool_size(), do: @max_pool_size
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
    call(fn pool = %{transactions: transactions}, _from ->
      {:reply, :ok, %{pool | transactions: Map.drop(transactions, keys)}}
    end)
  end

  @spec add_transaction(Transaction.t(), boolean()) :: Transaction.t() | {:error, :pool_full}
  def add_transaction(%Transaction{} = tx, broadcast \\ false) do
    key = Transaction.hash(tx)

    result =
      call(fn pool = %{transactions: old_txs}, _from ->
        exists = Map.has_key?(old_txs, key)

        if not exists and map_size(old_txs) >= @max_pool_size do
          {:reply, :pool_full, pool}
        else
          new_txs = Map.put(old_txs, key, tx)
          {:reply, {:ok, exists}, %{pool | transactions: new_txs}}
        end
      end)

    case result do
      :pool_full ->
        {:error, :pool_full}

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

    cast(fn pool = %{transactions: transactions} ->
      txs =
        Map.put(transactions, new_key, new_tx)
        |> Map.delete(old_key)

      {:noreply, %{pool | transactions: txs}}
    end)
  end

  @spec flush() :: [Transaction.t()]
  def flush() do
    call(fn pool = %{transactions: transactions}, _from ->
      {:reply, Map.values(transactions), %{pool | transactions: %{}}}
    end)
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
