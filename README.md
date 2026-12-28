# Riptide Executor

Riptide Executor is an Elixir trading service that consumes Riptide ladder predictions and manages the resulting BTC trades on Hyperliquid or KuCoin Futures.

It is responsible for the complete execution lifecycle:

- Connects to the central Riptide prediction feed.
- Deduplicates live and backfilled ladder signals.
- Waits for the anchor candle to close before entering.
- Adjusts position sizing when the anchor candle absorbs the signal.
- Places the entry, protective stop, and profit-taking orders.
- Banks portions of the position, ratchets stops, and handles tier timeouts.
- Records trades, fills, events, and outcomes in a durable local ledger.
- Provides console tools for monitoring, reconciliation, and emergency intervention.

Only `ladder_prediction` events are traded. Legacy flat `prediction` events are ignored.

---

## Important: Hyperliquid now uses separate LONG and SHORT accounts

Hyperliquid execution uses **two credential pairs**, one for each direction:

| Signal direction | Hyperliquid account |
|---|---|
| Bullish / long | `HYPERLIQUID_LONG_*` |
| Bearish / short | `HYPERLIQUID_SHORT_*` |

Each side requires:

- The **master wallet address** whose account will hold the position.
- An **agent private key** authorized to trade for that master wallet.

The intended setup is separate LONG and SHORT wallets or accounts. This keeps directional balances, positions, margin, and reporting separate.

The old single-account variables are no longer used:

```bash
# Obsolete — do not use these for new installations
HYPERLIQUID_MASTER_ADDRESS=
HYPERLIQUID_AGENT_KEY=
```

Replace them with:

```bash
HYPERLIQUID_LONG_MASTER_ADDRESS=0x-long-master-address
HYPERLIQUID_LONG_AGENT_KEY=0x-long-agent-private-key

HYPERLIQUID_SHORT_MASTER_ADDRESS=0x-short-master-address
HYPERLIQUID_SHORT_AGENT_KEY=0x-short-agent-private-key
```

Configure both pairs before enabling live Hyperliquid trading. A bullish signal needs the LONG pair; a bearish signal needs the SHORT pair. Missing credentials for the direction being traded prevent that signal from executing correctly.

KuCoin is different: it has one credential set per deployment, and its adapter ignores the directional Hyperliquid account argument.

---

## Trading and risk behavior

The executor is designed around the following rules:

- Every fresh, non-duplicate ladder reaches the entry decision.
- No orders are sent before the anchor candle closes.
- An anchor close against the trade direction is considered **absorbed** and reduces sizing.
- Late registrations use a best-effort historical candle lookup.
- Failure to obtain the historical anchor close does not skip the trade.
- Signals with numeric `|ofi| <= 0.05` are skipped as deadzone signals.
- Entry size comes from the ladder multipliers and the live venue bankroll.
- Every opened position must receive a protective stop.
- A failed initial stop placement triggers an immediate flatten attempt.
- Stops are checked before banks during polling.
- Replacement stops are placed before old stops are cancelled.
- Rejected exits are retried or reconciled against the venue’s actual position.
- A trade is never reopened merely because its process restarted.
- R multiples, capital risked, and dollar P&L are recorded for reporting.

---

## Architecture

The main execution path is:

```text
Riptide central server
        │
        ▼
RiptideExecutor.Feed
        │
        ▼
RiptideExecutor.TradeEngine
        │
        ▼
RiptideExecutor.TradeSupervisor
        │
        ▼
RiptideExecutor.ManagedTrade
        │
        ▼
Hyperliquid.Venue or Kucoin.Venue
```

Supporting services:

```text
MarketFeed ── per-minute closed-bar pulses ──▶ ManagedTrade
Oracle ────── historical anchor close ───────▶ ManagedTrade
Ledger ────── durable trades/fills/events ───▶ all execution stages
```

### Module responsibilities

