defmodule RiptideExecutor.TradeEngine do
  @moduledoc """
  Turns a ladder prediction into a managed trade.

  The single decision point between "the feed said something" and
  "real money moves". TradeEngine decides WHETHER a ladder becomes
  a trade, on WHAT venue, in WHICH wallet, and in WHAT mode.

  ## Direction → wallet

  Bullish signals trade the LONG wallet, bearish the SHORT wallet —
  RiptideExecutor.Accounts.for_direction/1 resolves the credential
  pair. The bankroll is read from THAT wallet's live account value
  at every ladder.

  ## Trade mode

  TRADE_MODE env (or trade_mode/1 at runtime): :ladder walks all
  five tiers; {:tier, horizon} trades one tier only as the single
  TP1/BE/TP2 trade. Open trades are unaffected by a mode change.

  ## Failure posture

  Every downstream refusal is information, never a crash. Nothing
  here retries — the feed re-delivers and the decision re-runs.
  """

  require Logger

  alias RiptideExecutor.{Accounts, Ledger, TradeSupervisor}

  @tiers ~w(3h 6h 12h 24h 2d)

  @doc "The tradeable entry point: a ladder payload with a \"tiers\" list."
  def execute(%{"tiers" => tiers} = ladder) when is_list(tiers) do
    log_ladder(ladder)
    key = {ladder["symbol"], ladder["market_type"], ladder["anchor_ts"]}

    if dry_run?() do
      Ledger.close_trade(key, %{
        total_r: 0.0,
        ending: :dry_run,
        closed_at: DateTime.utc_now(),
        note: "DRY_RUN=true — logged, never traded"
      })

      Logger.info("TradeEngine: DRY_RUN=true — ladder logged, closed as :dry_run")
    else
      dir = if ladder["direction"] == "bullish", do: :long, else: :short
      account = Accounts.for_direction(dir)
      mode = trade_mode()

      case venue_bankroll(account) do
        nil ->
          Logger.error(
            "TradeEngine: #{account.side} wallet balance unreadable — ladder not traded"
          )

        bankroll ->
          Logger.info("TradeEngine: routing #{ladder["direction"]} → #{account.side} wallet")

          args = {venue_module(), RiptideExecutor.Oracle, key, ladder, bankroll, account, mode}

          case TradeSupervisor.start_trade(args) do
            {:ok, pid} ->
              Logger.info(
                "TradeEngine: ManagedTrade queued #{inspect(pid)} on #{venue_name()}/#{account.side} for #{inspect(key)}"
              )

            {:error, {:already_started, pid}} ->
              Logger.warning("TradeEngine: trade already running #{inspect(pid)}")

            {:error, reason} ->
              Logger.error("TradeEngine: failed to start ManagedTrade: #{inspect(reason)}")
          end
      end
    end
  end

  def execute(other) do
    Logger.warning("TradeEngine: refusing non-ladder payload — #{inspect(other)}")
  end

  # === Trade mode ===

  @doc "Current mode: :ladder or {:tier, horizon}."
  def trade_mode, do: :persistent_term.get({__MODULE__, :trade_mode}, default_mode())

  @doc "Switch what NEW signals trade: :ladder or a tier horizon."
  def set_trade_mode(:ladder), do: put_mode(:ladder)
  def set_trade_mode(h) when h in @tiers, do: put_mode({:tier, h})
  def set_trade_mode(other), do: {:error, {:bad_mode, other}}

  defp put_mode(m) do
    :persistent_term.put({__MODULE__, :trade_mode}, m)
    Logger.info("TradeEngine: trade mode → #{inspect(m)} (new trades only)")
    :ok
  end

  defp default_mode do
    case System.get_env("TRADE_MODE", "ladder") do
      "ladder" -> :ladder
      h when h in @tiers -> {:tier, h}
      _ -> :ladder
    end
  end

  @doc "THE one resolution point for the venue adapter module."
  def venue_module do
    case venue_name() do
      "kucoin" -> RiptideExecutor.Kucoin.Venue
      _ -> RiptideExecutor.Hyperliquid.Venue
    end
  end

  @doc "The VENUE env name, defaulting to \"hyperliquid\"."
  def venue_name, do: System.get_env("VENUE", "hyperliquid")

  defp log_ladder(ladder) do
    tier_lines =
      Enum.map_join(ladder["tiers"], "\n", fn t ->
        "  #{t["horizon"]}: SL #{t["sl_pct"]}%  TP2 #{t["tp2_pct"]}%  hold #{t["bars"]}m  E[R] #{t["r_mean"]}  Kelly #{t["kelly_fraction"]}"
      end)

    Logger.info("""
    ═══ LADDER ACCEPTED ═══
    #{ladder["direction"]} #{ladder["market_type"]} @ $#{ladder["entry_price"]}
    anchor: #{ladder["anchor_ts"]}   mode: #{inspect(trade_mode())}
    risk anchor: #{ladder["risk_anchor_horizon"]}  Kelly: #{ladder["kelly_fraction"]}
    #{tier_lines}
    ═════════════════════════════════
    """)

    :ok
  end

  defp dry_run?, do: System.get_env("DRY_RUN", "true") == "true"

  # The bankroll is the DIRECTION'S wallet's live account value —
  # read fresh at every ladder, never an env constant. nil when the
  # wallet cannot be read or reports zero — the ladder is not traded.
  defp venue_bankroll(account) do
    case venue_name() do
      "kucoin" ->
        case RiptideExecutor.Kucoin.Venue.balance(account) do
          {:ok, %{"data" => %{"availBalance" => v}}} ->
            case to_number(v) do
              n when n > 0.0 -> n
              _ -> nil
            end

          _ ->
            nil
        end

      _ ->
        case RiptideExecutor.Hyperliquid.Venue.balance_detail(account) do
          {:ok, d} when is_map(d) and is_number(d.total) and d.total > 0.0 -> d.total
          _ -> nil
        end
    end
  rescue
    _ -> nil
  end

  defp to_number(v) when is_number(v), do: v * 1.0

  defp to_number(v) when is_binary(v) do
    case Float.parse(v) do
      {f, _} -> f
      :error -> 0.0
    end
  end

  defp to_number(_), do: 0.0
end

