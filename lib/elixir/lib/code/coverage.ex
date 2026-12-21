defmodule Code.Coverage do
  @moduledoc false

  # Counts the code that runs while a project compiles, for coverage tools.
  #
  # While the `:coverage` compiler option is set, every definition the
  # compiler translates into a module gets the probes Code.Coverage.Instrument
  # places, as calls to hit/2, and so does every definition the compiler
  # evaluates with `:erl_eval` while its module is still compiling: a macro
  # expanded in the module that defines it, and the local functions it calls.
  # The module's debug info keeps the definitions without probes, so a
  # coverage tool can instrument the compiled modules again when the tests
  # start and add these counts.
  #
  # The counters of a definition are keyed by `{module, kind, {name, arity},
  # hash}`, where `hash` is the `:erlang.phash2/1` of its clauses, so the
  # compiled module and the compiler evaluating the same definition count on
  # the same counters. Each key also records the file and line of each line
  # probe and the branch points of the clauses. take/1 returns the keys
  # registered for a module.
  #
  # The table is created when the option is set, in the process that sets
  # it, so the counters outlive the compiler processes.

  @table __MODULE__
  @marker Code.Coverage.Instrument.marker()

  @doc """
  Sets up the counters for the `:coverage` compiler option, `opts` being
  `[root: dir, exclude: dirs]`: definitions whose code comes from a file
  under `root`, outside every directory of `exclude`, and that isn't an
  `.exs` file are instrumented. The calling process owns the counters.
  """
  def setup(opts) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :ordered_set, read_concurrency: true])
    end

    root = trim(Keyword.fetch!(opts, :root))
    excludes = Enum.map(Keyword.get(opts, :exclude, []), &trim/1)
    :ets.insert(@table, {:included, root, excludes})
    :ok
  end

  @doc false
  # Called by elixir_erl with a module's definitions before they're
  # translated to Erlang. Elixir leaves private macros and unreachable
  # private functions out of the module, so they only get probes through
  # instrument_local/5.
  def instrument_module(%{module: module, file: file, definitions: definitions} = map) do
    included = included()

    if included.(file) do
      unreachable = Map.get(map, :unreachable, [])
      include? = fn _tuple, file -> included.(file) end

      definitions =
        for {tuple, kind, meta, clauses} = definition <- definitions do
          if kind == :defmacrop or tuple in unreachable do
            definition
          else
            {tuple, kind, meta, instrument(module, file, kind, tuple, clauses, include?)}
          end
        end

      %{map | definitions: definitions}
    else
      map
    end
  end

  @doc false
  # Called by elixir_def with a definition it evaluates while its module is
  # compiling, returning its clauses.
  def instrument_local(module, file, kind, tuple, clauses) do
    included = included()

    if included.(file) do
      include? = fn _tuple, file -> included.(file) end
      instrument(module, file, kind, tuple, clauses, include?)
    else
      clauses
    end
  end

  defp included do
    case :ets.lookup(@table, :included) do
      [{:included, root, excludes}] ->
        fn file ->
          under?(file, root) and not Enum.any?(excludes, &under?(file, &1)) and
            Path.extname(file) != ".exs"
        end

      [] ->
        fn _file -> false end
    end
  end

  defp trim(path), do: path |> Path.expand() |> String.trim_trailing("/")
  defp under?(file, dir), do: String.starts_with?(file, dir <> "/")

  defp instrument(module, file, kind, tuple, clauses, include?) do
    key = {module, kind, tuple, :erlang.phash2(clauses)}

    if instrumented = lookup(key) do
      :ets.insert(@table, {{:pending, module, key}})
      instrumented
    else
      instrument_new(key, file, kind, tuple, clauses, include?)
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, {:counters, key}) do
      [{_, _ref, clauses, _lines, _points}] -> clauses
      [] -> nil
    end
  end

  defp instrument_new({module, _, _, _} = key, file, kind, tuple, clauses, include?) do
    macros = [:defmacro, :defmacrop]

    {[{^tuple, ^kind, _meta, instrumented}], probes, branches} =
      Code.Coverage.Instrument.definitions([{tuple, kind, [], clauses}], file, include?, macros)

    line_count = length(probes)
    count = line_count + length(branches.probes)

    if count == 0 do
      clauses
    else
      escaped = Macro.escape(key)

      instrumented =
        for {meta, args, guards, body} <- instrumented do
          {meta, args, guards, Macro.postwalk(body, &replace_marker(&1, escaped, line_count))}
        end

      points =
        for {file, line, column, construct, arms} <- branches.points do
          arms =
            for {label, arm_line, arm_column, source} <- arms,
                do: {label, arm_line, arm_column, offset(source, line_count)}

          {file, line, column, construct, arms}
        end

      ref = :counters.new(count, [:write_concurrency])
      :ets.insert_new(@table, {{:counters, key}, ref, instrumented, probes, points})
      :ets.insert(@table, {{:pending, module, key}})
      lookup(key)
    end
  end

  defp offset({:probe, id}, offset), do: {:probe, offset + id}

  defp offset({:derived, reach, ids}, offset),
    do: {:derived, offset + reach, Enum.map(ids, &(offset + &1))}

  # Line probe `id` counts on index `id`, branch probe `id` on index
  # `line_count + id`. A probe with an expression becomes
  # `(var = expr; hit; var)`.
  defp replace_marker({{:., _, [@marker, kind]}, meta, [id | rest]}, key, line_count)
       when kind in [:hit, :branch] do
    index = if kind == :hit, do: id, else: line_count + id
    hit = {{:., meta, [__MODULE__, :hit]}, meta, [key, index]}

    case rest do
      [] ->
        hit

      [expr] ->
        var = {:"coverage_#{kind}_#{id}", [version: {__MODULE__, kind, id}], __MODULE__}
        {:__block__, [], [{:=, [], [var, expr]}, hit, var]}
    end
  end

  defp replace_marker(ast, _key, _line_count), do: ast

  @doc """
  Counts a hit of probe `index` of the definition `key`. A module compiled
  in another VM has no counters in this one, so its hits aren't counted.
  """
  def hit(key, index) do
    :counters.add(:ets.lookup_element(@table, {:counters, key}, 2), index, 1)
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Takes the keys registered for `module` since the last call, with their
  line probes as `[{index, file, line}]` and branch points as in
  `Code.Coverage.Instrument.definitions/4`, with arm sources as counter
  indexes.
  """
  def take(module) do
    if :ets.whereis(@table) == :undefined do
      []
    else
      pending = {{:pending, module, :"$1"}}
      keys = :ets.select(@table, [{pending, [], [:"$1"]}])
      :ets.select_delete(@table, [{pending, [], [true]}])

      for key <- keys,
          [{_, _ref, _clauses, lines, points}] <- [:ets.lookup(@table, {:counters, key})],
          do: {key, lines, points}
    end
  end

  @doc """
  The counts of the definition `key` as a tuple, or nil when it has no
  counters in this VM.
  """
  def counts(key) do
    with ref when ref != nil <- ref(key) do
      %{size: size} = :counters.info(ref)
      List.to_tuple(for i <- 1..size, do: :counters.get(ref, i))
    end
  end

  @doc """
  Sets the counters of the definition `key` to zero.
  """
  def reset(key) do
    with ref when ref != nil <- ref(key) do
      %{size: size} = :counters.info(ref)
      for i <- 1..size, do: :counters.put(ref, i, 0)
    end

    :ok
  end

  defp ref(key) do
    with tid when tid != :undefined <- :ets.whereis(@table),
         [{_, ref, _clauses, _lines, _points}] <- :ets.lookup(@table, {:counters, key}) do
      ref
    else
      _ -> nil
    end
  end
end
