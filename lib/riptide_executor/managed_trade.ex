defmodule RiptideExecutor.ManagedTrade do
  @moduledoc """
  Walks one ladder trade against a Venue — the executor-side twin of
  RiptideAI.LadderRunner's walk, with the fund's entry protocol.

  One GenServer process per accepted ladder trade, registered in
  TradeRegistry under the dedupe triple {symbol, market_type,
  anchor_ts}. Started by TradeEngine via TradeSupervisor; lifecycle:

      init → :open → [late? → Oracle verdict | queue] → anchor pulse
      → verdict → entry → :walking (pulse-driven bars + 5s fill
      polls) → bank/ratchet/escalate → exit → {:stop, :normal}

  ## Accounts

  Every venue call carries the trade's `account` (%{side, master,
  agent}) — bullish ladders are routed to the LONG wallet by
  TradeEngine, bearish to SHORT. The walk never re-resolves; it uses
  the account it was started with.

  ## Modes

    - :ladder — the certified walk: bank half at each tier's TP2,
      ratchet the stop to half that TP2, escalate on timeout.
    - {:tier, h} — the single-tier trade: risk from the tier's SL,
      bank half at TP1 (= half the TP2 distance), stop to BREAKEVEN,
      the remaining half rides to full TP2 as a rung; timeout markets
      out at close. Mirrors ResultsLive's single_trade_walk.

  ## 1:1 WITH TRAINING / OUTCOME RESOLVER GRADING

  Every convention here is the executor-side twin of the certified
  grader, so a ledger record and a TradeOutcome row describe the
  SAME trade:

    - RISK ANCHOR — the tier-1 (shortest) stop defines the R unit,
      computed once at entry from the ACTUAL fill, never recomputed
      (LadderRunner: risk = entry × hd(tiers).sl_pct).
    - BANKS — half the remaining position at each tier's own TP2
      (LadderRunner bank_half).
    - RATCHET — after each bank the stop moves to half that tier's
      TP2 = tp2_pct/200 of entry (LadderRunner half_tp2_price).
    - TIMEOUTS — ABSOLUTE bar counts. The walk's bar counter NEVER
      resets; a tier times out when the absolute bar count since
      entry reaches that tier's bars (LadderRunner: m >= tier.bars).
      The final tier's bars = 2880 = the OutcomeResolver maturity
      window, so final_expiry lands exactly where the grader's
      resolved_at does.
    - TIMEOUT BREACH — at tier timeout, a close already past the new
      (tighter) stop books :timeout_stop at the close (LadderRunner
      breached? branch).
    - FINAL TIER — banks once, then rides to final_expiry; a second
      TP2 touch never re-banks (final_banked).
    - STOP ENDINGS — :stopped_no_bank before any bank,
      :stopped_after_bank after (LadderRunner stop_ending/1), so the
      ledger's ending vocabulary matches the grader's.
    - SIZING — units = close_mult × quiet_mult (LadderRunner's lev);
      dollars = total_r × capital_risked (TrackRecord).
    - TIER MODE — mirrors ResultsLive's single_trade_walk: bank half
      at TP1 (0.25·tp2_r), stop to breakeven, remaining half to full
      TP2 (0.75·tp2_r total), timeout markets out at close.

  ## HARD RULES (enforced here, pinned by test)

  1. ENTRY PROTOCOL — queue → anchor verdict → entry. Zero orders
     until the anchor candle closes; entry lands one minute after
     the anchor. EVERY SIGNAL TRADES — no skips. An anchor closing
     AGAINST the direction ("absorbed") forces close_mult ×0.5
     (the training table's worst-quartile cut). Late registration
     asks the Oracle best-effort; unavailable → trade at the
     broadcast multiple.
  2. SIZING — units = close_mult × quiet_mult from the ladder,
     capped at MAX_MULTIPLIER. Position NOTIONAL = units × 1% of
     the wallet bankroll, converted at the entry price. Floored at
     MIN_UNIT_BTC, capped at MAX_POSITION_BTC. The stop does NOT
     divide into sizing — the multiplier sizes the bet, the stop
     only measures the loss if it fires.
  3. R ACCOUNTING — position FRACTION (pos/init_qty), so a full
     stop-out is exactly -1R at any size. Banked R accumulates and
     is credited at the final close; dollars = total_r ×
     capital_risked.
  4. THE WALK — stop checked first (pessimistic: if both stop and
     bank appear filled in one poll, the stop wins and the trade
     is booked as a loss, never as a bank-then-continue). Bank half
     at each tier's tp2, ratchet the stop, escalate on timeout.
     Timeouts are ABSOLUTE bar counts — the counter never resets
     (see the 1:1 section). Tiers walk shortest horizon first,
     sorted HERE regardless of broadcast order.
  5. EXITS EXECUTE — the ledger only records exits the exchange
     actually did; a rejected exit is either handled gracefully
     (rule 10) or retried on the next poll. Never booked as a
     phantom close, never crashed into a restart.
  6. NEVER STACK — an entry fill already in the ledger means a
     previous incarnation opened this trade (restart after a
     crash): the walk REFUSES to re-open and leaves the record
     OPEN for Reconcile to flag. Exchange refusals are information,
     never crashes.
  7. REPORTING — absorbed, close_mult, quiet_mult, units, and
     capital_risked on every record, plus account_side and mode.
  8. DEADZONE — |ofi| <= 0.05 (order flow too quiet to trust the
     push) → :deadzone_skip, zero orders. A property of the signal
     itself; no verdict or multiple overrides it.
  9. NEVER UNPROTECTED — the new stop is placed BEFORE the old one
     is cancelled (a failed placement leaves the old stop
     standing). NO bare pattern matches on venue placement results
     anywhere. The poll re-places a missing stop before checking
     anything else. A stop that cannot be placed at ENTRY flattens
     the position immediately (:stop_lost); a flatten that ALSO
     fails leaves the ledger open for Reconcile + manual
     intervention, logged at 🛑🛑.
  10. GRACEFUL NETTING — a reduce-only rejection means the VENUE's
     net position may be smaller than the walk's books claim.
     READ the venue's real position: exit the actual remainder if
     partially netted, or close the books at the last known price
     with a note if netted flat. Error streams are a bug, not a
     state.
  """

  use GenServer, restart: :transient

  require Logger

  alias RiptideExecutor.Ledger

  # Poll cadence for venue fill checks. 5s is ~1/12 of the shortest
  # decision interval (1m bars) — fast enough that a stop fill is
  # booked within one bar.
  @poll_ms 5_000

  # === Public API ===

  @doc "Started by TradeSupervisor with the args tuple built in TradeEngine.execute/1."
  def start_link({venue, oracle, key, ladder, bankroll, account, mode}) do
    GenServer.start_link(
      __MODULE__,
      {venue, oracle, key, ladder, bankroll, account, mode},
      name: via(key)
    )
  end

  # :via Registry name — process-level uniqueness AND lookup by key.
  # Status and Reconcile find a live walk by key without asking the
  # supervisor. (Supervisor-level uniqueness is a separate guard —
  # the child id in TradeSupervisor.)
  defp via(key), do: {:via, Registry, {RiptideExecutor.TradeRegistry, key}}

  @doc """
  Live walk state for the console status view (Status) and
  reconciliation (Reconcile's running?/1 test).

  Catches exits: a trade dying mid-call returns {:error, :down},
  never propagates a crash into the CALLER. The 5s timeout bounds
  the call in case the walk is stuck in a slow venue request.
  """
  def state(key) do
    case Registry.lookup(RiptideExecutor.TradeRegistry, key) do
      [{pid, _}] ->
        try do
          {:ok, GenServer.call(pid, :state, 5_000)}
        catch
          :exit, _ -> {:error, :down}
        end

      [] ->
        {:error, :not_running}
    end
  end

  # === QUEUE ===

  # init defers all real work to a :open message 100ms later — the
  # process must be registered and callable before the verdict path
  # (which does venue calls) runs, or Status/Reconcile could hit a
  # nameless pid mid-init.
  @impl true
  def init({venue, oracle, key, ladder, bankroll, account, mode}) do
    Process.send_after(self(), :open, 100)

    {:ok,
     %{
       venue: venue,
       oracle: oracle,
       key: key,
       ladder: ladder,
       bankroll: bankroll,
       account: account,
       mode: mode
     }}
  end

  # Three :state clauses mirror the phases. The awaiting view shows
  # tier-1 geometry with pos 0 (nothing has happened yet); the
  # initializing clause covers the 100ms window before :open runs.

  @impl true
  def handle_call(:state, _from, %{phase: :awaiting} = s) do
    {:reply,
     %{
       phase: :awaiting,
       key: s.key,
       anchor_ts: s.anchor_ts,
       tier: 0,
       horizon: hd(s.tiers)["horizon"],
       tier_bars: hd(s.tiers)["bars"],
       bars: 0,
       pos: 0.0,
       stop: nil,
       entry: nil,
       price: s.price,
       banked: 0.0,
       final_banked: false
     }, s}
  end

  @impl true
  def handle_call(:state, _from, %{phase: :walking} = s) do
    tier = cur_tier(s)

    {:reply,
     %{
       phase: :walking,
       key: s.key,
       tier: s.tier,
       horizon: tier["horizon"],
       bars: s.bars,
       tier_bars: tier["bars"],
       pos: s.pos,
       stop: s.stop,
       banked: s.banked,
       entry: s.entry,
       price: s.price,
       final_banked: s.final_banked
     }, s}
  end

  @impl true
  def handle_call(:state, _from, s) do
    {:reply, %{phase: :initializing, key: s.key}, s}
  end

  # :open — resolve mode/tiers, subscribe, route: late registration
  # goes straight to verdict via the Oracle; on-time registration
  # queues until the anchor pulse.
  @impl true
  def handle_info(:open, s) do
    anchor =
      case s.ladder["anchor_ts"] do
        %DateTime{} = dt ->
          DateTime.truncate(dt, :second)

        other ->
          case DateTime.from_iso8601(other) do
            {:ok, dt, _} -> DateTime.truncate(dt, :second)
            _ -> floor_to_minute(DateTime.utc_now())
          end
      end

    # Subscribed to the pulse stream BEFORE any verdict runs — the
    # anchor-close pulse is what an on-time trade waits for.
    Registry.register(RiptideExecutor.PulseRegistry, :minute, nil)

    {mode, tiers} =
      case s.mode do
        {:tier, h} ->
          case Enum.find(s.ladder["tiers"] || [], &(&1["horizon"] == h)) do
            nil -> {{:tier, h}, []}
            t -> {{:tier, h}, [t]}
          end

        _ ->
          {:ladder, Enum.sort_by(s.ladder["tiers"] || [], & &1["bars"])}
      end

    s =
      Map.merge(s, %{
        dir: if(s.ladder["direction"] == "bullish", do: 1, else: -1),
        anchor_ts: anchor,
        ref_price: s.ladder["entry_price"] * 1.0,
        tiers: tiers,
        mode: mode,
        phase: :awaiting,
        stop_ref: nil,
        bank_ref: nil,
        bars: 0,
        banked: 0.0,
        price: s.ladder["entry_price"] * 1.0,
        exit_pending: nil
      })

    cond do
      tiers == [] ->
        Logger.error(
          "ManagedTrade: #{inspect(mode)} tier not in ladder — not trading #{inspect(s.key)}"
        )

        Ledger.close_trade(s.key, %{
          total_r: 0.0,
          ending: :tier_unavailable,
          closed_at: DateTime.utc_now()
        })

        {:stop, :normal, s}

      DateTime.diff(DateTime.utc_now(), anchor, :second) >= 60 ->
        # Late registration — anchor already closed, its pulse is gone
        # forever. Verdict from the Oracle best-effort; nil → trade at
        # the broadcast multiple. NO SKIPS (HARD RULE 1).
        verdict(s, s.oracle.close_at_bar(anchor))

      true ->
        Logger.info(
          "ManagedTrade: ⏳ QUEUED #{s.ladder["direction"]} #{s.ladder["symbol"]} [#{s.account.side}] — awaiting anchor bar close"
        )

        schedule_poll()
        {:noreply, s}
    end
  end

  # === PULSE ===

  # Awaiting phase: the pulse AT anchor+60s carries the anchor
  # candle's close → the verdict, then entry. A pulse arriving LATE
  # (diff > 60 — the trade queued but missed the exact pulse, e.g.
  # registered between pulses) falls back to the Oracle. Earlier
  # pulses are ignored — the anchor candle hasn't closed yet.
  @impl true
  def handle_info({:pulse, bar_ts, price}, %{phase: :awaiting} = s) do
    diff = DateTime.diff(bar_ts, s.anchor_ts, :second)

    cond do
      diff == 60 ->
        verdict(s, price)

      diff > 60 ->
        verdict(s, s.oracle.close_at_bar(s.anchor_ts))

      true ->
        {:noreply, s}
    end
  end

  # Walking phase: every pulse is one bar, and the counter is
  # ABSOLUTE from entry — it NEVER resets. A tier times out when
  # the absolute count reaches that tier's bars, exactly
  # LadderRunner's `m >= tier.bars`. A nil pulse price (data hole)
  # keeps counting bars and holds the last price — a data hole must
  # not freeze the bar count or the timeout machinery.
  @impl true
  def handle_info({:pulse, _bar_ts, price}, %{phase: :walking} = s) do
    s = %{s | bars: s.bars + 1, price: price || s.price}

    if s.bars >= cur_tier(s)["bars"] do
      tier_timeout(s)
    else
      {:noreply, s}
    end
  end

  # === POLL ===

  @impl true
  def handle_info(:poll, %{phase: :awaiting} = s) do
    # Waiting-phase polls are pure keepalive — nothing to check yet;
    # the anchor PULSE is what moves an awaiting trade, not a poll.
    schedule_poll()
    {:noreply, s}
  end

  # Pending exit: the ONLY thing left to do is execute it. Rejections
  # are handled gracefully (rule 10) or retried (rule 5).
  @impl true
  def handle_info(:poll, %{phase: :walking, exit_pending: ending} = s) when not is_nil(ending) do
    attempt_exit(s, ending)
  end

  # The normal poll — the walk's senses. Order matters and is
  # load-bearing:
  #   1. missing stop  → replace FIRST (protection before profit)
  #   2. stop filled   → trade is OVER (pessimistic check first)
  #   3. bank filled   → the walk advances
  @impl true
  def handle_info(:poll, %{phase: :walking} = s) do
    cond do
      s.stop && is_nil(s.stop_ref) ->
        # A stop placement failed earlier — re-place BEFORE anything
        # else. The position must never sit unprotected.
        replace_stop(s)

      filled?(s.venue, s.stop_ref, s.account) ->
        # The stop trigger FILLED on the venue — the position is
        # already closed there. Cancel the resting bank; book at the
        # stop's fill price. (A triggered stop converts to a market
        # order with no px — fill_price! falls back to the trigger
        # level, per the Venue contract: never book $0.)
        if s.bank_ref, do: s.venue.cancel(s.bank_ref, s.account)
        s.venue.cancel(s.stop_ref, s.account)

        price = fill_price!(s.venue, s.stop_ref, s.stop, s.account)
        book_exit(s, price, stop_ending(s))

      s.bank_ref && filled?(s.venue, s.bank_ref, s.account) ->
        if tier_tp2_pending?(s) do
          # Tier mode, after the TP1 bank: the TP2 rung closing the
          # ENTIRE remaining position just filled. Full exit at TP2 —
          # the single_trade_walk {:tp2, _} branch (0.75·tp2_r total).
          tier = cur_tier(s)
          tp2 = level(s.entry, s.dir, tier["tp2_pct"])
          s.venue.cancel(s.stop_ref, s.account)
          book_exit(s, tp2, :tp2)
        else
          bank_and_advance(s)
        end

      true ->
        schedule_poll()
        {:noreply, s}
    end
  end

  # === The anchor verdict ===

  # absorbed = the anchor candle closed AGAINST the direction
  # (for a long: close below the broadcast entry). Worst-quartile
  # close per the researched multiples table → close_mult forced to
  # ×0.5. In favor or exactly flat → the broadcast close_mult.
  defp verdict(s, anchor_close) when is_number(anchor_close) do
    absorbed? = (anchor_close - s.ref_price) * s.dir < 0.0

    if absorbed? do
      Logger.warning(
        "ManagedTrade: ⚠️ anchor candle ABSORBED the push (close #{fmt(anchor_close)} vs entry #{fmt(s.ref_price)}) — sizing to x0.5, trade proceeds"
      )
    end

    Ledger.update_trade(s.key, %{absorbed: absorbed?, anchor_close: anchor_close * 1.0})
    enter(s, absorbed?)
  end

  # Oracle unavailable — trade at the broadcast multiple. Never
  # blind: there is no skip decision anymore (HARD RULE 1).
  defp verdict(s, nil) do
    Logger.warning("ManagedTrade: anchor close unavailable — trading at the broadcast multiple")
    Ledger.update_trade(s.key, %{absorbed: nil})
    enter(s, false)
  end

  # === ENTER ===

  # HARD RULE 6 — never stack: an entry fill already in the ledger
  # means a previous incarnation opened this trade (restart after a
  # crash). Leave the record OPEN so Reconcile flags the exchange
  # state for a human; the walk exits :normal so the :transient
  # policy does NOT restart it again.
  defp enter(s, absorbed?) do
    if Ledger.fills(s.key) != [] do
      Logger.error(
        "ManagedTrade: 🛑 REFUSING to re-open #{inspect(s.key)} — entry fill already in the ledger " <>
          "(restart after crash?). Exchange state needs manual reconciliation."
      )

      {:stop, :normal, s}
    else
      do_enter(s, absorbed?)
    end
  end

  defp do_enter(s, absorbed?) do
    if deadzone?(s.ladder) do
      Logger.info(
        "ManagedTrade: ⚪ deadzone (|ofi| <= 0.05, ofi #{s.ladder["ofi"]}) — skipping, no orders"
      )

      Ledger.record_event(s.key, :deadzone_skip, %{ofi: s.ladder["ofi"]})

      Ledger.close_trade(s.key, %{
        total_r: 0.0,
        ending: :deadzone_skip,
        closed_at: DateTime.utc_now()
      })

      {:stop, :normal, s}
    else
      venue = s.venue
      side = if s.dir == 1, do: :buy, else: :sell

      cm = if absorbed?, do: 0.5, else: mult(s.ladder["close_mult"])
      qm = mult(s.ladder["quiet_mult"])

      # MULTIPLIER SIZING — 1:1 with LadderRunner's lev. Units =
      # close × quiet, capped at MAX_MULTIPLIER. Position notional =
      # units × 1% of the wallet bankroll, converted at the entry
      # price; floored at MIN_UNIT_BTC, capped at MAX_POSITION_BTC.
      units = min(cm * qm, num("MAX_MULTIPLIER", 7.5))
      qty = s.bankroll * units / 100.0 / s.ref_price
      qty = max(qty, num("MIN_UNIT_BTC", 0.001))
      qty = min(qty, num("MAX_POSITION_BTC", 100.0))

      case venue.set_leverage(s.account) do
        :ok -> :ok
        e -> Logger.warning("ManagedTrade: set_leverage — #{inspect(e)}")
      end

      case venue.place_market(%{side: side, qty: qty, reduce_only: false, tag: :entry}, s.account) do
        {:ok, entry_ref} ->
          finish_enter(s, venue, qty, cm, qm, units, absorbed?, entry_ref)

        {:error, reason} ->
          Logger.error("ManagedTrade: entry rejected — #{inspect(reason)}")
          Ledger.record_event(s.key, :entry_failed, %{reason: inspect(reason)})

          Ledger.close_trade(s.key, %{
            total_r: 0.0,
            ending: :entry_failed,
            closed_at: DateTime.utc_now()
          })

          {:stop, :normal, s}
      end
    end
  end

  # |ofi| <= 0.05 → order-flow too quiet to trust the push. A ladder
  # without an "ofi" field (older broadcasts) is never deadzoned.
  defp deadzone?(%{"ofi" => ofi}) when is_number(ofi), do: abs(ofi) <= 0.05
  defp deadzone?(_), do: false

  # Post-entry protection setup. Ordering is the safety story:
  #   1. STOP first — a failed stop placement flattens immediately
  #      (HARD RULE 9: never hold a naked position).
  #   2. BANK second — a failed bank placement degrades to "ride
  #      the stop" (bank_ref: nil is safe in the poll).
  defp finish_enter(s, venue, qty, cm, qm, units, absorbed?, entry_ref) do
    tier1 = hd(s.tiers)
    entry = fill_price!(venue, entry_ref, s.ref_price, s.account)

    risk = entry * tier1["sl_pct"] / 100.0
    stop = entry - s.dir * risk
    bank_px = level(entry, s.dir, bank_pct(s.mode, tier1))

    case venue.place_stop(
           %{side: opp(side_of(s.dir)), qty: qty, trigger_price: stop, tag: :stop},
           s.account
         ) do
      {:ok, stop_ref} ->
        bank_ref =
          case venue.place_limit(
                 %{
                   side: opp(side_of(s.dir)),
                   qty: qty / 2,
                   price: bank_px,
                   reduce_only: true,
                   tag: {:bank, tier1["horizon"]}
                 },
                 s.account
               ) do
            {:ok, ref} ->
              ref

            {:error, reason} ->
              Logger.error(
                "ManagedTrade: bank limit placement failed — #{inspect(reason)}; riding the stop (no bank rung)"
              )

              nil
          end

        capital_risked = risk * qty

        Ledger.record_fill(s.key, :entry, %{price: entry, qty: qty})

        Ledger.update_trade(s.key, %{
          entry: entry,
          close_mult: cm,
          quiet_mult: qm,
          units: units,
          capital_risked: capital_risked,
          account_side: s.account.side,
          mode: inspect(s.mode)
        })

        Logger.info("""
        ManagedTrade: OPEN #{s.ladder["direction"]} #{s.ladder["symbol"]} [#{s.account.side}]#{if absorbed?, do: "  [ABSORBED — x0.5]"}
          qty #{fmt(qty)} BTC @ $#{fmt(entry)}   units #{Float.round(units, 2)} (close x#{cm} quiet x#{qm})
          capital at risk $#{fmt(capital_risked)}   stop trigger $#{fmt(stop)}
          tier1 #{tier1["horizon"]} bank limit $#{fmt(bank_px)} (half off)
        """)

        walking =
          Map.merge(s, %{
            phase: :walking,
            entry: entry,
            risk: risk,
            init_qty: qty,
            pos: qty,
            stop: stop,
            tier: 0,
            stop_ref: stop_ref,
            bank_ref: bank_ref,
            opened_at: DateTime.utc_now(),
            final_banked: false,
            exit_pending: nil
          })

        schedule_poll()
        {:noreply, walking}

      {:error, reason} ->
        Logger.error(
          "ManagedTrade: 🛑 STOP placement failed (#{inspect(reason)}) — flattening immediately"
        )

        flatten_now(s, venue, entry, risk, qty, reason)
    end
  end

  # Emergency flatten after a failed entry stop. The double-failure
  # case (flatten ALSO rejected) is the one state that leaves real
  # money unmanaged: the ledger record is left OPEN (never closed
  # with a fabricated outcome) so Reconcile and Status's 💀 line
  # surface it, and the log is 🛑🛑 — the loudest line in the system.
  defp flatten_now(s, venue, entry, risk, qty, reason) do
    case venue.place_market(
           %{side: opp(side_of(s.dir)), qty: qty, reduce_only: true, tag: :exit},
           s.account
         ) do
      {:ok, ref} ->
        fill = fill_price!(venue, ref, entry, s.account)
        r = s.dir * (fill - entry) / risk

        Ledger.record_fill(s.key, :stop_exit, %{price: fill, qty: qty})
        Ledger.record_event(s.key, :stop_lost, %{r: r, reason: inspect(reason)})

        Ledger.close_trade(s.key, %{total_r: r, ending: :stop_lost, closed_at: DateTime.utc_now()})

      {:error, e2} ->
        Logger.error(
          "ManagedTrade: 🛑🛑 flatten ALSO failed (#{inspect(e2)}) — POSITION UNPROTECTED, MANUAL INTERVENTION REQUIRED"
        )

        Ledger.record_event(s.key, :flatten_failed, %{reason: inspect(e2)})
        # Ledger left OPEN so Reconcile flags it loudly for a human.
    end

    {:stop, :normal, s}
  end

  # === Walk internals ===

  # R for a fraction of the position at a price: position FRACTION
  # × direction × price-move / per-unit-risk. Fraction-based, so a
  # full stop-out is exactly -1R at ANY position size (HARD RULE 3).
  defp r_of(s, fraction_qty, price) do
    fraction_qty / s.init_qty * s.dir * (price - s.entry) / s.risk
  end

  # Mode-aware levels — the only place ladder and tier differ.
  # Ladder: bank at TP2, ratchet to half-TP2 (LadderRunner).
  # Tier:   bank at TP1 (= half the TP2 distance), ratchet to
  #         BREAKEVEN (ResultsLive single_trade_walk).
  defp bank_pct(:ladder, tier), do: tier["tp2_pct"]
  defp bank_pct({:tier, _}, tier), do: tier["tp2_pct"] / 2.0

  defp ratchet_pct(:ladder, tier), do: tier["tp2_pct"] / 2.0
  defp ratchet_pct({:tier, _}, _tier), do: 0.0

  defp level(entry, dir, pct), do: entry + dir * entry * pct / 100.0

  # LadderRunner stop_ending/1: a stop that fires after a bank is a
  # different ending class than a straight stop-out — the grader
  # distinguishes them, so the ledger does too.
  defp stop_ending(s), do: if(s.banked > 0.0, do: :stopped_after_bank, else: :stopped_no_bank)

  # In tier mode, after the TP1 bank has happened, the resting bank
  # rung is the full-TP2 closer for the entire remaining position.
  defp tier_tp2_pending?(%{mode: {:tier, _}, final_banked: true}), do: true
  defp tier_tp2_pending?(_), do: false

  # The bank: half the remaining position filled at this tier's
  # bank level. Books at the NOTIONAL bank price (the resting
  # limit's price — a resting maker fills AT its price).
  defp bank_and_advance(s) do
    tier = cur_tier(s)
    bank_px = level(s.entry, s.dir, bank_pct(s.mode, tier))
    new_stop = level(s.entry, s.dir, ratchet_pct(s.mode, tier))
    half = s.pos / 2
    r = r_of(s, half, bank_px)
    final? = s.mode == :tier or s.tier == length(s.tiers) - 1
    next = if final?, do: nil, else: Enum.at(s.tiers, s.tier + 1)

    # Book the money FIRST — even if everything below crashes, the
    # fill is in the journal.
    Ledger.record_fill(s.key, {:bank, tier["horizon"]}, %{price: bank_px, qty: half})
    Ledger.record_event(s.key, :bank, %{tier: tier["horizon"], r: r})

    Logger.info(
      "ManagedTrade: 💰 BANK #{tier["horizon"]} @ $#{fmt(bank_px)}  #{r_str(r)}R  stop → $#{fmt(new_stop)}"
    )

    # HARD RULE 9 — place the NEW stop first; only cancel the OLD
    # one once the new is live. If placement fails, the old stop
    # stays standing (still protective) and stop_ref is unchanged.
    stop_res =
      s.venue.place_stop(
        %{side: side_of(-s.dir), qty: s.pos - half, trigger_price: new_stop, tag: :stop},
        s.account
      )

    s2 =
      case stop_res do
        {:ok, stop_ref} ->
          s.venue.cancel(s.stop_ref, s.account)
          %{s | stop: new_stop, stop_ref: stop_ref}

        {:error, reason} ->
          Logger.error(
            "ManagedTrade: 🛑 stop re-place after bank FAILED — #{inspect(reason)}; old stop at $#{fmt(s.stop)} stays (still protective)"
          )

          s
      end

    bank_ref =
      cond do
        # Tier mode: the remaining half rides to FULL TP2 as a rung.
        s.mode == :tier ->
          tp2_full = level(s.entry, s.dir, tier["tp2_pct"])

          case s.venue.place_limit(
                 %{
                   side: side_of(-s.dir),
                   qty: s.pos - half,
                   price: tp2_full,
                   reduce_only: true,
                   tag: {:bank, tier["horizon"] <> "-tp2"}
                 },
                 s.account
               ) do
            {:ok, ref} ->
              ref

            {:error, reason} ->
              Logger.error("ManagedTrade: TP2 rung failed — #{inspect(reason)}; riding the stop")

              nil
          end

        next != nil ->
          tp2n = level(s.entry, s.dir, next["tp2_pct"])

          case s.venue.place_limit(
                 %{
                   side: side_of(-s.dir),
                   qty: half / 2,
                   price: tp2n,
                   reduce_only: true,
                   tag: {:bank, next["horizon"]}
                 },
                 s.account
               ) do
            {:ok, ref} ->
              ref

            {:error, reason} ->
              Logger.error(
                "ManagedTrade: next bank limit failed — #{inspect(reason)}; continuing without a bank rung (timeout escalation re-places)"
              )

              nil
          end

        true ->
          nil
      end

    s3 = %{
      s2
      | pos: s.pos - half,
        banked: s.banked + r,
        final_banked: s.final_banked or final?,
        # Final tier does NOT escalate past the last tier — the tier
        # index holds and the remaining position rides to expiry.
        tier: if(final?, do: s.tier, else: s.tier + 1),
        bank_ref: bank_ref
        # NOTE: bars is deliberately NOT reset. Timeouts are ABSOLUTE
        # bar counts (LadderRunner m >= tier.bars) — the 1:1 contract.
    }

    schedule_poll()
    {:noreply, s3}
  end

  # Tier budget exhausted without a bank — ABSOLUTE bar count
  # reached this tier's bars. Ladder mode: three ways out, in
  # priority order — price already breached the NEW (tighter) stop
  # → timeout_stop; final tier → final_expiry; otherwise escalate.
  # Tier mode: single tier never escalates — market out at close.
  defp tier_timeout(s) do
    tier = cur_tier(s)

    Ledger.record_event(s.key, :timeout_escalate, %{tier: tier["horizon"], bars: s.bars})

    Logger.info(
      "ManagedTrade: ⏰ tier #{tier["horizon"]} timeout at bar #{s.bars} — close $#{fmt(s.price)}"
    )

    if s.mode == :tier do
      exit_pending(s, :final_expiry)
    else
      new_stop = level(s.entry, s.dir, ratchet_pct(s.mode, tier))
      final? = s.tier == length(s.tiers) - 1

      cond do
        s.dir == 1 and s.price <= new_stop ->
          exit_pending(%{s | stop: new_stop}, :timeout_stop)

        s.dir == -1 and s.price >= new_stop ->
          exit_pending(%{s | stop: new_stop}, :timeout_stop)

        final? ->
          exit_pending(%{s | stop: new_stop}, :final_expiry)

        true ->
          escalate(s, new_stop)
      end
    end
  end

  # Timeout escalation — same ordering discipline as bank_and_advance
  # (new stop before old cancel; failures degrade, never crash).
  defp escalate(s, new_stop) do
    stop_res =
      s.venue.place_stop(
        %{side: side_of(-s.dir), qty: s.pos, trigger_price: new_stop, tag: :stop},
        s.account
      )

    s2 =
      case stop_res do
        {:ok, stop_ref} ->
          s.venue.cancel(s.stop_ref, s.account)
          if s.bank_ref, do: s.venue.cancel(s.bank_ref, s.account)
          %{s | stop: new_stop, stop_ref: stop_ref}

        {:error, reason} ->
          Logger.error(
            "ManagedTrade: 🛑 stop re-place on escalate FAILED — #{inspect(reason)}; old stop at $#{fmt(s.stop)} stays (still protective)"
          )

          s
      end

    next = Enum.at(s.tiers, s.tier + 1)
    tp2 = level(s.entry, s.dir, next["tp2_pct"])

    bank_ref =
      case s.venue.place_limit(
             %{
               side: side_of(-s.dir),
               qty: s.pos / 2,
               price: tp2,
               reduce_only: true,
               tag: {:bank, next["horizon"]}
             },
             s.account
           ) do
        {:ok, ref} ->
          ref

        {:error, reason} ->
          Logger.error(
            "ManagedTrade: bank limit on escalate failed — #{inspect(reason)}; continuing without a bank rung"
          )

          nil
      end

    Logger.info("ManagedTrade: escalate → #{next["horizon"]}   bank limit $#{fmt(tp2)}")

    # bars NOT reset — absolute counting (1:1 contract).
    s3 = %{s2 | bank_ref: bank_ref, tier: s.tier + 1}
    schedule_poll()
    {:noreply, s3}
  end

  # Missing stop on a walking trade — re-place it at the CURRENT
  # ratchet level. Called first in every poll until it succeeds.
  # A netted-away position is closed gracefully instead of retrying
  # forever (rule 10).
  defp replace_stop(%{stop: stop} = s) do
    case s.venue.place_stop(
           %{side: side_of(-s.dir), qty: s.pos, trigger_price: stop, tag: :stop},
           s.account
         ) do
      {:ok, ref} ->
        Logger.info("ManagedTrade: 🛡 stop recovered at $#{fmt(stop)}")
        schedule_poll()
        {:noreply, %{s | stop_ref: ref}}

      {:error, reason} ->
        case netting_check(s, reason) do
          {:netted, note} ->
            # The position is gone from the venue — nothing left to
            # protect. Close the books gracefully.
            cancel_resting(s)
            book_exit(s, s.price, :netted, note)

          :still_there ->
            Logger.error(
              "ManagedTrade: 🛑 stop re-place FAILED — #{inspect(reason)}; retrying next poll — POSITION UNPROTECTED"
            )

            schedule_poll()
            {:noreply, s}
        end
    end
  end

  # Netting check for the stop-replace failure path: did the venue's
  # position disappear under us? {:netted, note} → close the books
  # gracefully; :still_there → the rejection was transient.
  defp netting_check(s, _reason) do
    case venue_net_qty(s.venue, s.account) do
      net when is_number(net) ->
        actual = abs(net)

        if actual < 1.0e-6 or net * s.dir < 0.0 do
          {:netted, "position netted away on venue (venue net #{fmt(net)})"}
        else
          :still_there
        end

      _ ->
        :still_there
    end
  end

  # === EXITS EXECUTE ===

  # Timeout/expiry: mark the exit pending; the next poll (immediately,
  # via send) cancels the resting orders and MARKETS out.
  defp exit_pending(s, ending) do
    send(self(), :poll)
    {:noreply, %{s | exit_pending: ending}}
  end

  # The exit protocol inverts the entry ordering: MARKET FIRST, then
  # cancel resting orders. Rejections go through the graceful
  # netting path (rule 10) before any blind retry.
  defp attempt_exit(s, ending) do
    side = opp(side_of(s.dir))

    case s.venue.place_market(%{side: side, qty: s.pos, reduce_only: true, tag: :exit}, s.account) do
      {:ok, ref} ->
        # Exit order is ON — now clear the resting orders (harmless
        # if already gone; cancel translates already-gone to :ok).
        cancel_resting(s)

        fill = fill_price!(s.venue, ref, s.price, s.account)
        book_exit(s, fill, ending)

      {:error, reason} ->
        graceful_exit(s, ending, reason)
    end
  end

  # HARD RULE 10 — a rejected exit is not always "try again later".
  # "Reduce only order would increase position" means the venue's
  # net position is SMALLER than the walk's books claim. Read the
  # venue's real position and finish at the truth instead of
  # looping errors.
  defp graceful_exit(s, ending, reason) do
    case venue_net_qty(s.venue, s.account) do
      nil ->
        # Venue unreadable — keep retrying with the stop informed.
        Logger.error(
          "ManagedTrade: exit rejected — #{inspect(reason)}; venue position unreadable, retrying (stop still standing)"
        )

        schedule_poll()
        {:noreply, s}

      net ->
        actual = abs(net)

        cond do
          # Netted flat (or against us): the walk's position is GONE
          # from the venue. Nothing left to protect or exit — book
          # the close at the last known price and end gracefully.
          actual < 1.0e-6 or net * s.dir < 0.0 ->
            Logger.warning(
              "ManagedTrade: position netted away on venue (net #{fmt(net)}) — closing books gracefully"
            )

            cancel_resting(s)
            book_exit(s, s.price, ending, "position netted away on venue (venue net #{fmt(net)})")

          # Partially netted: exit the REAL remainder instead of
          # retrying a size the venue will keep refusing.
          actual + 1.0e-9 < s.pos ->
            Logger.warning(
              "ManagedTrade: venue holds only #{fmt(actual)} of #{fmt(s.pos)} — exiting the real remainder"
            )

            exit_real(s, ending, actual)

          # Full position still there — genuine transient rejection.
          # Retry quietly; this is the only case that loops.
          true ->
            Logger.error(
              "ManagedTrade: exit rejected — #{inspect(reason)}; retrying (stop still standing)"
            )

            schedule_poll()
            {:noreply, s}
        end
    end
  end

  # Exit the venue's ACTUAL remainder (post-netting partial case).
  defp exit_real(s, ending, actual_qty) do
    side = opp(side_of(s.dir))

    case s.venue.place_market(
           %{side: side, qty: actual_qty, reduce_only: true, tag: :exit},
           s.account
         ) do
      {:ok, ref} ->
        cancel_resting(s)
        fill = fill_price!(s.venue, ref, s.price, s.account)
        book_exit(s, fill, ending, "netted: exited the venue's real remainder #{fmt(actual_qty)}")

      {:error, reason} ->
        Logger.error("ManagedTrade: real-remainder exit rejected — #{inspect(reason)}; retrying")
        schedule_poll()
        {:noreply, s}
    end
  end

  # The venue's NET position across all entries, signed (+ long /
  # - short), or nil when the venue can't be read. Field names
  # probed across adapters: HL "szi", KuCoin "currentQty"/"size".
  defp venue_net_qty(venue, account) do
    case venue.positions(account) do
      {:ok, aps} when is_list(aps) ->
        Enum.reduce(aps, 0.0, fn ap, acc ->
          pos = ap["position"] || ap
          acc + signed_size(pos)
        end)

      _ ->
        nil
    end
  end

  defp signed_size(pos) do
    v = pos["szi"] || pos["currentQty"] || pos["size"]

    case v do
      x when is_number(x) ->
        x * 1.0

      x when is_binary(x) ->
        case Float.parse(x) do
          {f, _} -> f
          :error -> 0.0
        end

      _ ->
        0.0
    end
  end

  # Books the exit and closes the trade. `note` (optional) records
  # WHY the exit happened at this price — the netting corrections
  # live in the audit trail, not just in someone's memory.
  defp book_exit(s, price, ending, note \\ nil) do
    r = r_of(s, s.pos, price)
    total = s.banked + r

    final =
      %{total_r: total, ending: ending, closed_at: DateTime.utc_now()}
      |> then(fn m -> if note, do: Map.put(m, :note, note), else: m end)

    Ledger.record_fill(s.key, :stop_exit, %{price: price, qty: s.pos})
    Ledger.record_event(s.key, ending, %{r: r, price: price})
    Ledger.close_trade(s.key, final)

    Logger.info(
      "ManagedTrade: ═ CLOSED [#{s.account.side}] — #{ending} @ $#{fmt(price)}  #{r_str(r)}R on the exit, TOTAL #{r_str(total)}R" <>
        if(note, do: "  [#{note}]", else: "")
    )

    {:stop, :normal, s}
  end

  # Shared: cancel the walk's resting orders (harmless if gone).
  defp cancel_resting(s) do
    s.venue.cancel(s.stop_ref, s.account)
    if s.bank_ref, do: s.venue.cancel(s.bank_ref, s.account)
    :ok
  end

  # === Helpers ===

  defp cur_tier(s), do: Enum.at(s.tiers, s.tier)

  defp floor_to_minute(dt) do
    sec = DateTime.to_unix(dt, :second)
    DateTime.from_unix!(sec - rem(sec, 60), :second)
  end

  # Multiples default to ×1.0 on nil/garbage — old broadcasts without
  # the fields trade at base size rather than being rejected.
  defp mult(nil), do: 1.0
  defp mult(v) when is_number(v), do: v * 1.0
  defp mult(_), do: 1.0

  # nil ref (no order placed) is trivially not filled — keeps the
  # poll's cond clause simple for the no-bank-rung case.
  defp filled?(_venue, nil, _account), do: false

  # ERROR VISIBILITY (post-2026-10-28): an order_status failure is
  # LOGGED, not swallowed — EXCEPT :unknown_oid, which is normal
  # for instantly-filled IoC orders and logged at debug. Treat as
  # not-filled this poll.
  defp filled?(venue, ref, account) do
    case venue.order_status(ref, account) do
      {:ok, %{"filled" => filled}} ->
        filled

      {:error, :unknown_oid} ->
        Logger.debug("ManagedTrade: order #{inspect(ref)} unknown on venue (IoC already gone)")
        false

      {:error, reason} ->
        Logger.warning("ManagedTrade: order_status #{inspect(ref)} failed: #{inspect(reason)}")
        false
    end
  end

  # Fill price with fallback. fill_price nil (triggered-stop market
  # conversion, per the Venue contract) → the caller's reference
  # (trigger level for stops, broadcast entry for entries). The
  # fallback is always a defensible price; a fabricated 0.0 never is.
  defp fill_price!(venue, ref, fallback, account) do
    case venue.order_status(ref, account) do
      {:ok, %{"fill_price" => p}} when is_number(p) -> p * 1.0
      _ -> fallback
    end
  end

  defp side_of(1), do: :buy
  defp side_of(-1), do: :sell
  defp opp(:buy), do: :sell
  defp opp(:sell), do: :buy

  defp schedule_poll, do: Process.send_after(self(), :poll, @poll_ms)

  # Float env parser with silent fallback — a typo'd env var must
  # degrade to the default, never crash the walk.
  defp num(name, default) do
    case System.get_env(name) do
      nil ->
        default

      v ->
        case Float.parse(v) do
          {f, _} -> f
          :error -> default
        end
    end
  end

  defp fmt(x), do: Float.round(x * 1.0, 2) |> :erlang.float_to_binary(decimals: 2)
  defp r_str(r), do: "#{if r < 0, do: "", else: "+"}#{Float.round(r, 3)}"
end
