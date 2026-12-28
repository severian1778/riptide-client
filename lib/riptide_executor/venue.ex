defmodule RiptideExecutor.Venue do
  @moduledoc """
  The exchange contract the ManagedTrade walks the ladder against.

  A BEHAVIOUR — a pure interface, no logic, no state. Every
  exchange-specific detail lives in the adapter implementing it:

    - `RiptideExecutor.Hyperliquid.Venue` — BTC perp, asset id 0
    - `RiptideExecutor.Kucoin.Venue`      — XBTUSDTM linear futures
    - `RiptideExecutor.FakeVenue`         — deterministic test double

  ## Accounts

  Every account-touching callback takes an `account` map
  (%{side, master, agent} from RiptideExecutor.Accounts) as its
  last argument. Adapters use it to sign and to query the right
  wallet. Public market data (mark price) needs no account.

  ## order_status response shape (the walk depends on this map)

      %{
        "filled"     => boolean(),   # fully executed
        "fill_price" => float()|nil, # nil → caller falls back to its
                                     # own reference; NEVER 0.0
        "active"     => boolean()    # still resting on the venue
      }
  """

  @typedoc "Opaque venue order identifier."
  @type order_ref :: String.t()

  @typedoc "Account context from RiptideExecutor.Accounts."
  @type account :: %{
          required(:side) => String.t(),
          required(:master) => String.t(),
          required(:agent) => String.t()
        }

  @typedoc "Market order request."
  @type market_order :: %{
          side: :buy | :sell,
          qty: float(),
          reduce_only: boolean(),
          tag: :entry | :stop_exit | :timeout_exit | :exit
        }

  @typedoc "Limit order request — the bank/TP rungs."
  @type limit_order :: %{
          side: :buy | :sell,
          qty: float(),
          price: float(),
          reduce_only: boolean(),
          tag: {:bank, String.t()}
        }

  @typedoc "Stop/trigger order request — the ratchet."
  @type stop_order :: %{
          side: :buy | :sell,
          qty: float(),
          trigger_price: float(),
          tag: :stop
        }

  # === Order placement ===

  @doc "Market order (entry, or reduce-only flatten/exit). Acceptance ≠ fill; poll order_status."
  @callback place_market(market_order(), account()) :: {:ok, order_ref()} | {:error, term()}

  @doc "Resting GTC limit — the bank rungs."
  @callback place_limit(limit_order(), account()) :: {:ok, order_ref()} | {:error, term()}

  @doc "Trigger/stop order — the ratchet. Cancel + re-place to move it."
  @callback place_stop(stop_order(), account()) :: {:ok, order_ref()} | {:error, term()}

  @doc "Cancel. :ok even when the order was already gone."
  @callback cancel(order_ref(), account()) :: :ok | {:error, term()}

  # === Fill polling ===

  @doc "Has this order FULLY filled? Errors read as not-filled."
  @callback order_filled?(order_ref(), account()) :: {:ok, boolean()} | {:error, term()}

  @doc "The full poll: filled? / fill_price / active."
  @callback order_status(order_ref(), account()) :: {:ok, map()} | {:error, term()}

  # === Account reads ===

  @doc "Account balance snapshot, adapter-defined shape."
  @callback balance(account()) :: {:ok, map()} | {:error, term()}

  @doc "Open positions on the venue, adapter-defined shape."
  @callback positions(account()) :: {:ok, [map()]} | {:error, term()}

  @doc "Current mark price — public, no account needed."
  @callback mark_price() :: {:ok, float()} | {:error, term()}

  @doc "ISOLATED leverage for the traded symbol, before every entry. Best-effort."
  @callback set_leverage(account()) :: :ok | {:error, term()}
end

