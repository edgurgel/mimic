defmodule Mimic.CoordinatorTest do
  use ExUnit.Case, async: false

  alias Mimic.Coordinator

  test "copying modules concurrently does not register one after_suite callback per module" do
    callbacks_before = length(Application.fetch_env!(:ex_unit, :after_suite))

    [ConcurrentCopy.One, ConcurrentCopy.Two, ConcurrentCopy.Three]
    |> Enum.map(fn module -> Task.async(fn -> Mimic.copy(module) end) end)
    |> Task.await_many()

    assert length(Application.fetch_env!(:ex_unit, :after_suite)) == callbacks_before
  end

  test "reset/1 restores the module before returning" do
    {:ok, _first?} = Coordinator.mark_to_copy(ResetModule, [])
    :ok = Coordinator.ensure_copied(ResetModule)
    assert Mimic.Module.copied?(ResetModule)

    :ok = Coordinator.reset(ResetModule)

    refute Mimic.Module.copied?(ResetModule)
    assert ResetModule.add(1, 2) == 3
  end
end
