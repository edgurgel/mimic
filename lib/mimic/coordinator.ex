defmodule Mimic.Coordinator do
  use GenServer
  alias Mimic.Cover
  @moduledoc false

  # Owns everything global: the shared ETS table (owner allowances + mode flag), the
  # private/global mode switches, and the module copy/reset lifecycle. The
  # per-call dispatch path never goes through this process.

  defmodule State do
    @moduledoc false
    defstruct modules_beam: %{},
              modules_to_be_copied: MapSet.new(),
              modules_opts: %{},
              # whether the suite-end reset hook has been registered
              reset_registered: false,
              # whether the suite-end soft_reset hook has been registered
              soft_reset_registered: false
  end

  @long_timeout Application.compile_env(:mimic, :server_timeout, 60_000)

  # Shared table holding owner allowances and the private/global mode flag.
  @table Mimic.Coordinator

  # Lazy allowances as {module, owner_pid, fun} rows, keyed by module. Written by
  # the owner's Mimic.Server shard, read by callers on dispatch.
  @lazy_allowances_table Mimic.LazyAllowances

  @spec ensure_copied(module) :: :ok | {:error, {:module_not_copied, module}}
  def ensure_copied(module) do
    if Mimic.Module.copied?(module) do
      :ok
    else
      GenServer.call(__MODULE__, {:ensure_copied, module}, @long_timeout)
    end
  end

  @spec set_global_mode(pid) :: :ok
  def set_global_mode(owner_pid) do
    GenServer.call(__MODULE__, {:set_global_mode, owner_pid}, @long_timeout)
  end

  @spec allow(module, pid, pid) :: {:ok, module} | {:error, :global}
  def allow(module, owner_pid, allowed_pid) do
    GenServer.call(__MODULE__, {:allow, module, owner_pid, allowed_pid}, @long_timeout)
  end

  @spec release_global_owner(pid) :: :ok
  def release_global_owner(owner) do
    :ets.select_replace(@table, [{{:mode, :global, owner}, [], [{:const, {:mode, :private}}]}])
    :ok
  end

  @spec set_private_mode :: :ok
  def set_private_mode do
    GenServer.call(__MODULE__, :set_private_mode, @long_timeout)
  end

  @spec get_mode :: :private | :global
  def get_mode do
    case :ets.lookup(@table, :mode) do
      [{:mode, :private}] -> :private
      [{:mode, :global, _owner_pid}] -> :global
    end
  end

  @spec mark_to_copy(module, keyword) :: :ok | {:error, {:module_already_copied, module}}
  def mark_to_copy(module, opts) do
    GenServer.call(__MODULE__, {:mark_to_copy, module, opts}, @long_timeout)
  end

  @spec marked_to_copy?(module) :: boolean
  def marked_to_copy?(module) do
    GenServer.call(__MODULE__, {:marked_to_copy?, module}, @long_timeout)
  end

  @spec reset(module) :: :ok
  def reset(module) do
    GenServer.call(__MODULE__, {:reset, module}, @long_timeout)
  end

  # Registers the single suite-end hook that resets every copied module, idempotently.
  # Registering it here, instead of once per `Mimic.copy/2` call, keeps concurrent copies
  # from racing on `ExUnit.after_suite/1` and losing callbacks.
  @spec register_reset() :: :ok
  def register_reset do
    GenServer.call(__MODULE__, :register_reset, @long_timeout)
  end

  @spec soft_reset() :: :ok
  def soft_reset do
    GenServer.call(__MODULE__, :soft_reset, @long_timeout)
  end

  # Registers the single suite-end `soft_reset` hook, idempotently. `Mimic.copy/2`
  # is called once per copied module, but soft_reset wipes all partitions globally,
  # so we only ever need one after_suite callback regardless of module count.
  @spec register_soft_reset() :: :ok
  def register_soft_reset do
    GenServer.call(__MODULE__, :register_soft_reset, @long_timeout)
  end

  def start_link(_) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  def init([]) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ets.new(@lazy_allowances_table, [:named_table, :public, :bag, read_concurrency: true])

    :ets.insert(@table, {:mode, :private})
    {:ok, %State{}}
  end

  def handle_call({:ensure_copied, module}, _from, state) do
    case ensure_module_copied(module, state) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:set_global_mode, owner_pid}, _from, state) do
    :ets.insert(@table, {:mode, :global, owner_pid})
    {:reply, :ok, state}
  end

  def handle_call(:set_private_mode, _from, state) do
    :ets.insert(@table, {:mode, :private})
    {:reply, :ok, state}
  end

  def handle_call({:allow, module, owner_pid, allowed_pid}, _from, state) do
    case :ets.lookup(@table, :mode) do
      [{:mode, :private}] ->
        actual_owner = resolve_actual_owner(owner_pid, module)
        :ets.insert(@table, {{allowed_pid, module}, actual_owner})

        {:reply, {:ok, module}, state}

      [{:mode, :global, _global_pid}] ->
        {:reply, {:error, :global}, state}
    end
  end

  def handle_call(:soft_reset, _from, state) do
    server_partitions()
    |> Task.async_stream(
      fn pid -> GenServer.call(pid, :soft_reset, @long_timeout) end,
      ordered: false,
      timeout: @long_timeout
    )
    |> Stream.run()

    :ets.delete_all_objects(@lazy_allowances_table)
    :ets.insert(@table, {:mode, :private})
    {:reply, :ok, state}
  end

  def handle_call(:register_reset, _from, state) do
    unless state.reset_registered do
      ExUnit.after_suite(fn _ ->
        Enum.each(GenServer.call(__MODULE__, :modules_to_reset, @long_timeout), &reset/1)
      end)
    end

    {:reply, :ok, %{state | reset_registered: true}}
  end

  def handle_call(:modules_to_reset, _from, state) do
    {:reply, MapSet.to_list(state.modules_to_be_copied), state}
  end

  def handle_call(:register_soft_reset, _from, state) do
    unless state.soft_reset_registered do
      ExUnit.after_suite(fn _ -> soft_reset() end)
    end

    {:reply, :ok, %{state | soft_reset_registered: true}}
  end

  def handle_call({:reset, module}, _from, state) do
    if Mimic.Module.copied?(module), do: do_reset(module, state)

    # Clear the beam modules. This is important for umbrella apps since they'll
    # run app after app and the modules that need to be covered will change between apps
    state = %{
      state
      | modules_to_be_copied: MapSet.delete(state.modules_to_be_copied, module),
        modules_beam: Map.delete(state.modules_beam, module)
    }

    {:reply, :ok, state}
  end

  def handle_call({:marked_to_copy?, module}, _from, state) do
    {:reply, marked_to_copy?(module, state), state}
  end

  def handle_call({:mark_to_copy, module, opts}, _from, state) do
    if marked_to_copy?(module, state) do
      {:reply, {:error, {:module_already_copied, module}}, state}
    else
      # If cover is enabled call ensure_module_copied now
      # Otherwise just store the module that will be copied
      # and ensure_module_copied/2 will copy it when
      # expect, stub, or reject is called
      state = %{
        state
        | modules_to_be_copied: MapSet.put(state.modules_to_be_copied, module),
          modules_opts: Map.put(state.modules_opts, module, opts)
      }

      state =
        if Cover.enabled_for?(module) do
          {:ok, state} = ensure_module_copied(module, state)
          state
        else
          state
        end

      {:reply, :ok, state}
    end
  end

  def handle_info(msg, state) do
    IO.puts("handle_info with #{inspect(msg)} not handled")
    {:noreply, state}
  end

  defp server_partitions do
    Mimic.Server.Partitions
    |> PartitionSupervisor.which_children()
    |> Enum.map(fn {_id, pid, _type, _modules} -> pid end)
  end

  defp marked_to_copy?(module, state) do
    MapSet.member?(state.modules_to_be_copied, module)
  end

  defp do_reset(module, state) do
    case state.modules_beam[module] do
      {beam, coverdata} -> Cover.clear_module_and_import_coverdata!(module, beam, coverdata)
      _ -> Mimic.Module.clear!(module)
    end
  end

  defp ensure_module_copied(module, state) do
    cond do
      Mimic.Module.copied?(module) ->
        {:ok, state}

      MapSet.member?(state.modules_to_be_copied, module) ->
        case Mimic.Module.replace!(module, state.modules_opts[module]) do
          {beam_file, coverdata_path} ->
            modules_beam = Map.put(state.modules_beam, module, {beam_file, coverdata_path})
            {:ok, %{state | modules_beam: modules_beam}}

          :ok ->
            {:ok, state}
        end

      true ->
        {:error, {:module_not_copied, module}}
    end
  end

  # If owner_pid is itself an allowed pid (i.e. it was allowed access to
  # module by some other owner), resolve back to that ultimate owner so
  # allowances stay tied to the original owner rather than an intermediate.
  defp resolve_actual_owner(owner_pid, module) do
    case :ets.lookup(@table, {owner_pid, module}) do
      [{{^owner_pid, ^module}, actual_owner_pid}] -> actual_owner_pid
      [] -> owner_pid
    end
  end
end
