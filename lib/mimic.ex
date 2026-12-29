defmodule Mimic do
  @moduledoc """
  Mimic is a library that simplifies the usage of mocks in Elixir.

  Mimic is mostly API compatible with [mox](https://hex.pm/packages/mox) but
  doesn't require explicit contract checking with behaviours.  It's also faster.
  You're welcome.

  Mimic works by copying your module out of the way and replacing it with one of
  it's own which can delegate calls back to the original or to a mock function
  as required.

  In order to prepare a module for mocking you must call `copy/1` with the
  module as an argument.  We suggest that you do this in your
  `test/test_helper.exs`:

  ```elixir
  Mimic.copy(Calculator)
  ExUnit.start()
  ```

  Importantly calling `copy/1` will not change the behaviour of the module. When
  writing tests you can then use `stub/3` or `expect/3` to add mocks and
  assertions.

  ## Multi-process collaboration

  Mimic supports multi-process collaboration via two mechanisms:

    1. Explicit allows.
    2. Global mode.

  Using explicit allows is generally preferred as these stubs can be run
  concurrently, whereas global mode tests must be run exclusively.

  ## Explicit allows

  Using `allow/3` you can give other processes permission to use stubs and
  expectations from where they were not defined.

  ```elixir
  test "invokes add from a process" do
    Calculator
    |> expect(:add, fn x, y -> x + y end)

    parent_pid = self()

    spawn_link(fn ->
      Calculator |> allow(parent_pid, self())
      assert Calculator.add(2, 3) == 5

      send parent_pid, :ok
    end)

    assert_receive :ok
  end
  ```

  If you are using `Task` the expectations and stubs are automatically allowed

  ## Global mode

  When set in global mode any process is able to call the stubs and expectations
  defined in your tests.

  **Warning: If using global mode you should remove `async: true` from your tests**

  Enable global mode using `set_mimic_global/1`.

  ```elixir
  setup :set_mimic_global
  setup :verify_on_exit!

  test "invokes add from a task" do
    Calculator
    |> expect(:add, fn x, y -> x + y end)

    Task.async(fn ->
      assert Calculator.add(2, 3) == 5
    end)
    |> Task.await
  end
  ```
  """
  alias ExUnit.Callbacks
  alias Mimic.{Coordinator, Server, VerificationError}

  @doc false
  defmacro __using__(_opts \\ []) do
    quote do
      import Mimic
      setup {Mimic, :verify_on_exit!}
    end
  end

  @doc """
  Define a stub function for a copied module.

  ## Arguments:

    * `module` - the name of the module in which we're adding the stub.
    * `function_name` - the name of the function we're stubbing.
    * `function` - the function to use as a replacement.

  ## Raises:

    * If `module` is not copied.
    * If `function_name` is not publicly exported from `module` with the same arity.

  ## Example

      iex> Calculator.add(2, 4)
      6

      iex> Mimic.stub(Calculator, :add, fn x, y -> x * y end)
      ...> Calculator.add(2, 4)
      8

  """
  @spec stub(module(), atom(), function()) :: module
  def stub(module, function_name, function) do
    arity = Function.info(function)[:arity]
    raise_if_not_exported_function!(module, function_name, arity)

    module
    |> Server.stub(function_name, arity, function)
    |> validate_server_response(:stub)
  end

  @doc """
  Replace all public functions in `module` with stubs.

  The stubbed functions will raise if they are called.

  ## Arguments:

    * `module` - The name of the module to stub.

  ## Raises:

    * If `module` is not copied.
    * If `function` is not called by the stubbing process.

  ## Example

      iex> Mimic.stub(Calculator)
      ...> Calculator.add(2, 4)
      ** (ArgumentError) Module Calculator has not been copied. See docs for Mimic.copy/1

  """
  @spec stub(module()) :: module()
  def stub(module) do
    module
    |> Server.stub()
    |> validate_server_response(:stub)
  end

  @doc """
  Replace all public functions in `module` with public function in `mocking_module`.

  If there's any public function in `module` that are not in `mocking_module`, it will raise if it's called

  ## Arguments:

    * `module` - The name of the module to stub.
    * `mocking_module` - The name of the mocking module to stub the original module.

  ## Raises:

    * If `module` is not copied.
    * If `function` is not called by the stubbing process.

  ## Example
      defmodule InverseCalculator do
        def add(a, b), do: a - b
      end

      iex> Mimic.stub_with(Calculator, InverseCalculator)
      ...> Calculator.add(2, 4)
      ...> -2

  """
  @spec stub_with(module(), module()) :: module()
  def stub_with(module, mocking_module) do
    raise_if_module_not_defined!(mocking_module)

    module
    |> Server.stub_with(mocking_module)
    |> validate_server_response(:stub)
  end

  @doc """
  Define a stub which must be called within an example.

  This function is almost identical to `stub/3` except that the replacement
  function must be called within the lifetime of the calling `pid` (i.e. the
  test example).

  Once the expectation is fulfilled any calls to this MFA will raise an error
  unless there is a stub through `stub/3`

  ## Arguments:

    * `module` - the name of the module in which we're adding the stub.
    * `function_name` - the name of the function we're stubbing.
    * `function` - the function to use as a replacement.

  ## Raises:

    * If `module` is not copied.
    * If `function_name` is not publicly exported from `module` with the same
      arity.
    * If `function` is not called by the stubbing process.

  ## Example

      iex> Calculator.add(2, 4)
      6

      iex> Mimic.expect(Calculator, :add, fn x, y -> x * y end)
      ...> Calculator.add(2, 4)
      8
  """
  @spec expect(atom, atom, non_neg_integer, function) :: module
  def expect(module, fn_name, num_calls \\ 1, func)

  def expect(_module, _fn_name, 0, _func) do
    raise ArgumentError, "Expecting 0 calls should be done through Mimic.reject/1"
  end

  def expect(module, fn_name, num_calls, func)
      when is_atom(module) and is_atom(fn_name) and is_integer(num_calls) and num_calls >= 1 and
             is_function(func) do
    arity = Function.info(func)[:arity]
    raise_if_not_exported_function!(module, fn_name, arity)

    module
    |> Server.expect(fn_name, arity, num_calls, func)
    |> validate_server_response(:expect)
  end

  @doc """
  Define a stub which must not be called.

  This function allows you do define a stub which must not be called during the
  course of this test.  If it is called then the verification step will raise.

  ## Arguments:

    * `function` - A capture of the function which must not be called.

  ## Raises:

    * If `function` is called by the stubbing process while calling `verify!/1`.

  ## Example:

      iex> Mimic.reject(&Calculator.add/2)
      Calculator

  """
  @spec reject(function) :: module
  def reject(function) when is_function(function) do
    fun_info = Function.info(function)
    arity = fun_info[:arity]
    module = fun_info[:module]
    fn_name = fun_info[:name]
    raise_if_not_exported_function!(module, fn_name, arity)

    module
    |> Server.expect(fn_name, arity, 0, function)
    |> validate_server_response(:reject)
  end

  @doc """
  Define a stub which must not be called.

  This function allows you do define a stub which must not be called during the
  course of this test.  If it is called then the verification step will raise.

  ## Arguments:

    * `module` - the name of the module in which we're adding the stub.
    * `function_name` - the name of the function we're stubbing.
    * `arity` - the arity of the function we're stubbing.

  ## Raises:

    * If `function` is called by the stubbing process while calling `verify!/1`.

  ## Example:

      iex> Mimic.reject(Calculator, :add, 2)
      Calculator

  """
  @spec reject(module, atom, non_neg_integer) :: module
  def reject(module, function_name, arity) do
    raise_if_not_exported_function!(module, function_name, arity)
    func = Function.capture(module, function_name, arity)

    module
    |> Server.expect(function_name, arity, 0, func)
    |> validate_server_response(:reject)
  end

  @doc """
  Allow other processes to share expectations and stubs defined by another
  process.

  ## Arguments:

    * `module` - the copied module.
    * `owner_pid` - the process ID of the process which created the stub.
    * `allowed_via` - the process which should also be allowed to use this stub.
      It can be a pid, a registered name (anything `GenServer.whereis/1` accepts,
      resolved immediately), or a zero-arity function to resolve allowed pids
      lazily at time of invocation. If a function is provided, it must return a
      pid, `nil`, or a list of those.

  ## Raises:

    * If Mimic is running in global mode.
    * If a registered name does not resolve to a local pid.

  Allows other processes to share expectations and stubs defined by another
  process.

  ## Example

  ```elixir
  test "invokes add from a task" do
    Calculator
    |> expect(:add, fn x, y -> x + y end)

    parent_pid = self()

    Task.async(fn ->
      Calculator |> allow(parent_pid, self())
      assert Calculator.add(2, 3) == 5
    end)
    |> Task.await
  end
  ```

  ## Lazy (deferred) allowances

  If the process you want to allow doesn't exist yet at the time you set up
  expectations, you can pass a function instead of a pid. Until it returns the
  caller, the function is called on mock invocations from processes that are not
  otherwise allowed. Every pid it returns then becomes a regular allowance, kept
  until the owner is cleaned up, so the function is not called again for it.

  ```elixir
  test "allows a process that starts later" do
    Calculator
    |> expect(:add, fn x, y -> x + y end)
    |> allow(self(), fn -> GenServer.whereis(MyServer) end)

    start_supervised!(MyServer)
    # MyServer can now call Calculator.add and hit the expectation
  end
  ```
  """
  @spec allow(module(), pid(), pid() | GenServer.name() | (-> pid() | [pid() | nil] | nil)) ::
          module() | {:error, atom()}
  def allow(module, owner_pid, allowed_via)

  def allow(module, owner_pid, fun) when is_function(fun, 0) do
    module
    |> Server.allow_lazy(owner_pid, fun)
    |> validate_server_response(:allow)
  end

  def allow(module, owner_pid, allowed_pid) when is_pid(allowed_pid) do
    module
    |> Coordinator.allow(owner_pid, allowed_pid)
    |> validate_server_response(:allow)
  end

  def allow(module, owner_pid, name) do
    case GenServer.whereis(name) do
      pid when is_pid(pid) ->
        allow(module, owner_pid, pid)

      _ ->
        raise ArgumentError,
              "cannot allow #{inspect(name)} to use #{inspect(module)} because it does not " <>
                "resolve to a local pid. Use a function to allow a process that starts later."
    end
  end

  @doc """
  Prepare `module` for mocking.

  Ideally, don't call this function twice for the same module, but in case you do, this function
  is idempotent. It will not delete any `stub`s or `expect`s that you've set up.

  ## Arguments:

    * `module` - the name of the module to copy.
    * `opts` - Extra options

  ## Options:

    * `type_check` - Must be a boolean defaulting to `false`. If `true` the arguments and return value
      are validated against the module typespecs or the callback typespecs in case of a behaviour implementation.
  """
  @spec copy(module(), keyword) :: :ok | no_return
  def copy(module, opts \\ []) do
    with :ok <- ensure_module_not_copied(module),
         {:module, module} <- Code.ensure_compiled(module),
         {:ok, first?} <- Coordinator.mark_to_copy(module, opts) do
      if first?, do: register_suite_hook()
      :ok
    else
      {:error, {:module_already_copied, _module}} ->
        :ok

      {:error, _reason} ->
        raise ArgumentError, "Module #{inspect(module)} is not available"
    end
  end

  @doc """
  Call original implementation of a function.

  This function allows you to call the original implementation of a function,
  even if it has been stubbed, rejected or expected.

  ## Arguments:

    * `module` - the name of the module in which we're calling.
    * `function_name` - the name of the function we're calling.
    * `args` - the arguments of the function we're calling.

  ## Raises:

    * If `function_name` does not exist in `module`.

  ## Example:

      iex> Mimic.call_original(Calculator, :add, [1, 2])
      3

  """
  @spec call_original(module, atom, list) :: any
  def call_original(module, function_name, args) do
    arity = length(args)

    raise_if_not_exported_function!(module, function_name, arity)
    func = Function.capture(Mimic.Module.original(module), function_name, arity)

    Kernel.apply(func, args)
  end

  @doc """
  Verifies the current process after it exits.

  If you want to verify expectations for all tests, you can use
  `verify_on_exit!/1` as a setup callback:

  ```elixir
  setup :verify_on_exit!
  ```
  """
  @spec verify_on_exit!(map()) :: :ok | no_return()
  def verify_on_exit!(_context \\ %{}) do
    pid = self()

    Server.verify_on_exit(pid)

    Callbacks.on_exit(Mimic, fn ->
      try do
        verify!(pid)
      after
        Server.exit(pid)
      end
    end)
  end

  @doc """
  Sets the mode to private. Mocks can be set and used by the process

  ```elixir
  setup :set_mimic_private
  ```
  """
  @spec set_mimic_private(map()) :: :ok
  def set_mimic_private(_context \\ %{}), do: Coordinator.set_private_mode()

  @doc """
  Sets the mode to global. Mocks can be set and used by all processes

  ```elixir
  setup :set_mimic_global
  ```

  Must be called from the test process, since global mode is released by an
  `ExUnit.Callbacks.on_exit/2` callback. Raises otherwise.
  """
  @spec set_mimic_global(map()) :: :ok
  def set_mimic_global(_context \\ %{})

  def set_mimic_global(%{async: true}) do
    raise "Mimic cannot be set to global mode when the ExUnit case is async. " <>
            "If you want to use Mimic in global mode, remove \"async: true\" when using ExUnit.Case"
  end

  def set_mimic_global(_context) do
    owner = self()
    # Registered before the mode is taken, so a raise here leaves the mode alone.
    # Releasing is a compare-and-swap, so a callback that outlives the mode is a no-op.
    release_global_owner_on_exit(owner)
    :ok = Coordinator.set_global_mode(owner)
  end

  defp release_global_owner_on_exit(owner) do
    Callbacks.on_exit({Mimic, :global_mode}, fn ->
      Coordinator.release_global_owner(owner)
    end)
  rescue
    ArgumentError ->
      reraise "Mimic cannot be set to global mode outside of a test process. " <>
                "Global mode is released by an on_exit callback, which only the test " <>
                "process can register, so it would never be handed back.",
              __STACKTRACE__
  end

  @doc """
  Chooses the mode based on ExUnit context. If `async` is `true` then
  the mode is private, otherwise global.

  ```elixir
  setup :set_mimic_from_context
  ```
  """
  @spec set_mimic_from_context(map()) :: :ok
  def set_mimic_from_context(%{async: true}), do: set_mimic_private()
  def set_mimic_from_context(_context), do: set_mimic_global()

  @doc """
  Verify if expectations were fulfilled for a process `pid`
  """
  @spec verify!(pid()) :: :ok
  def verify!(pid \\ self()) do
    {pending, assertion_failures} = Server.verify(pid)

    messages =
      for {{module, name, arity}, num_calls, num_applied_calls} <- pending do
        mfa = Exception.format_mfa(module, name, arity)

        "  * expected #{mfa} to be invoked #{num_calls} time(s) " <>
          "but it has been called #{num_applied_calls} time(s)"
      end

    case assertion_failures do
      [{error, stacktrace} | _] ->
        reraise error, stacktrace

      [] when messages != [] ->
        raise VerificationError,
              "error while verifying mocks for #{inspect(pid)}:\n\n" <> Enum.join(messages, "\n")

      [] ->
        :ok
    end
  end

  @doc "Returns the current mode (`:global` or `:private`)"
  @spec mode() :: :private | :global
  def mode do
    Coordinator.get_mode()
  end

  @doc """
  Get the list of calls made to a mocked/stubbed function.

  This function returns a list of all arguments passed to the function during each call.
  If the function has not been mocked/stubbed or has not been called, it will raise an error.

  ## Arguments:

    * `function` - A capture of the function to get the calls for.

  ## Returns:

    * A list of lists, where each inner list contains the arguments from one call.

  ## Raises:

    * If the function has not been mocked/stubbed.
    * If the function does not exist in the module.

  ## Example:

      iex> Calculator.add(1, 2)
      3
      iex> Mimic.calls(&Calculator.add/2)
      [[1, 2]]

  """
  @spec calls(function) :: [[any]] | {:error, :atom}
  def calls(function) do
    fun_info = Function.info(function)
    module = fun_info[:module]
    fn_name = fun_info[:name]
    arity = fun_info[:arity]

    calls(module, fn_name, arity)
  end

  @doc """
  Get the list of calls made to a mocked/stubbed function.

  This function returns a list of all arguments passed to the function during each call.
  If the function has not been mocked/stubbed or has not been called, it will raise an error.

  ## Arguments:

    * `module` - the name of the module containing the function.
    * `function_name` - the name of the function.
    * `arity` - the arity of the function.

  ## Returns:

    * A list of lists, where each inner list contains the arguments from one call.

  ## Raises:

    * If the function has not been mocked/stubbed.
    * If the function does not exist in the module.

  ## Example:

      iex> Calculator.add(1, 2)
      3
      iex> Mimic.calls(Calculator, :add, 2)
      [[1, 2]]

  """
  @spec calls(module, atom, non_neg_integer) :: [[any]]
  def calls(module, function_name, arity) do
    raise_if_not_exported_function!(module, function_name, arity)

    Server.get_calls(module, function_name, arity)
    |> validate_server_response(:calls)
  end

  defp ensure_module_not_copied(module) do
    case Coordinator.marked_to_copy?(module) do
      false -> :ok
      true -> {:error, {:module_already_copied, module}}
    end
  end

  defp register_suite_hook do
    callback =
      if repeat_until_failure?(), do: &Coordinator.soft_reset/0, else: &Coordinator.reset_all/0

    ExUnit.after_suite(fn _ -> callback.() end)
  end

  defp repeat_until_failure? do
    case ExUnit.configuration()[:repeat_until_failure] do
      0 -> false
      repeat when is_integer(repeat) -> true
      _ -> false
    end
  end

  defp raise_if_not_exported_function!(module, fn_name, arity) do
    # This can return {:error, :nofile}, but we don't care about that
    Code.ensure_loaded(module)

    unless function_exported?(module, fn_name, arity) do
      raise ArgumentError, "Function #{fn_name}/#{arity} not defined for #{inspect(module)}"
    end
  end

  defp raise_if_module_not_defined!(module) do
    unless Code.ensure_loaded?(module) do
      raise ArgumentError, "Module #{inspect(module)} not defined"
    end
  end

  defp validate_server_response({:ok, module}, _action), do: module

  defp validate_server_response({:error, :not_global_owner}, :reject) do
    raise ArgumentError,
          "Reject cannot be called by the current process. Only the global owner is allowed."
  end

  defp validate_server_response({:error, :not_global_owner}, :expect) do
    raise ArgumentError,
          "Expect cannot be called by the current process. Only the global owner is allowed."
  end

  defp validate_server_response({:error, :not_global_owner}, :stub) do
    raise ArgumentError,
          "Stub cannot be called by the current process. Only the global owner is allowed."
  end

  defp validate_server_response({:error, :not_global_owner}, :allow) do
    raise ArgumentError,
          "Allow cannot be called by the current process. Only the global owner is allowed."
  end

  defp validate_server_response({:error, :global}, :allow) do
    raise ArgumentError, "Allow must not be called when mode is global."
  end

  defp validate_server_response({:error, {:module_not_copied, module}}, _action) do
    raise ArgumentError,
          "Module #{inspect(module)} has not been copied. See docs for Mimic.copy/1"
  end
end