| Module | Responsibility |
|---|---|
| `RiptideExecutor.Feed` | Websocket connection, freshness checks, deduplication, ladder routing |
| `RiptideExecutor.TradeEngine` | Directional account selection, venue selection, live bankroll lookup, trade-mode selection |
| `RiptideExecutor.TradeSupervisor` | Starts and isolates one process per trade |
| `RiptideExecutor.ManagedTrade` | Entry protocol, sizing, stops, banks, timeouts, exits, and R accounting |
| `RiptideExecutor.MarketFeed` | Minute-aligned Binance closed-bar price pulses |
| `RiptideExecutor.Oracle` | Historical anchor-candle lookup for late registrations |
| `RiptideExecutor.Ledger` | Durable DETS trade journal and deduplication set |
| `RiptideExecutor.Reconcile` | Compares ledger records, running processes, and exchange positions |
| `RiptideExecutor.Status` | Live operational dashboard |
| `RiptideExecutor.TrackRecord` | Closed-trade performance reporting |
| `RiptideExecutor.Accounts` | LONG/SHORT Hyperliquid credential resolution |
| `RiptideExecutor` | Short operator-facing console commands |

Each trade runs in its own process. A failure in one trade does not directly restart other trades.

---

## Requirements

- Elixir `~> 1.18`
- Erlang/OTP compatible with that Elixir version
- A Riptide API token
- Access to the Riptide websocket server
- Access to Binance Futures public kline data
- Hyperliquid or KuCoin credentials for live trading

Install dependencies and compile:

```bash
mix deps.get
mix compile
```

Run the test suite:

```bash
mix test
```

The managed-trade tests use a deterministic fake venue and do not require live exchange orders.

---

## Configuration

Configuration is read from the process environment. A `.env` file is the conventional way to store it locally, but the file must be loaded by your shell, deployment tooling, or service manager.

Never commit real credentials. Never paste real agent keys, API secrets, passphrases, or Riptide tokens into chats or issue reports.

### Minimal dry-run configuration

```bash
RIPTIDE_API_TOKEN=paste-token-here
RIPTIDE_WS_URL=wss://api.riptideintel.com
MARKET=futures

DRY_RUN=true
VENUE=hyperliquid
HYPERLIQUID_TESTNET=true

TRADE_MODE=ladder
MAX_MULTIPLIER=4.5
```

With `DRY_RUN=true`, fresh ladders are journaled and closed as dry runs without sending entry orders.

Manual emergency commands are separate from automatic trading: `flatten/1` and `protect/2` can still send real orders when invoked explicitly.

### Live Hyperliquid configuration

```bash
RIPTIDE_API_TOKEN=paste-token-here
RIPTIDE_WS_URL=wss://api.riptideintel.com
MARKET=futures

DRY_RUN=false
VENUE=hyperliquid
HYPERLIQUID_TESTNET=false
HYPERLIQUID_LEVERAGE=10

TRADE_MODE=ladder
MAX_MULTIPLIER=4.5
MIN_UNIT_BTC=0.001
MAX_POSITION_BTC=100.0

HYPERLIQUID_LONG_MASTER_ADDRESS=0x-long-master-address
HYPERLIQUID_LONG_AGENT_KEY=0x-long-agent-private-key

HYPERLIQUID_SHORT_MASTER_ADDRESS=0x-short-master-address
HYPERLIQUID_SHORT_AGENT_KEY=0x-short-agent-private-key

LEDGER_DIR=priv/ledger
```

For testnet, keep `HYPERLIQUID_TESTNET=true` and use agents approved on testnet. For mainnet, set it to `false` and use mainnet agents. The agent keys and this setting must refer to the same Hyperliquid environment.

Hyperliquid leverage is set to **isolated** before each entry. The default is 10x.

### Live KuCoin configuration

```bash
RIPTIDE_API_TOKEN=paste-token-here
RIPTIDE_WS_URL=wss://api.riptideintel.com
MARKET=futures

DRY_RUN=false
VENUE=kucoin

TRADE_MODE=ladder
MAX_MULTIPLIER=4.5
MIN_UNIT_BTC=0.001
MAX_POSITION_BTC=100.0

KUCOIN_API_KEY=your-api-key
KUCOIN_API_SECRET=your-api-secret
KUCOIN_API_PASSPHRASE=your-api-passphrase
KUCOIN_SYMBOL=XBTUSDTM
KUCOIN_LEVERAGE=5

LEDGER_DIR=priv/ledger
```

Use KuCoin V2 API credentials with General and Trade permissions only. Do not enable withdrawals on a trading key.

---

## Environment variable reference

### Riptide connection

