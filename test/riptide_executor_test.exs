defmodule RiptideExecutorTest do
  use ExUnit.Case

  @tables ~w(exec_trades exec_fills exec_events exec_seen)a

  setup do
    ensure_ledger()
    wipe_tables()
    :ok
  end

  # Same ensure/wipe discipline as ManagedTradeTest — DETS survives
  # across mix test runs and the facade reads the same tables.
  defp ensure_ledger do
    cond do
      Process.whereis(RiptideExecutor.Ledger) != nil and
          Enum.all?(@tables, &(:dets.info(&1) != :undefined)) ->
        :ok

      Process.whereis(RiptideExecutor.Ledger) != nil ->
        GenServer.stop(RiptideExecutor.Ledger)
        {:ok, _} = RiptideExecutor.Ledger.start_link(dir: "priv/test_ledger")

      true ->
        {:ok, _} = RiptideExecutor.Ledger.start_link(dir: "priv/test_ledger")
    end
  end

  defp wipe_tables do
    Enum.each(@tables, fn t ->
      :dets.delete_all_objects(t)
      :dets.sync(t)
    end)
  end

  test "operator facade is loaded and answers" do
    assert RiptideExecutor.keys() == RiptideExecutor.Ledger.trade_keys()
  end
end

