defmodule RiptideExecutor.FakeVenue do
  @moduledoc """
  Deterministic test venue: fills orders against a price the test
  sets. No network, no timing — fills are computed from the current
  price on every order_status/3 poll, so tests drive the walk by
  sending {:pulse, ts, price} and :poll directly to the ManagedTrade
  and asserting on the Ledger.

  The account argument is accepted on every account-touching
  callback and ignored — the fake has one shared order book, so
  tests of either wallet's walk see the same fills. Tests never
  need to distinguish LONG from SHORT; the walk's account plumbing
  is exercised by the real adapter.

  Crossing rules — identical to a canonical exchange book:

    - sell LIMIT fills when price >= level
    - buy  LIMIT fills when price <= level
    - sell STOP  triggers when price <= level
    - buy  STOP  triggers when price >= level
    - MARKET orders fill instantly at the CURRENT price, captured
      at placement time

  The fill price for a crossed limit/stop is the ORDER's level, not
  the market price — same convention as a resting maker on a real
  book. A market order's fill price is the price at placement.

  Known fidelity gaps — accepted:
    - NO partial fills (matches the walk's full-fill-only advance).
    - NO intrabar path (one price per step; tests keep each step's
      price unambiguous).
    - The GenServer owns the named ETS table only; every operation
      is a direct :ets call from the caller.
  """

  @behaviour RiptideExecutor.Venue

  use GenServer

  @table :fake_venue

  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @impl true
  def init(_) do
    case :ets.whereis(@table) do
      :undefined -> :ets.new(@table, [:set, :named_table, :public])
      _ -> :ok
    end

    reset()
    {:ok, %{}}
  end

  @doc "Wipes all orders AND resets the price to 0.0."
  def reset do
    :ets.delete_all_objects(@table)
    :ets.insert(@table, {:price, 0.0})
    :ok
  end

  @doc "THE control knob. Sets the current market price."
  def set_price(p), do: :ets.insert(@table, {:price, p * 1.0})

  @doc "Current price — the same number the crossing rules see."
  def price do
    case :ets.lookup(@table, :price) do
      [{_, p}] -> p
      [] -> 0.0
    end
  end

  @impl RiptideExecutor.Venue
  def set_leverage(_account), do: :ok

  @impl RiptideExecutor.Venue
  def place_market(%{side: side}, _account) do
    ref = ref("mkt")
    :ets.insert(@table, {ref, %{side: side, kind: :market, level: price(), tag: :entry}})
    {:ok, ref}
  end

  @impl RiptideExecutor.Venue
  def place_limit(%{side: side, price: level, tag: tag}, _account) do
    ref = ref("lmt")
    :ets.insert(@table, {ref, %{side: side, kind: :limit, level: level * 1.0, tag: tag}})
    {:ok, ref}
  end

  @impl RiptideExecutor.Venue
  def place_stop(%{side: side, trigger_price: level, tag: tag}, _account) do
    ref = ref("stp")
    :ets.insert(@table, {ref, %{side: side, kind: :stop, level: level * 1.0, tag: tag}})
    {:ok, ref}
  end

  @impl RiptideExecutor.Venue
  def cancel(ref, _account) do
    :ets.delete(@table, ref)
    :ok
  end

  @impl RiptideExecutor.Venue
  def order_status(ref, _account) do
    case :ets.lookup(@table, ref) do
      [{_, %{kind: :market} = o}] ->
        {:ok, %{"filled" => true, "fill_price" => o.level, "active" => false}}

      [{_, o}] ->
        filled = crossed?(o, price())

        {:ok,
         %{
           "filled" => filled,
           "fill_price" => if(filled, do: o.level, else: nil),
           "active" => not filled
         }}

      [] ->
        {:ok, %{"filled" => false, "fill_price" => nil, "active" => false}}
    end
  end

  @impl RiptideExecutor.Venue
  def order_filled?(ref, _account) do
    {:ok, %{"filled" => filled}} = order_status(ref, :ignored)
    {:ok, filled}
  end

  @impl RiptideExecutor.Venue
  def balance(_account), do: {:ok, %{"accountValue" => 0.0}}

  @impl RiptideExecutor.Venue
  def positions(_account), do: {:ok, []}

  @impl RiptideExecutor.Venue
  def mark_price, do: {:ok, price()}

  defp crossed?(%{kind: :limit, side: :sell, level: l}, p), do: p >= l
  defp crossed?(%{kind: :limit, side: :buy, level: l}, p), do: p <= l
  defp crossed?(%{kind: :stop, side: :sell, level: l}, p), do: p <= l
  defp crossed?(%{kind: :stop, side: :buy, level: l}, p), do: p >= l

  defp ref(prefix), do: "fake-#{prefix}-#{System.unique_integer([:positive])}"
end