| Variable | Default | Meaning |
|---|---|---|
| `RIPTIDE_API_TOKEN` | None | Authentication token for the central feed. If unset, the application starts no workers and remains dormant. |
| `RIPTIDE_WS_URL` | `ws://localhost:4003` | Central Riptide websocket server. |
| `MARKET` | `futures` | Primary prediction topic. The executor also joins `predictions:spot`; setting this does not disable spot ladders. |

An invalid token does not crash the application tree. The feed logs connection failures and retries every five seconds.

### Trading controls

| Variable | Default | Meaning |
|---|---|---|
| `DRY_RUN` | `true` | `true` journals without automatic orders; `false` enables live execution. |
| `VENUE` | `hyperliquid` | Exchange adapter: `hyperliquid` or `kucoin`. |
| `TRADE_MODE` | `ladder` | `ladder`, or one tier: `3h`, `6h`, `12h`, `24h`, `2d`. |
| `MAX_MULTIPLIER` | `7.5` | Maximum multiplier used for position sizing. |
| `MIN_UNIT_BTC` | `0.001` | Minimum BTC quantity after sizing. |
| `MAX_POSITION_BTC` | `100.0` | Maximum BTC quantity after sizing and flooring. |

`MAX_UNITS` is not read by the current code. Use `MAX_MULTIPLIER`.

The executor does not use declared bankroll or Kelly-cap environment variables. In particular, `BANKROLL_USD` and `KELLY_CAP` are not current configuration knobs.

### Hyperliquid

| Variable | Default | Meaning |
|---|---|---|
| `HYPERLIQUID_TESTNET` | `true` | Selects testnet unless explicitly set to `false`. |
| `HYPERLIQUID_LEVERAGE` | `10` | Isolated leverage requested before entries. |
| `HYPERLIQUID_LONG_MASTER_ADDRESS` | None | Master account for bullish trades. |
| `HYPERLIQUID_LONG_AGENT_KEY` | None | Agent private key for the LONG master. |
| `HYPERLIQUID_SHORT_MASTER_ADDRESS` | None | Master account for bearish trades. |
| `HYPERLIQUID_SHORT_AGENT_KEY` | None | Agent private key for the SHORT master. |

The master address is public account information. The agent key is private and must be protected.

### KuCoin

| Variable | Default | Meaning |
|---|---|---|
| `KUCOIN_API_KEY` | None | KuCoin Futures API key. |
| `KUCOIN_API_SECRET` | None | KuCoin Futures API secret. |
| `KUCOIN_API_PASSPHRASE` | None | KuCoin V2 API passphrase. |
| `KUCOIN_SYMBOL` | `XBTUSDTM` | Linear USDT-margined BTC futures contract. |
| `KUCOIN_LEVERAGE` | `5` | Leverage sent with KuCoin orders. |
| `KUCOIN_BASE_URL` | KuCoin Futures API | Optional endpoint override. |

### Storage and market data

| Variable | Default | Meaning |
|---|---|---|
| `LEDGER_DIR` | `priv/ledger` | Directory containing durable DETS ledger files. |
| `BINANCE_FAPI_URL` | Binance Futures API | Optional override for minute-bar and historical-kline requests, primarily for tests or stubs. |

Use a persistent ledger directory in production.

---

## Starting the executor

Load the environment, then start an interactive session:

```bash
iex -S mix
```

The included `.iex.exs` provides:

```elixir
alias RiptideExecutor, as: R
```

Start with:

```elixir
R.help()
```

Useful initial checks:

```elixir
R.testnet?()
R.oracle()
R.status()
R.balance()
R.positions()
R.track()
```

If `RIPTIDE_API_TOKEN` is unset, the supervision tree starts with no children. This allows the same codebase to remain dormant on hosts that should not trade.

---

## Signal acceptance and deduplication

The feed is treated as at-least-once delivery. Reconnects and channel joins can therefore deliver the same ladder again.

A ladder’s identity is:

```elixir
{symbol, market_type, anchor_ts}
```

The executor:

1. Drops ladders already present in the durable seen-set.
2. Trades fresh ladders whose anchor is between zero and 120 seconds old.
3. Marks stale ladders as seen without trading them.
4. Marks fresh ladders as seen before handing them to the trade engine.

This deliberately favors losing at most one signal during a crash over executing a signal twice.

The seen-set has no TTL or automatic pruning. Preserve it when moving or restoring the ledger so restarts do not replay old trades.

---

## Entry protocol

An on-time trade initially enters a queued state and sends no orders.

