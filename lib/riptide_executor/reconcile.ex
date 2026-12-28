defmodule RiptideExecutor.Reconcile do
  @moduledoc """
  Books vs processes vs exchange, per trade.

  Classifications:
    - HEALTHY — ledger open AND a live walk holds the key.
    - GHOST   — ledger open, no process, and the trade's wallet is
                flat. Auto-closed as :orphan, 0R.
    - ORPHAN  — ledger open, no process, and the wallet holds a
                position. Never auto-closed; reported loudly.

  Fail-safe: an unreadable wallet counts as "position may exist".
  The trade's own wallet comes from its ledger record's
  :account_side; a record without one checks BOTH wallets.
  """

  require Logger

  alias RiptideExecutor.{Accounts, Ledger, ManagedTrade}

  @doc "Reconciles all open ledger trades. Returns %{ghosts_closed, orphans, healthy}."
  def run do
    venue = venue_module()

    results =
      Ledger.open_trades()
      |> Enum.map(fn key ->
        trade = Ledger.get_trade(key) || %{}
        account = account_for(trade)

        cond do
          running?(key) ->
            {:healthy, key}

          venue_position?(venue, account) ->
            {:orphan, key}

          true ->
            Ledger.close_trade(key, %{
              total_r: 0.0,
              ending: :orphan,
              closed_at: DateTime.utc_now(),
              note: "no live process, no venue position — bookkeeping ghost"
            })

            {:ghost, key}
        end
      end)

    summary = %{
      ghosts_closed: results |> Enum.count(&match?({:ghost, _}, &1)),
      orphans: results |> Enum.filter(&match?({:orphan, _}, &1)) |> Enum.map(&elem(&1, 1)),
      healthy: results |> Enum.filter(&match?({:healthy, _}, &1)) |> Enum.map(&elem(&1, 1))
    }

    unless summary.orphans == [] do
      Logger.error(
        "Reconcile: ORPHANED venue positions with no managing process: #{inspect(summary.orphans)}"
      )
    end

    Logger.info(
      "Reconcile: #{summary.ghosts_closed} ghosts closed, #{length(summary.healthy)} healthy, #{length(summary.orphans)} orphans"
    )

    summary
  end

  defp running?(key) do
    case ManagedTrade.state(key) do
      {:ok, _} -> true
      _ -> false
    end
  end

  defp account_for(trade) do
    case trade[:account_side] do
      side when is_binary(side) -> Accounts.side(side)
      _ -> nil
    end
  end

  # nil account (old records) → check BOTH wallets; any position
  # anywhere fails safe.
  defp venue_position?(_venue, nil), do: Accounts.all() |> Enum.any?(&position?/1)
  defp venue_position?(venue, account), do: position?(venue, account)

  defp position?(venue, account) do
    case venue.positions(account) do
      {:ok, []} -> false
      {:ok, _} -> true
      _ -> true
    end
  end

  defp position?(account), do: position?(venue_module(), account)

  # Same env read as TradeEngine.venue_module/0 — keep in sync.
  defp venue_module do
    case System.get_env("VENUE", "hyperliquid") do
      "kucoin" -> RiptideExecutor.Kucoin.Venue
      _ -> RiptideExecutor.Hyperliquid.Venue
    end
  end
end

