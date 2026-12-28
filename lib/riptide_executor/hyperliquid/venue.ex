defmodule RiptideExecutor.Hyperliquid.Venue do
  @moduledoc """
  Hyperliquid adapter for the Venue behaviour.

  Every account-touching callback takes an `account` map
  (%{side, master, agent}) and signs/queries against that wallet.

  Mapping decisions:
    - place_market  → IoC limit at a slippage-buffered mid
    - place_limit   → GTC limit (bank rungs, reduce-only)
    - place_stop    → trigger order, isMarket, tpsl "sl"
    - order_status  → info orderStatus + placement-time fill capture
    - balance       → clearinghouseState accountValue
    - positions     → clearinghouseState assetPositions
    - mark_price    → allMids "BTC" (public)
    - set_leverage  → updateLeverage, ISOLATED

  Fill-price fidelity: the placement response's avgPx is captured
  into @fill_table keyed by oid and served first by order_status/2.
  A triggered stop converts to a market order with no px — reported
  as nil, never 0.0 (the -201.9R lesson).

  Size precision: floored to szDecimals (BTC: 5) before wire
  formatting — HL REJECTS oversize ("Order has invalid size"), it
  does not truncate. Prices rounded to 5 significant figures.
  """

  require Logger

  @behaviour RiptideExecutor.Venue

  @slippage 0.005
  @fill_table :hl_fill_prices
  @sz_decimals 5

  defp asset, do: if(client().testnet?(), do: 3, else: 0)

  # === Leverage — ISOLATED, never cross ===

  @impl RiptideExecutor.Venue
  def set_leverage(account) do
    lev = String.to_integer(System.get_env("HYPERLIQUID_LEVERAGE", "10"))

    action = [
      {"type", "updateLeverage"},
      {"asset", asset()},
      {"isCross", false},
      {"leverage", lev}
    ]

    case client().exchange(action, account) do
      {:ok, _} ->
        Logger.info("HL #{account.side}: leverage set to #{lev}x ISOLATED")
        :ok

      {:error, %{"error" => e}} when is_binary(e) ->
        Logger.warning("HL #{account.side}: set_leverage — #{e}")
        {:error, e}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # === Orders ===

  @impl RiptideExecutor.Venue
  def place_market(%{side: side, qty: qty, reduce_only: ro}, account) do
    {:ok, mid} = mid_price()
    px = if side == :buy, do: mid * (1 + @slippage), else: mid * (1 - @slippage)

    do_order(side, qty, px, ioc_type(), ro, account)
  end

  @impl RiptideExecutor.Venue
  def place_limit(%{side: side, qty: qty, price: price, reduce_only: ro}, account) do
    do_order(side, qty, price, gtc_type(), ro, account)
  end

  @impl RiptideExecutor.Venue
  def place_stop(%{side: side, qty: qty, trigger_price: trigger}, account) do
    trigger_type = [
      {"trigger",
       [
         {"isMarket", true},
         {"triggerPx", px_str(trigger)},
         {"tpsl", "sl"}
       ]}
    ]

    do_order(side, qty, trigger, trigger_type, true, account)
  end

  @impl RiptideExecutor.Venue
  def cancel(oid, account) do
    action = [
      {"type", "cancel"},
      {"cancels", [[{"a", asset()}, {"o", oid}]]}
    ]

    case client().exchange(action, account) do
      {:ok, _} ->
        :ok

      {:error, %{"error" => e}} when is_binary(e) ->
        if e =~ "Order was never placed", do: :ok, else: {:error, e}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # === Fill polling ===

  @impl RiptideExecutor.Venue
  def order_status(oid, account) do
    case remembered_fill(oid) do
      {:ok, px} ->
        {:ok, %{"filled" => true, "fill_price" => px, "active" => false}}

      :none ->
        case client().order_status(oid, account) do
          {:ok, outer} ->
            inner = outer["order"] || %{}
            order = inner["order"] || inner
            status = inner["status"] || order["status"]

            raw_px = px(order["px"])
            fill_price = if is_number(raw_px) and raw_px > 0.0, do: raw_px, else: nil

            cond do
              status == "filled" ->
                {:ok, %{"filled" => true, "fill_price" => fill_price, "active" => false}}

              status == "open" ->
                {:ok, %{"filled" => false, "fill_price" => nil, "active" => true}}

              true ->
                {:ok,
                 %{
                   "filled" => false,
                   "fill_price" => nil,
                   "active" => status == "triggered"
                 }}
            end

          {:error, _} = e ->
            e
        end
    end
  end

  @impl RiptideExecutor.Venue
  def order_filled?(oid, account) do
    case order_status(oid, account) do
      {:ok, %{"filled" => f}} -> {:ok, f}
      {:error, r} -> {:error, r}
    end
  end

  # === Account ===

  @impl RiptideExecutor.Venue
  def balance(account) do
    case client().clearinghouse_state(account) do
      {:ok, %{"marginSummary" => %{"accountValue" => v}}} -> {:ok, %{"accountValue" => px(v)}}
      {:error, _} = e -> e
    end
  end

  @doc """
  Both books for one account: %{perps: %{...}, spot: %{...}, total}.
  Perps from clearinghouseState, spot from spotClearinghouseState —
  under the unified account the perps book can be near zero while
  spot collateral backs positions.
  """
  def balance_detail(account) do
    with {:ok, perps} <- client().clearinghouse_state(account),
         {:ok, spot} <- client().spot_clearinghouse_state(account) do
      perps_value = px(perps["marginSummary"]["accountValue"])
      margin_used = px(perps["marginSummary"]["totalMarginUsed"])
      withdrawable = px(perps["withdrawable"])

      spot_balances =
        (spot["balances"] || [])
        |> Enum.map(fn b -> %{coin: b["coin"], total: px(b["total"]), hold: px(b["hold"])} end)
        |> Enum.reject(&(&1.total == 0.0))

      spot_usdc =
        spot_balances
        |> Enum.filter(&(&1.coin == "USDC"))
        |> Enum.map(& &1.total)
        |> Enum.sum()

      {:ok,
       %{
         perps: %{
           account_value: perps_value,
           margin_used: margin_used,
           withdrawable: withdrawable,
           open_positions: length(perps["assetPositions"] || [])
         },
         spot: %{balances: spot_balances, usdc: spot_usdc},
         total: perps_value + spot_usdc
       }}
    else
      e -> e
    end
  end

  @doc "Boxed two-account balance for one wallet."
  def print_balance(account) do
    case balance_detail(account) do
      {:ok, d} ->
        IO.puts("""

        ╔══════════════════════════════════════════════════════════╗
        ║  💰 BALANCE #{account.side} — #{account.master}
        ╟──────────────────────────────────────────────────────────╢
        ║  ▸ PERPS
        ║     account value   $#{fmt_p(d.perps.account_value)}
        ║     margin used     $#{fmt_p(d.perps.margin_used)}
        ║     withdrawable    $#{fmt_p(d.perps.withdrawable)}
        ║     open positions  #{d.perps.open_positions}
        ║  ▸ SPOT
        """)

        if d.spot.balances == [] do
          IO.puts("║     (empty)")
        else
          Enum.each(d.spot.balances, fn b ->
            IO.puts(
              "║     #{String.pad_trailing(b.coin, 10)} #{usd(b.total)}" <>
                if(b.hold > 0.0, do: "   (#{usd(b.hold)} on hold)", else: "")
            )
          end)
        end

        IO.puts("""
        ╠══════════════════════════════════════════════════════════╣
        ║  💵 TOTAL PORTFOLIO  $#{fmt_p(d.total)}
        ╚══════════════════════════════════════════════════════════╝
        """)

        :ok

      {:error, reason} ->
        IO.puts("🛑 #{account.side} balance error: #{inspect(reason)}")
        :error
    end
  end

  @impl RiptideExecutor.Venue
  def positions(account) do
    case client().clearinghouse_state(account) do
      {:ok, %{"assetPositions" => aps}} -> {:ok, aps}
      {:error, _} = e -> e
    end
  end

  @impl RiptideExecutor.Venue
  def mark_price, do: mid_price()

  # === Console views ===

  @doc "Pretty-printed open positions for one wallet."
  def print_positions(account) do
    case positions(account) do
      {:ok, []} ->
        IO.puts("✨ #{account.side} flat — no open positions")

      {:ok, aps} ->
        IO.puts("📊 #{account.side} OPEN POSITIONS (#{length(aps)})\n")

        Enum.each(aps, fn ap ->
          pos = ap["position"]
          szi = px(pos["szi"])
          entry = px(pos["entryPx"])
          pnl = px(pos["unrealizedPnl"])
          pnl_pct = px(pos["returnOnEquity"]) * 100.0
          margin = px(pos["marginUsed"])
          notional = px(pos["positionValue"])
          lev = pos["leverage"]
          funding = px(pos["cumFunding"]["allTime"])

          dir = if szi > 0.0, do: "🟢 LONG", else: "🔴 SHORT"

          lev_str =
            case lev do
              %{"type" => t, "value" => v} -> "#{v}x #{t}"
              _ -> "?"
            end

          IO.puts("""
          ╔══════════════════════════════════════════════════════════╗
          ║  #{dir}  BTC-PERP [#{account.side}]
          ╟──────────────────────────────────────────────────────────╢
          ║   size      #{fmt_sz(szi)} BTC
          ║   entry     $#{fmt_p(entry)}
          ║   mark      $#{fmt_p(mark())}
          ║   notional  $#{fmt_p(notional)}   (#{lev_str}, margin $#{fmt_p(margin)})
          ║   pnl       #{pnl_str(pnl, pnl_pct)}
          ║   funding   $#{fmt_p(funding)} paid
          ╚══════════════════════════════════════════════════════════╝
          """)
        end)

      {:error, reason} ->
        IO.puts("🛑 #{account.side} venue error: #{inspect(reason)}")
    end

    :ok
  end

  # === Private: fill-price capture ===

  defp remember_fill(oid, px) do
    ensure_fill_table()
    :ets.insert(@fill_table, {oid, px})
  end

  defp remembered_fill(oid) do
    ensure_fill_table()

    case :ets.lookup(@fill_table, oid) do
      [{_, px}] -> {:ok, px}
      [] -> :none
    end
  end

  defp ensure_fill_table do
    case :ets.whereis(@fill_table) do
      :undefined ->
        try do
          :ets.new(@fill_table, [:set, :named_table, :public, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  # === Private: order construction ===

  defp ioc_type, do: [{"limit", [{"tif", "Ioc"}]}]
  defp gtc_type, do: [{"limit", [{"tif", "Gtc"}]}]

  # One order-shape builder. Pair-lists (not maps) — the Client signs
  # the MessagePack of this exact structure; pair-list order is fixed
  # in code, map ordering would be nondeterministic.
  defp do_order(side, qty, price, order_type, reduce_only, account) do
    order = [
      {"a", asset()},
      {"b", side == :buy},
      {"p", px_str(price)},
      {"s", sz_str(qty)},
      {"r", reduce_only},
      {"t", order_type}
    ]

    action = [
      {"type", "order"},
      {"orders", [order]},
      {"grouping", "na"}
    ]

    case client().exchange(action, account) do
      {:ok, %{"data" => %{"statuses" => [status | _]}}} ->
        unwrap_oid(status)

      {:ok, resp} ->
        {:error, {:unexpected_exchange_response, resp}}

      {:error, _} = e ->
        e
    end
  end

  defp unwrap_oid(%{"filled" => %{"oid" => oid} = filled}) when is_integer(oid) do
    case filled["avgPx"] do
      px when is_binary(px) -> remember_fill(oid, px(px))
      _ -> :ok
    end

    {:ok, oid}
  end

  defp unwrap_oid(%{"resting" => %{"oid" => oid}}) when is_integer(oid), do: {:ok, oid}
  defp unwrap_oid(%{"error" => e}), do: {:error, {:order_rejected, e}}
  defp unwrap_oid(other), do: {:error, {:unexpected_status, other}}

  defp client, do: RiptideExecutor.Hyperliquid.Client

  # === Private: helpers ===

  defp mid_price do
    case client().all_mids() do
      {:ok, %{"BTC" => mid}} -> {:ok, px(mid)}
      {:ok, _} -> {:error, :no_btc_mid}
      {:error, _} = e -> e
    end
  end

  defp mark do
    case mid_price() do
      {:ok, m} -> m
      _ -> 0.0
    end
  end

  # === Precision ===

  defp px_str(p) when is_number(p), do: sig_fig(p, 5) |> wire_float()

  defp sz_str(s) when is_number(s) do
    factor = :math.pow(10, @sz_decimals)
    wire_float(floor(s * factor) / factor)
  end

  defp sig_fig(x, n) do
    if x == +0.0 do
      0.0
    else
      exp = trunc(:math.floor(:math.log10(abs(x))))
      factor = :math.pow(10, n - 1 - exp)
      round(x * factor) / factor * 1.0
    end
  end

  defp wire_float(x) do
    case String.split(:erlang.float_to_binary(x * 1.0, decimals: 8), ".") do
      [int_part, frac] ->
        case String.trim_trailing(frac, "0") do
          "" -> int_part
          f -> int_part <> "." <> f
        end

      [only] ->
        only
    end
  end

  # === Display formatters ===

  defp pnl_str(pnl, pct) do
    icon = if pnl >= 0.0, do: "▲", else: "▼"
    "#{icon} #{if pnl >= 0, do: "+", else: ""}#{fmt_p(pnl)}  (#{pct_str(pct)})"
  end

  defp pct_str(pct), do: "#{if pct >= 0, do: "+", else: ""}#{Float.round(pct, 2)}%"

  defp fmt_sz(s), do: :erlang.float_to_binary(s * 1.0, decimals: 4)
  defp fmt_p(p), do: Float.round(p * 1.0, 2) |> :erlang.float_to_binary(decimals: 2)
  defp usd(x), do: Float.round(x * 1.0, 2) |> :erlang.float_to_binary(decimals: 2)

  defp px(v) when is_float(v), do: v
  defp px(v) when is_integer(v), do: v * 1.0

  defp px(v) when is_binary(v) do
    case Float.parse(v) do
      {f, _} -> f
      :error -> 0.0
    end
  end

  defp px(_), do: 0.0
end