When the anchor candle closes:

- A close against the signal direction is **absorbed**.
- A close in favor of the signal, or exactly at the reference entry, is not absorbed.
- The trade then proceeds to sizing and entry.

For late registration, the executor requests the historical anchor close from Binance:

- A valid close produces the normal absorbed/not-absorbed decision.
- An unavailable close produces an `absorbed: nil` reporting value and entry proceeds using the broadcast multiplier.

A missing historical verdict is therefore not a skip condition.

Deadzone signals are different: if the ladder contains a numeric `ofi` with absolute value at most `0.05`, the trade closes as `:deadzone_skip` without orders.

---

## Position sizing

Sizing uses the live bankroll read from the relevant venue account at signal time.

For Hyperliquid:

- Bullish trades read the LONG wallet.
- Bearish trades read the SHORT wallet.
- The combined perps account value and spot USDC value form the available portfolio total used by the sizing path.

For KuCoin, the available USDT balance is used.

Conceptually:

```text
close_mult = 0.5 when absorbed, otherwise the ladder's close_mult
quiet_mult = the ladder's quiet_mult

units = min(close_mult × quiet_mult, MAX_MULTIPLIER)

quantity = live_bankroll × units / 100 / reference_price
quantity = max(quantity, MIN_UNIT_BTC)
quantity = min(quantity, MAX_POSITION_BTC)
```

Missing or invalid ladder multipliers default to `1.0`.

The stop distance does not divide into position sizing. The multiplier determines the bet size; the stop determines the loss measured if the stop fires.

If the venue bankroll is unavailable or zero, the ladder is not traded.

---

## Initial risk

Immediately after entry, the executor computes risk from the actual entry fill and the shortest tier’s stop percentage:

```text
risk_per_btc = actual_entry × tier_1_sl_pct / 100
initial_stop = actual_entry - direction × risk_per_btc
capital_risked = risk_per_btc × initial_quantity
```

The entry protocol places the protective stop first and the bank limit second.

If the initial stop placement fails:

1. The executor attempts to flatten the whole position immediately.
2. If that flatten succeeds, the trade closes as `:stop_lost`.
3. If the flatten also fails, the ledger remains open and the incident is logged for manual reconciliation.

A failed bank-limit placement is less severe: the position continues with its stop but without that bank rung.

---

## Trade modes

### Full ladder mode

```bash
TRADE_MODE=ladder
```

Tiers are sorted by their bar budgets, shortest first.

The walk:

- Banks half the remaining position at the current tier’s TP2.
- Ratchets the stop according to that tier’s half-TP2 level.
- Advances through tiers without resetting the absolute bar counter.
- Escalates or exits when tier timeouts are reached.
- Banks the final tier once and lets the remainder ride to final expiry.

### Single-tier mode

```bash
TRADE_MODE=3h
```

Accepted tier values are:

```text
3h
6h
12h
24h
2d
```

Single-tier mode:

- Uses that tier’s stop for initial risk.
- Banks half at TP1, defined as half the TP2 distance.
- Moves the stop to breakeven.
- Leaves the remaining half to full TP2.
- Markets out at close if the tier times out.

Change the mode for new signals from IEx:

```elixir
RiptideExecutor.TradeEngine.set_trade_mode(:ladder)
RiptideExecutor.TradeEngine.set_trade_mode("3h")
RiptideExecutor.TradeEngine.set_trade_mode("6h")
RiptideExecutor.TradeEngine.set_trade_mode("12h")
RiptideExecutor.TradeEngine.set_trade_mode("24h")
RiptideExecutor.TradeEngine.set_trade_mode("2d")
```

Mode changes do not alter trades already running.

---

## Polling, pulses, and exits

Open trades receive:

- A venue-status poll every five seconds.
- A market-data pulse at each minute boundary.

Minute pulses advance the absolute bar counter. If Binance price retrieval fails, a pulse can carry no new price; bar counting still advances using the last known price.

During normal polling:

1. A missing stop is replaced before other checks.
2. A filled stop ends the trade.
3. A filled bank advances the walk.
4. Otherwise, polling continues.

If both stop and bank appear filled in the same polling pass, the stop wins. This is deliberately pessimistic.

Timeout and expiry exits use reduce-only market orders. If the venue rejects an exit because its actual position differs from the executor’s books, the executor reads the venue position and:

