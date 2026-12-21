# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2021 The Elixir Team

Code.require_file("test_helper.exs", __DIR__)

defmodule Code.CoverageTest do
  # The :coverage compiler option applies to every module compiled while it
  # is set.
  use ExUnit.Case, async: false

  import PathHelpers

  setup do
    root = tmp_path("code_coverage_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Code.put_compiler_option(:coverage, root: root, exclude: [Path.join(root, "excluded")])

    on_exit(fn ->
      Code.put_compiler_option(:coverage, nil)
      File.rm_rf!(root)
    end)

    {:ok, root: root}
  end

  test "counts the definitions that run while the project compiles", %{root: root} do
    compile(root, "helper.ex", """
    defmodule Code.CoverageTest.Helper do
      def double(x) do
        if is_integer(x), do: x * 2, else: :error
      end
    end
    """)

    compile(root, "constants.ex", """
    defmodule Code.CoverageTest.Constants do
      @four Code.CoverageTest.Helper.double(2)
      def four, do: @four
    end
    """)

    # take/1 returns a module's definitions once.
    taken = Code.Coverage.take(Code.CoverageTest.Helper)
    assert lines(taken) == %{3 => 1}
    assert arms(taken) == [[1, 0]]
  after
    purge([Code.CoverageTest.Helper, Code.CoverageTest.Constants])
  end

  test "counts macros expanded in their own module and private macros", %{root: root} do
    compile(root, "local_macros.ex", """
    defmodule Code.CoverageTest.LocalMacros do
      defmacrop halve(x) do
        quote do: div(unquote(x), 2)
      end

      defmacro triple(x) do
        if is_integer(x), do: x * 3, else: quote(do: unquote(x) * 3)
      end

      def half(x), do: halve(x)
      def nine, do: triple(3)
    end
    """)

    lines = lines(Code.Coverage.take(Code.CoverageTest.LocalMacros))
    assert lines[3] == 1
    assert lines[7] == 1
  after
    purge([Code.CoverageTest.LocalMacros])
  end

  test "keeps the definitions without probes in the debug info", %{root: root} do
    [{_, binary}] =
      compile(root, "debug_info.ex", """
      defmodule Code.CoverageTest.DebugInfo do
        def one, do: 1
      end
      """)

    {:ok, {_, [debug_info: {:debug_info_v1, backend, data}]}} =
      :beam_lib.chunks(binary, [:debug_info])

    {:ok, %{definitions: definitions}} =
      backend.debug_info(:elixir_v1, Code.CoverageTest.DebugInfo, data, [])

    refute inspect(definitions) =~ "Code.Coverage"
  after
    purge([Code.CoverageTest.DebugInfo])
  end

  test "instruments only files under the root and outside the excluded directories",
       %{root: root} do
    outside = tmp_path("code_coverage_outside_#{System.unique_integer([:positive])}")
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf!(outside) end)

    compile(outside, "outside.ex", "defmodule Code.CoverageTest.Outside, do: def(one, do: 1)")

    compile(
      root,
      "excluded/excluded.ex",
      "defmodule Code.CoverageTest.Excluded, do: def(one, do: 1)"
    )

    compile(root, "script.exs", "defmodule Code.CoverageTest.Script, do: def(one, do: 1)")

    assert Code.Coverage.take(Code.CoverageTest.Outside) == []
    assert Code.Coverage.take(Code.CoverageTest.Excluded) == []
    assert Code.Coverage.take(Code.CoverageTest.Script) == []
  after
    purge([Code.CoverageTest.Outside, Code.CoverageTest.Excluded, Code.CoverageTest.Script])
  end

  test "rejects invalid values" do
    message = "compiler option :coverage should be nil or a keyword list with :root, got: true"

    assert_raise RuntimeError, message, fn ->
      Code.put_compiler_option(:coverage, Process.get(:unused, true))
    end
  end

  defp compile(root, name, source) do
    path = Path.join(root, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, source)
    Code.compile_file(path)
  end

  # The count of each line that ran, summed over the module's definitions.
  defp lines(taken) do
    for {key, lines, _points} <- taken,
        counts = Code.Coverage.counts(key),
        {index, _file, line} <- lines,
        elem(counts, index - 1) > 0,
        reduce: %{} do
      acc -> Map.update(acc, line, elem(counts, index - 1), &(&1 + elem(counts, index - 1)))
    end
  end

  # The counts of the arms of each branch point.
  defp arms(taken) do
    for {key, _lines, points} <- taken,
        counts = Code.Coverage.counts(key),
        {_file, _line, _column, _construct, arms} <- points do
      for {_label, _line, _column, source} <- arms do
        case source do
          {:probe, index} ->
            elem(counts, index - 1)

          {:derived, reach, indexes} ->
            elem(counts, reach - 1) - Enum.sum_by(indexes, &elem(counts, &1 - 1))
        end
      end
    end
  end

  defp purge(modules) do
    for module <- modules do
      :code.purge(module)
      :code.delete(module)
    end
  end
end
