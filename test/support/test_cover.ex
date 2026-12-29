defmodule Mimic.TestCover do
  @moduledoc false

  # Exact call counts for functions of copied modules. Calls made while a module is
  # copied must be credited to the module itself (not to its `Mimic.Original.Module`
  # backup), and the reset at suite end must keep that coverage data. A count lower
  # than expected means coverage was lost. These numbers change whenever a test
  # changes how often the original implementation runs: update them then.
  @expected [
    {{Calculator, :add, 2}, 17},
    {{Calculator, :mult, 2}, 4},
    {{NoStubs, :add, 2}, 2}
  ]

  @doc false
  def start(compile_path, _opts) do
    :cover.stop()
    :cover.start()
    :cover.compile_beam_directory(compile_path |> String.to_charlist())

    fn ->
      execute()
    end
  end

  defp execute do
    {:result, results, _fail} = :cover.analyse(:calls, :function)

    expected_functions = Enum.map(@expected, fn {mfa, _count} -> mfa end)
    actual = Enum.filter(results, fn {mfa, _count} -> mfa in expected_functions end)

    original_module_results =
      Enum.filter(results, fn {{module, _, _}, _} ->
        module == Calculator.Mimic.Original.Module
      end)

    unless Enum.sort(actual) == Enum.sort(@expected) and original_module_results == [] do
      IO.puts("""
      Cover results are incorrect!
        expected: #{inspect(@expected)}
        actual:   #{inspect(actual)}
        credited to Calculator.Mimic.Original.Module (expected none): #{inspect(original_module_results)}
      """)

      throw(:test_cover_failed)
    end
  end
end