- Closes gracefully if the position has netted away.
- Exits only the real remainder if partially netted.
- Retries if the full position still exists and the venue is readable.
- Keeps retrying when the venue position is temporarily unreadable.

---

## R and dollar accounting

R is normalized by the initial position and risk. A full initial-position stop-out is therefore exactly `-1R`, regardless of BTC size.

Banked R accumulates as portions of the position close. The final outcome is:

```text
total_r = banked_r + exit_r
```

Dollar P&L for reporting is:

```text
pnl_usd = total_r × capital_risked
```

Closed trades retain their ending class, entry data, multipliers, units, capital risked, account side, mode, fills, and event journal where applicable.

The track record reports:

- Total and mean R.
- Wins, losses, scratches, and win rate.
- Best and worst trades.
- Capital risked and dollar P&L.
- Results grouped by ending.
- Recent daily R.
- Average hold time where timestamps permit.

Trades without `capital_risked`, such as dry runs and deadzone skips, contribute no dollar P&L.

---

## Operator commands

### Reading and monitoring

```elixir
R.help()
R.status()
R.track()
R.balance()
R.positions()
R.oracle()
R.testnet?()
```

| Command | Purpose |
|---|---|
| `R.status()` | Open trades, live walk state, tier progress, and oracle health |
| `R.track()` | Closed-trade scoreboard |
| `R.balance()` | Available wallet balances; Hyperliquid reports each configured side |
| `R.positions()` | Actual open venue positions |
| `R.oracle()` | Minute-bar feed health |
| `R.testnet?()` | Whether Hyperliquid is configured for testnet |

### Ledger inspection

```elixir
R.keys()
R.open()
R.trade(key)
R.fills(key)
R.log(key)
R.state(key)
```

Use `R.keys()` or `R.open()` to obtain the full trade key required by the inspection commands.

After anything unusual, read in this order:

```elixir
R.log(key)
R.fills(key)
R.trade(key)
R.state(key)
```

The event log is the trade’s chronological decision journal.

---

## Restart and crash recovery

Run reconciliation after every restart or crash:

```elixir
R.reconcile()
R.status()
R.positions()
```

Reconciliation classifies open ledger trades as:

| Classification | Meaning | Action |
|---|---|---|
| Healthy | Ledger open and a live trade process exists | None |
| Ghost | No live process and no venue position | Automatically closed as `:orphan` at 0R |
| Orphan | No live process, but a venue position exists or the wallet is unreadable | Left open and reported loudly |

Reconciliation does not automatically flatten orphaned positions.

A trade process that crashes may be restarted under its transient restartPolicy. If the ledger already contains an entry fill, the restarted process refuses to stack another entry and leaves the record open for reconciliation.

---

## Emergency commands

These commands can send real orders. They are intended for incident cleanup, not routine trading.

### Flatten a live walking trade

```elixir
R.flatten(key)
```

When a live walking state is available, flattening:

1. Determines the remaining quantity and direction.
2. Sends a reduce-only market exit.
3. Records the exit fill.
4. Calculates exit R from banked journal entries and the remaining position.
5. Closes the ledger as `:manual_close`.

This bypasses automatic dry-run behavior.

If the trade never entered, its books are closed without a position exit. If no live process exists, use venue positions and manual exchange controls to resolve the position.

### Add a manual protective stop

```elixir
R.protect(key, price)
```

This places a stop for a live walking trade’s remaining position. A failed placement leaves the position unprotected and must be treated as an incident.

---

## Common operational checks

### Nothing is connecting or trading

Check that `RIPTIDE_API_TOKEN` is set. Without it, the executor is intentionally dormant.

Repeated connection failures usually indicate an invalid token, incorrect websocket URL, unavailable server, or network problem. The feed retries automatically.

### Ladders are logged but no automatic orders are sent

Check:

```elixir
R.status()
R.track()
```

Then verify:

- `DRY_RUN` is not `true`.
- The ladder was fresh and not a duplicate.
- The signal was not in the deadzone.
- The selected trade mode’s tier exists in the ladder.
- The relevant venue bankroll was readable and positive.
- The appropriate LONG or SHORT Hyperliquid credentials are configured.

### A trade appears as `NOT RUNNING`

Run:

```elixir
R.reconcile()
R.status()
R.positions()
```

