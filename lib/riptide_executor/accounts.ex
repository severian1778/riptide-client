defmodule RiptideExecutor.Accounts do
  @moduledoc """
  Direction → Hyperliquid account.

  Bullish signals trade the LONG wallet. Bearish signals trade the
  SHORT wallet. Both credential pairs come from .env:

      HYPERLIQUID_LONG_AGENT_KEY / HYPERLIQUID_LONG_MASTER_ADDRESS
      HYPERLIQUID_SHORT_AGENT_KEY / HYPERLIQUID_SHORT_MASTER_ADDRESS
  """

  @sides ~w(LONG SHORT)

  @doc "The account for a trade direction. Long-ish inputs → LONG, everything else → SHORT."
  def for_direction(dir) when dir in [:long, "bullish", "LONG", :bullish], do: side("LONG")
  def for_direction(_), do: side("SHORT")

  @doc "The account for a side name: \"LONG\" or \"SHORT\". Raises if env vars are missing."
  def side(prefix) do
    master = System.get_env("HYPERLIQUID_#{prefix}_MASTER_ADDRESS")
    agent = System.get_env("HYPERLIQUID_#{prefix}_AGENT_KEY")

    if is_nil(master) or is_nil(agent) do
      raise "missing HYPERLIQUID_#{prefix}_MASTER_ADDRESS or HYPERLIQUID_#{prefix}_AGENT_KEY in .env"
    end

    %{side: prefix, master: master, agent: agent}
  end

  @doc "Both accounts — used by console views that show every wallet."
  def all, do: Enum.map(@sides, &side/1)
end