Inspect its journal and fills before taking manual action.

### The oracle is down

```elixir
R.oracle()
```

The minute-bar feed drives bar counting and current decision prices. A prolonged outage is an operational incident even if exchange connectivity remains available.

A prediction-feed outage is different: existing trades continue to use market pulses and venue polling, while new signal delivery resumes through reconnect and fresh backfill.

### Hyperliquid balance or position output omits a wallet

Console reporting only enumerates configured LONG/SHORT credential pairs. Confirm both master-address and agent-key variables for the missing side.

---

## Durable ledger and backups

The ledger uses four DETS tables:

| Table | Contents |
|---|---|
| `exec_trades` | Trade records, status, reporting fields, and final outcomes |
| `exec_fills` | Ordered entry, bank, and exit fills |
| `exec_events` | Ordered state-machine and incident events |
| `exec_seen` | Durable ladder deduplication set |

Writes pass through one ledger process and are explicitly synchronized to disk. Reads can be performed directly by status and reporting tools.

Back up the entire `LEDGER_DIR`, preferably while the executor is stopped. The trade history and the seen-set are both important:

- Trade and fill history supports reporting and incident recovery.
- Open records support reconciliation.
- The seen-set prevents old ladders from being traded again after restoration.

Do not treat the ledger directory as disposable application cache.

---

## Failure isolation

The application uses independent supervision children where practical:

- A prediction-feed outage does not restart open trades.
- A venue or trade failure is isolated to the affected trade process where possible.
- Ledger writes are serialized to prevent torn read-modify-write state.
- Public Binance failures degrade price availability rather than intentionally crashing trades.
- Historical Oracle failures return no verdict rather than crashing the entry path.

A MarketFeed outage is still significant: minute-driven walk logic can stall until pulses resume. Monitor oracle health alongside trade state.

---

## Testing

Run:

```bash
mix test
```

The managed-trade suite covers, among other behavior:

- No entry before the anchor close.
- Absorbed long and short entries.
- Exact-boundary anchor closes.
- Late registration with valid and unavailable Oracle results.
- Multiplier scaling, caps, defaults, and BTC quantity floors.
- Full ladder banking and stop ratcheting.
- Stop outcomes before and after banks.
- Timeout and final-expiry execution.
- Deadzone skips.
- Capital-risked and dollar-P&L reporting.

`FakeVenue` provides deterministic order crossing without network access. Test ledger state is isolated under `priv/test_ledger` and wiped by the test setup.

---

## Migration checklist for existing installations

Before deploying the current version:

1. Replace the old single Hyperliquid credential pair with LONG and SHORT pairs.
2. Assign the wallet used for bullish trades to `HYPERLIQUID_LONG_*`.
3. Assign the wallet used for bearish trades to `HYPERLIQUID_SHORT_*`.
4. Ensure each agent was approved for the correct master and the correct Hyperliquid network.
5. Replace `MAX_UNITS` with `MAX_MULTIPLIER`.
6. Remove reliance on `BANKROLL_USD` and `KELLY_CAP`; sizing uses live venue bankroll and multiplier-based risk.
7. Confirm `TRADE_MODE` is either `ladder` or a supported tier.
8. Confirm `HYPERLIQUID_TESTNET=false` only when using mainnet agents and intending real mainnet orders.
9. Preserve `LEDGER_DIR` and its deduplication history.
10. After startup, run:

```elixir
R.testnet?()
R.balance()
R.positions()
R.reconcile()
R.status()
```

Only then enable live trading with:

```bash
DRY_RUN=false
```

---

## Production checklist

Before leaving the executor unattended:

- `DRY_RUN` has the intended value.
- `VENUE` names the intended exchange.
- Both Hyperliquid LONG and SHORT accounts are configured when using Hyperliquid.
- Agent keys are trade-only and belong to the intended network.
- KuCoin keys have no withdrawal permission when using KuCoin.
- `MAX_MULTIPLIER`, `MIN_UNIT_BTC`, and `MAX_POSITION_BTC` have deliberate values.
- `TRADE_MODE` matches the intended strategy.
- `LEDGER_DIR` is persistent and backed up.
- `R.oracle()` reports a healthy price feed.
- `R.balance()` and `R.positions()` return the expected account state.
- `R.reconcile()` has been run after the latest restart.
- `R.status()` shows no unexpected open or non-running trades.

