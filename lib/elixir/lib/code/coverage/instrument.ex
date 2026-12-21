defmodule Code.Coverage.Instrument do
  @moduledoc false

  # Inserts line probes into the expanded Elixir definitions of a module.
  #
  # A probe is a call to `:elixir_coverage_probe.hit(id)`, or
  # `:elixir_coverage_probe.hit(id, expr)` for a probe that fires after `expr`
  # is evaluated. Code.Coverage replaces both with calls that count on
  # counters while the project compiles, and a coverage tool replaces them
  # with what it counts with when the tests run. Probes go on:
  #
  #   * every statement of a body (`def` clauses, `->` clauses, `do`/`else`/
  #     `after`/`rescue`/`catch` blocks), at the statement's first line
  #   * every call on a line no earlier probe of the same straight-line path
  #     covers, after its first argument is evaluated, so a pipeline stage
  #     only counts once its input exists
  #   * a branching construct that starts on such a line (in an argument,
  #     for example), before it runs, and a `case` whose own line is such a
  #     line (the operator of a multi-line `&&`/`||`), after its subject
  #   * `cond` conditions, `with` clauses, `for` generators and filters
  #
  # A probe is skipped when an earlier probe on the same path already counts
  # its {file, line}, so a line's count is the number of times execution
  # entered it. When a probe that runs on every path goes on a line that a
  # probe in an earlier branch may have counted (a pipeline stage inside an
  # `&&` operand, on the line of the next `&&`), the earlier probe is removed,
  # so the line isn't counted twice in one evaluation. Literal bodies carry no
  # metadata, so the literal body of a `->` clause or of a `def` clause is
  # counted on the line its body starts on in the source (see "Source"
  # below), and other literal bodies on the enclosing clause's line.
  #
  # Branch probes are calls to `:elixir_coverage_probe.branch(id)` or
  # `:elixir_coverage_probe.branch(id, expr)`, numbered apart from line probes. They're
  # placed after the line probes of the code around them, never skipped and
  # never removed, so line probes are the same with and without them. A
  # branch point is one decision with at least two arms. An arm is counted
  # by an arm probe, the first statement of its body, or derived from a
  # reach probe, which fires once the decision's input is evaluated, as the
  # reach count minus the counts of the other arms. Points and their arms:
  #
  #   * `:case`: each clause
  #   * `:def`: each clause of a function with two or more instrumented clauses
  #   * `:fn`: each clause of an anonymous function with two or more clauses
  #   * `:if` (`if` and `unless`): "truthy", "falsy"
  #   * `:&&`, `:||`, `:and`, `:or`: "right operand", "short-circuit"
  #   * `:cond`: each clause, and "no clause matched" (derived from a reach
  #     probe on the last condition) unless the last condition is a truthy atom
  #   * `:<-` (a `with` step whose left side isn't a variable): "matched",
  #     before the next step or the `do` body, and "not matched", derived
  #     from a reach probe on the right side
  #   * `:with`: each `else` clause
  #   * `:receive`: each clause and "after"
  #   * `:try` (with `rescue` or `catch`): "completed", after the `do` body,
  #     and each `rescue` and `catch` clause
  #   * `:else` (`try ... else`): each `else` clause
  #
  # Clauses Elixir generates for a failed match (a `case` without a
  # matching clause, `and`/`or` on a non-boolean) get no arm.
  #
  # An arm of a `->` clause is labelled with its patterns and guard as they
  # are written in the source file, which is parsed once per module when a
  # clause needs it. The expanded clause has the position of its `->`, which
  # finds it among the written clauses. A clause that isn't found there (one
  # a macro generated, one in a template, a file that doesn't parse) is
  # labelled with its expanded code.

  @marker :elixir_coverage_probe

  @doc """
  The module name of the probe calls definitions/4 inserts.
  """
  def marker, do: @marker

  @doc """
  Instruments `definitions` (the `definitions` of an `elixir_v1` debug info
  map). `file` is the module's source file. `include?.(name_arity, file)`
  decides whether a definition is instrumented, where `file` is the file its
  code comes from (another file under `location: :keep`). `macros` are the
  kinds of macro definitions (`:defmacro`, `:defmacrop`) that are
  instrumented.

  Returns `{definitions, probes, branches}`. `probes` are the line probes as
  `[{id, file, line}]` in id order. `branches` is
  `%{probes: probes, points: points}`, where `probes` are the branch probes
  as `[{id, line}]` in id order, numbered from 1 apart from line probes, and
  `points` are `[{file, line, column, construct, arms}]` in the order the
  constructs start in the source (outer first). Each arm is
  `{label, line, column, source}`, where `source` is `{:probe, id}` or
  `{:derived, reach_id, [id]}` with branch probe ids.
  """
  def definitions(definitions, file, include?, macros) do
    Process.put({__MODULE__, :probes}, {0, []})
    Process.put({__MODULE__, :removed}, MapSet.new())
    Process.put({__MODULE__, :branches}, %{count: 0, probes: [], points: [], seq: 0})
    Process.put({__MODULE__, :sources}, %{})

    try do
      definitions =
        Enum.map(definitions, fn {_tuple, kind, _meta, _clauses} = definition ->
          if kind in [:defmacro, :defmacrop] and kind not in macros,
            do: definition,
            else: definition(definition, file, include?)
        end)

      {_count, probes} = Process.get({__MODULE__, :probes})

      {definitions, probes} =
        remove_probes(definitions, Enum.reverse(probes), Process.get({__MODULE__, :removed}))

      %{probes: branch_probes, points: points} = Process.get({__MODULE__, :branches})

      points =
        points
        |> Enum.sort_by(fn {seq, _point} -> seq end)
        |> Enum.map(fn {_seq, point} -> point end)

      {definitions, probes, %{probes: Enum.reverse(branch_probes), points: points}}
    after
      Process.delete({__MODULE__, :probes})
      Process.delete({__MODULE__, :removed})
      Process.delete({__MODULE__, :branches})
      Process.delete({__MODULE__, :file})
      Process.delete({__MODULE__, :sources})
    end
  end

  # Drops the probes in `removed` and numbers the others from 1 again.
  defp remove_probes(definitions, probes, removed) do
    if MapSet.size(removed) == 0 do
      {definitions, probes}
    else
      kept = Enum.reject(probes, fn {id, _, _} -> id in removed end)
      ids = kept |> Enum.with_index(1) |> Map.new(fn {{id, _, _}, new} -> {id, new} end)

      definitions =
        Enum.map(definitions, fn {tuple, kind, meta, clauses} ->
          clauses =
            Enum.map(clauses, fn {clause_meta, args, guards, body} ->
              {clause_meta, args, guards, Macro.postwalk(body, &renumber(&1, ids))}
            end)

          {tuple, kind, meta, clauses}
        end)

      probes = for {id, file, line} <- kept, do: {Map.fetch!(ids, id), file, line}
      {definitions, probes}
    end
  end

  defp renumber({{:., _, [@marker, :hit]} = dot, meta, [id | rest]}, ids) do
    case {ids, rest} do
      {%{^id => new}, _} -> {dot, meta, [new | rest]}
      {_, []} -> :__cover_removed__
      {_, [ast]} -> ast
    end
  end

  defp renumber({:__block__, meta, statements}, _ids) when is_list(statements) do
    case Enum.reject(statements, &(&1 == :__cover_removed__)) do
      [single] -> single
      statements -> {:__block__, meta, statements}
    end
  end

  defp renumber(ast, _ids), do: ast

  # Elixir generates the whole body of __struct__/0,1, struct literals never
  # call them at runtime, and the compiler may run them from the module's
  # in-memory definitions while it's still compiling, so their counts would
  # depend on compile order.
  defp definition({{:__struct__, arity}, _kind, _meta, _clauses} = definition, _file, _include?)
       when arity in [0, 1],
       do: definition

  # Each clause has its own file: a macro with `location: :keep` can define
  # one clause of a function and the caller another. A function with two or
  # more instrumented clauses the user wrote is a branch point at its first
  # one, with an arm for each of them.
  defp definition({tuple, kind, meta, clauses}, file, include?) do
    seq = next_seq()

    clauses =
      for clause <- clauses do
        case included_clause(clause, tuple, kind, file, include?) do
          {{clause_meta, _, _, _} = clause, file} when file != nil ->
            if written?(clause_meta), do: {clause, file}, else: {clause, nil}

          other ->
            other
        end
      end

    clauses =
      case for({clause, file} <- clauses, file, do: {clause, file}) do
        [{{first_meta, _, _, _}, first_file} | _] = written when length(written) > 1 ->
          Process.put({__MODULE__, :file}, first_file)
          point = clause_position(first_meta)

          if_point(point, fn ->
            {clauses, arms} =
              Enum.map_reduce(clauses, [], fn
                {clause, nil}, arms ->
                  {clause, arms}

                # An arm has no file of its own, so a clause from another
                # file than the first clause's reports the point's position.
                {{clause_meta, args, guards, body}, clause_file}, arms ->
                  position =
                    if clause_file == first_file,
                      do: clause_position(clause_meta),
                      else: {nil, nil}

                  {probe, arm} = arm(def_label(args, guards), position, point)

                  {{clause_meta, args, guards, prepend(probe, body)}, [arm | arms]}
              end)

            add_point(seq, point, :def, Enum.reverse(arms))
            clauses
          end) || Enum.map(clauses, &elem(&1, 0))

        _ ->
          Enum.map(clauses, &elem(&1, 0))
      end

    {tuple, kind, meta, clauses}
  end

  # Returns the clause and its file when it was instrumented, else nil.
  defp included_clause({meta, _args, _guards, _body} = clause, tuple, kind, file, include?) do
    # `location: :keep` and EEx store the file relative to the directory the
    # compiler runs in.
    file =
      case Keyword.get(meta, :file) do
        {other, _line} -> Path.expand(other)
        nil -> file
      end

    if include?.(tuple, file) and not default_clause?(clause) do
      Process.put({__MODULE__, :file}, file)
      # The lines and columns of a clause from another file (`location: :keep`,
      # `@file`) aren't positions in that file, so its code isn't looked up
      # in the source.
      Process.put(
        {__MODULE__, :source_file},
        if(Keyword.has_key?(meta, :file), do: nil, else: file)
      )

      {instrument_def_clause(clause, kind), file}
    else
      {clause, nil}
    end
  end

  # Clauses generated for default arguments only call the full clause, with
  # more arguments. A `super` the user writes takes as many arguments as its
  # clause.
  defp default_clause?({_meta, args, _guards, {:super, _, super_args}}),
    do: length(super_args) > length(args)

  defp default_clause?(_clause), do: false

  # A statement never starts before its clause's line: a macro can generate a
  # clause with `quote line:` around code without a line, which gets the line
  # of the macro's caller (Phoenix's routes get the `defmodule` line). Lines
  # from another file (`location: :keep`, `@file`) don't compare with the
  # clause's line.
  defp instrument_def_clause({meta, args, guards, body}, kind) do
    floor = if Keyword.has_key?(meta, :file), do: nil, else: line(meta)
    {body, _seen} = body(body, def_body_line(kind, meta, args, body), %{}, floor)
    {meta, args, guards, body}
  end

  defp clause_position(meta) do
    case Keyword.get(meta, :file) do
      {_file, _line} -> {clause_line(meta), nil}
      nil -> {line(meta), column(meta)}
    end
  end

  # The point is on the function's first clause, so an arm is labelled with
  # its clause's arguments and guards only. The name would also be wrong
  # for clauses made overridable, which Elixir stores under a name of its
  # own.
  defp def_label(args, guards) do
    Enum.reduce(guards, "(#{Enum.map_join(args, ", ", &label/1)})", &"#{&2} when #{label(&1)}")
  end

  # Under `location: :keep` and `@file`, :line is the caller's line and :file
  # holds the line in the other file, which is 0 when `@file` gives no line
  # (EEx templates).
  defp clause_line(meta) do
    case Keyword.get(meta, :file) do
      {_file, line} -> line(line: line)
      nil -> line(meta)
    end
  end

  ## Bodies

  # The clause of `||` and `&&` that passes their left operand through has
  # Kernel's variable as its whole body, which is code the operator
  # generated, not code the user wrote.
  defp body(ast, fallback, seen, floor \\ nil)

  defp body({name, _meta, Kernel} = var, _fallback, seen, _floor) when is_atom(name),
    do: {var, seen}

  defp body(ast, fallback, seen, floor) do
    {statements, meta} =
      case ast do
        {:__block__, meta, statements} when is_list(statements) -> {statements, meta}
        other -> {[other], []}
      end

    {statements, {_line, seen}} =
      Enum.flat_map_reduce(statements, {fallback, seen}, fn statement, {previous, seen} ->
        line = max_line(start_line(statement), floor) || previous
        {probe, seen} = probe(line, seen)
        {statement, seen} = expr(statement, seen)
        {List.wrap(probe) ++ [statement], {line, seen}}
      end)

    case statements do
      [single] -> {single, seen}
      _ -> {{:__block__, meta, statements}, seen}
    end
  end

  # Clauses are branches: see branch/1 and merge/2.
  defp clauses(clauses, seen) when is_list(clauses) do
    {clauses, branches} =
      Enum.map_reduce(clauses, [], fn {:->, meta, [head, body]}, branches ->
        {body, body_seen} = body(body, body_line(meta, head), branch(seen))
        {{:->, meta, [head, body]}, [body_seen | branches]}
      end)

    {clauses, merge(seen, branches)}
  end

  # An expression that starts a step of a chain (a `with` clause, a `for`
  # generator or filter, a `cond` condition) gets a probe for `line` before
  # it runs.
  defp step(ast, line, seen) do
    {probe, seen} = probe(line, seen)
    {ast, seen} = expr(ast, seen)

    case probe do
      nil -> {ast, seen}
      probe -> {{:__block__, [], [probe, ast]}, seen}
    end
  end

  ## Expressions
  #
  # `seen` maps each {file, line} with a probe so far to `{:seen, ids}` when
  # one of the probes `ids` ran on every path, and to `{:maybe, ids}` when
  # they ran on some paths only (in a branch). expr/2 returns the
  # instrumented expression and `seen` after it.

  defp expr({:__block__, meta, statements} = block, seen) when is_list(statements) do
    body(block, line(meta), seen)
  end

  defp expr({:=, meta, [left, right]}, seen) do
    {right, seen} = expr(right, seen)
    {{:=, meta, [left, right]}, seen}
  end

  # A branching construct that starts on a line no probe counted yet (as an
  # argument, for example) gets a probe before it runs, so its line counts
  # the times it was evaluated and not the times one of its clauses ran.
  defp expr({form, _meta, args} = ast, seen)
       when form in [:case, :cond, :receive, :try, :with, :for, :fn] and is_list(args) do
    case probe(start_line(ast), seen) do
      {nil, seen} ->
        branching(ast, seen)

      {probe, seen} ->
        {ast, seen} = branching(ast, seen)
        {{:__block__, [], [probe, ast]}, seen}
    end
  end

  # Captures, pins and environment variables evaluate no user code.
  defp expr({form, _meta, _args} = ast, seen) when form in [:&, :^, :__CALLER__, :__STACKTRACE__],
    do: {ast, seen}

  defp expr({:%{}, meta, args}, seen) do
    {args, seen} =
      Enum.map_reduce(args, seen, fn
        {:|, update_meta, [map, pairs]}, seen ->
          {map, seen} = expr(map, seen)
          {pairs, seen} = pairs(pairs, seen)
          {{:|, update_meta, [map, pairs]}, seen}

        {key, value}, seen ->
          {key, seen} = expr(key, seen)
          {value, seen} = expr(value, seen)
          {{key, value}, seen}
      end)

    {{:%{}, meta, args}, seen}
  end

  defp expr({:%, meta, [struct, map]}, seen) do
    {map, seen} = expr(map, seen)
    {{:%, meta, [struct, map]}, seen}
  end

  defp expr({:{}, meta, args}, seen) when is_list(args) do
    {args, seen} = Enum.map_reduce(args, seen, &expr/2)
    {{:{}, meta, args}, seen}
  end

  defp expr({:<<>>, meta, args}, seen) when is_list(args) do
    {args, seen} =
      Enum.map_reduce(args, seen, fn
        {:"::", segment_meta, [value, type]}, seen ->
          {value, seen} = expr(value, seen)
          {{:"::", segment_meta, [value, type]}, seen}

        other, seen ->
          {other, seen}
      end)

    {{:<<>>, meta, args}, seen}
  end

  # Variables.
  defp expr({name, _meta, context} = ast, seen) when is_atom(name) and is_atom(context),
    do: {ast, seen}

  # Remote calls, including map field access (`map.field`).
  defp expr({{:., dot_meta, [left, right]}, meta, args}, seen)
       when is_atom(right) and is_list(args) do
    {left, seen} = if is_atom(left), do: {left, seen}, else: expr(left, seen)
    {args, seen} = Enum.map_reduce(args, seen, &expr/2)
    call({{:., dot_meta, [left, right]}, meta, args}, seen)
  end

  # Anonymous function calls.
  defp expr({{:., dot_meta, [fun]}, meta, args}, seen) when is_list(args) do
    {fun, seen} = expr(fun, seen)
    {args, seen} = Enum.map_reduce(args, seen, &expr/2)
    call({{:., dot_meta, [fun]}, meta, args}, seen)
  end

  # Local calls and `super`.
  defp expr({name, meta, args}, seen) when is_atom(name) and is_list(meta) and is_list(args) do
    {args, seen} = Enum.map_reduce(args, seen, &expr/2)
    call({name, meta, args}, seen)
  end

  defp expr({left, right}, seen) do
    {left, seen} = expr(left, seen)
    {right, seen} = expr(right, seen)
    {{left, right}, seen}
  end

  defp expr(list, seen) when is_list(list) do
    Enum.map_reduce(list, seen, fn
      {:|, meta, [head, tail]}, seen ->
        {head, seen} = expr(head, seen)
        {tail, seen} = expr(tail, seen)
        {{:|, meta, [head, tail]}, seen}

      other, seen ->
        expr(other, seen)
    end)
  end

  defp expr(other, seen), do: {other, seen}

  ## Branching constructs

  # A case whose own line comes after the line its subject starts on (the
  # operator line of a multi-line `&&`/`||`, a `|> case`) counts that line
  # once the subject is evaluated, which is when the operator runs. Probes in
  # the clauses on that line are then skipped, so nested `&&`/`||` on one
  # line count it once per evaluation.
  defp branching({:case, meta, [original_subject, opts]}, seen) do
    seq = next_seq()
    {subject, seen} = expr(original_subject, seen)

    {subject, seen} =
      case probe(line(meta), seen) do
        {nil, seen} -> {subject, seen}
        {{_, probe_meta, [id]}, seen} -> {after_probe(id, probe_meta, subject), seen}
      end

    original = Keyword.fetch!(opts, :do)
    {clauses, seen} = clauses(original, seen)
    clauses = case_arms(seq, meta, original_subject, original, clauses)
    {{:case, meta, [subject, Keyword.put(opts, :do, clauses)]}, seen}
  end

  # Conditions run one after the other until one is truthy, so each
  # condition counts as a branch of the ones before it.
  defp branching({:cond, meta, [[do: clauses]]}, seen) do
    seq = next_seq()

    {instrumented, {_chain, branches}} =
      Enum.map_reduce(clauses, {branch(seen), []}, fn
        {:->, clause_meta, [[condition], body]}, {chain, branches} ->
          fallback = body_line(clause_meta, [condition])

          {condition, chain} =
            if literal?(condition),
              do: {condition, chain},
              else: step(condition, start_line(condition) || line(clause_meta), chain)

          {body, body_seen} = body(body, fallback, branch(chain))
          {{:->, clause_meta, [[condition], body]}, {chain, [chain, body_seen | branches]}}
      end)

    {{:cond, meta, [[do: cond_arms(seq, meta, clauses, instrumented)]]}, merge(seen, branches)}
  end

  defp branching({:receive, meta, [opts]}, seen) do
    seq = next_seq()

    {opts, branches} =
      Enum.map_reduce(opts, [], fn
        {:do, clauses}, branches when is_list(clauses) ->
          {clauses, clauses_seen} = clauses(clauses, seen)
          {{:do, clauses}, [clauses_seen | branches]}

        {:after, [{:->, after_meta, [[timeout], body]}]}, branches ->
          {timeout, timeout_seen} = expr(timeout, seen)
          {body, body_seen} = body(body, body_line(after_meta, [timeout]), branch(timeout_seen))
          {{:after, [{:->, after_meta, [[timeout], body]}]}, [body_seen | branches]}

        other, branches ->
          {other, branches}
      end)

    {{:receive, meta, [receive_arms(seq, meta, opts)]}, merge(seen, branches)}
  end

  # Each part of a try may stop part way through, so each is a branch.
  defp branching({:try, meta, [opts]}, seen) do
    seq = next_seq()

    {opts, branches} =
      Enum.map_reduce(opts, [], fn
        {key, clauses}, branches when key in [:rescue, :catch, :else] ->
          else_seq = if key == :else, do: next_seq()
          {clauses, clauses_seen} = clauses(clauses, seen)
          {{key, {else_seq, clauses}}, [clauses_seen | branches]}

        {key, body}, branches when key in [:do, :after] ->
          {body, body_seen} = body(body, line(meta), branch(seen))
          {{key, body}, [body_seen | branches]}
      end)

    {{:try, meta, [try_arms(seq, meta, opts)]}, merge(seen, branches)}
  end

  defp branching({:with, meta, args}, seen) do
    seq = next_seq()
    {steps, [opts]} = Enum.split(args, -1)

    {steps, {_next, step_seens}} =
      Enum.map_reduce(steps, {seen, []}, fn
        {:<-, step_meta, [left, right]}, {seen, step_seens} ->
          step_seq = next_seq()
          line = min_line(line(step_meta), start_line(left))
          {right, seen} = step(right, line, seen)
          {{step_seq, {:<-, step_meta, [left, right]}}, {branch(seen), [seen | step_seens]}}

        other, {seen, step_seens} ->
          {other, seen} = step(other, start_line(other), seen)
          {{nil, other}, {branch(seen), [seen | step_seens]}}
      end)

    # `with` without clauses (`with do: ...`) runs its body on every path.
    [steps_seen | _] = step_seens = if step_seens == [], do: [seen], else: step_seens

    {opts, branches} =
      Enum.map_reduce(opts, step_seens, fn
        {:do, body}, branches ->
          {body, body_seen} = body(body, line(meta), branch(steps_seen))
          {{:do, body}, [body_seen | branches]}

        {:else, clauses}, branches ->
          {clauses, clauses_seen} = clauses(clauses, seen)
          {{:else, clauses}, [clauses_seen | branches]}
      end)

    {steps, matched} = with_step_arms(steps, written?(meta))

    opts =
      Enum.map(opts, fn
        {:do, body} -> {:do, prepend(matched, body)}
        {:else, clauses} -> {:else, clause_arms(seq, meta, :with, clauses)}
      end)

    {{:with, meta, steps ++ [opts]}, merge(seen, branches)}
  end

  # A step runs only for the values the steps before it let through, so each
  # step counts as a branch of the ones before it.
  defp branching({:for, meta, args}, seen) do
    {steps, [opts]} = Enum.split(args, -1)

    {steps, {_next, [steps_seen | _] = step_seens}} =
      Enum.map_reduce(steps, {branch(seen), []}, fn
        {:<-, step_meta, [left, right]}, {seen, step_seens} ->
          line = min_line(line(step_meta), start_line(left))
          {right, seen} = step(right, line, seen)
          {{:<-, step_meta, [left, right]}, {branch(seen), [seen | step_seens]}}

        {:<<>>, bin_meta, [{:<-, step_meta, [left, right]}]}, {seen, step_seens} ->
          line = min_line(line(step_meta), start_line(left))
          {right, seen} = step(right, line, seen)

          {{:<<>>, bin_meta, [{:<-, step_meta, [left, right]}]},
           {branch(seen), [seen | step_seens]}}

        filter, {seen, step_seens} ->
          {filter, seen} = step(filter, start_line(filter), seen)
          {filter, {branch(seen), [seen | step_seens]}}
      end)

    reduce? = Keyword.has_key?(opts, :reduce)

    {opts, branches} =
      Enum.map_reduce(opts, step_seens, fn
        {:do, clauses}, branches when reduce? ->
          {clauses, clauses_seen} = clauses(clauses, steps_seen)
          {{:do, clauses}, [clauses_seen | branches]}

        {:do, body}, branches ->
          {body, body_seen} = body(body, line(meta), branch(steps_seen))
          {{:do, body}, [body_seen | branches]}

        {key, value}, branches when key in [:into, :reduce] ->
          {{key, elem(expr(value, seen), 0)}, branches}

        other, branches ->
          {other, branches}
      end)

    {{:for, meta, steps ++ [opts]}, merge(seen, branches)}
  end

  # A function body runs when the function is called, which may be any
  # number of times or later, so its probes never replace or are replaced by
  # probes outside it.
  defp branching({:fn, meta, clauses}, seen) do
    seq = next_seq()
    {clauses, _} = clauses(clauses, seen)
    {{:fn, meta, clause_arms(seq, meta, :fn, clauses)}, seen}
  end

  defp pairs(pairs, seen) when is_list(pairs) do
    Enum.map_reduce(pairs, seen, fn {key, value}, seen ->
      {key, seen} = expr(key, seen)
      {value, seen} = expr(value, seen)
      {{key, value}, seen}
    end)
  end

  defp pairs(other, seen), do: expr(other, seen)

  # A call on a line no earlier probe on this path counted gets a probe that
  # fires after its first argument is evaluated and before the call.
  defp call({_, meta, args} = call, seen) do
    case probe(line(meta), seen) do
      {nil, seen} ->
        {call, seen}

      {{_, probe_meta, [id]} = probe, seen} ->
        case args do
          [] ->
            {{:__block__, [], [probe, call]}, seen}

          [first | rest] ->
            {put_elem(call, 2, [after_probe(id, probe_meta, first) | rest]), seen}
        end
    end
  end

  ## Probes

  # A probe that fires after `ast` is evaluated, returning its value.
  defp after_probe(id, meta, ast), do: {{:., [], [@marker, :hit]}, meta, [id, ast]}

  defp probe(nil, seen), do: {nil, seen}

  defp probe(line, seen) do
    key = {Process.get({__MODULE__, :file}), line}

    case seen do
      %{^key => {:seen, _}} ->
        {nil, seen}

      %{^key => {:maybe, ids}} ->
        Process.put(
          {__MODULE__, :removed},
          MapSet.union(Process.get({__MODULE__, :removed}), MapSet.new(ids))
        )

        new_probe(key, seen)

      %{} ->
        new_probe(key, seen)
    end
  end

  defp new_probe({file, line} = key, seen) do
    {count, probes} = Process.get({__MODULE__, :probes})
    id = count + 1
    Process.put({__MODULE__, :probes}, {id, [{id, file, line} | probes]})
    {{{:., [], [@marker, :hit]}, [line: line], [id]}, Map.put(seen, key, {:seen, [id]})}
  end

  # The `seen` a branch starts with. Probes in a branch don't replace probes
  # that an earlier branch may have run: the branch may not run, and then the
  # line would count 0 although it ran.
  defp branch(seen), do: for({_, {:seen, _}} = entry <- seen, into: %{}, do: entry)

  # `seen` after branching: lines with probes in the branches that `seen`
  # didn't count on every path are counted on some paths.
  defp merge(seen, branches) do
    for branch <- branches, {key, {_, ids}} <- branch, reduce: seen do
      acc ->
        case acc do
          %{^key => {:seen, _}} -> acc
          %{^key => {:maybe, old}} -> Map.put(acc, key, {:maybe, Enum.uniq(old ++ ids)})
          %{} -> Map.put(acc, key, {:maybe, ids})
        end
    end
  end

  ## Branch points

  # Kernel's if, unless, &&, ||, and, or, ! and !! arrive as a case. Elixir
  # 1.20 marks them with `type_check: {:case, op}`; before, they're
  # recognised by the shape of their clauses, or by `optimize_boolean`, which
  # only Kernel sets, when a boolean condition made them a false/true case.
  # `!` and `!!` aren't points. A case with a column is written by the user
  # and a point. Kernel's cases have no column; they're points when the user
  # wrote what they branch on (the condition, the left operand), which then
  # has a column somewhere, and a macro didn't generate them, which Elixir
  # marks with `generated: true` (from 1.20 on for Kernel's cases). Other
  # cases without a column come from a macro and aren't points.
  defp case_arms(seq, meta, subject, original, clauses) do
    kind = case_kind(meta, original)

    specs =
      cond do
        Keyword.get(meta, :generated) == true -> []
        kind == :case and written?(meta) -> case_specs(clauses)
        not written_within?(subject) -> []
        true -> kernel_specs(kind, meta, clauses)
      end

    construct = with :none <- kind, do: :case
    add_clause_arms(seq, position(meta), construct, clauses, specs)
  end

  defp case_specs(clauses),
    do: for({clause, index} <- Enum.with_index(clauses), do: {index, clause_label(clause)})

  defp kernel_specs(:case, meta, clauses) do
    if Keyword.get(meta, :optimize_boolean) == true, do: case_specs(clauses), else: []
  end

  defp kernel_specs(:if, _meta, _clauses), do: [{1, "truthy"}, {0, "falsy"}]
  defp kernel_specs(:&&, _meta, _clauses), do: [{1, "right operand"}, {0, "short-circuit"}]
  defp kernel_specs(:||, _meta, _clauses), do: [{0, "right operand"}, {1, "short-circuit"}]
  defp kernel_specs(:and, _meta, _clauses), do: [{1, "right operand"}, {0, "short-circuit"}]
  defp kernel_specs(:or, _meta, _clauses), do: [{0, "right operand"}, {1, "short-circuit"}]
  defp kernel_specs(:none, _meta, _clauses), do: []

  defp case_kind(meta, clauses) do
    case Keyword.get(meta, :type_check) do
      {:case, op} when op in [:if, :unless] -> :if
      {:case, op} when op in [:&&, :||, :and, :or] -> op
      {:case, op} when op in [:!, :"!!"] -> :none
      _ -> case_shape(clauses)
    end
  end

  defp case_shape([
         {:->, _, [[{:when, _, [{x, _, Kernel}, guard]}], falsy]},
         {:->, _, [[truthy_head], truthy]}
       ]) do
    cond do
      not falsy_guard?(guard, x) -> :case
      match?({^x, _, Kernel}, falsy) -> :&&
      pass_through?(truthy_head, truthy) -> :||
      is_boolean(falsy) and is_boolean(truthy) -> :none
      true -> :if
    end
  end

  defp case_shape([
         {:->, _, [[false], _]},
         {:->, _, [[true], _]},
         {:->, _, [[{other, _, Kernel}], error]}
       ]) do
    case error do
      {{:., _, [:erlang, :error]}, _, [{:{}, _, [:badbool, op, {^other, _, Kernel}]}]}
      when op in [:and, :or] ->
        op

      _ ->
        :case
    end
  end

  defp case_shape(_clauses), do: :case

  defp falsy_guard?(guard, x) do
    match?(
      {{:., _, [:erlang, :orelse]}, _,
       [
         {{:., _, [:erlang, :"=:="]}, _, [{^x, _, Kernel}, false]},
         {{:., _, [:erlang, :"=:="]}, _, [{^x, _, Kernel}, nil]}
       ]},
      guard
    )
  end

  defp pass_through?({x, _, Kernel}, {x, _, Kernel}), do: true
  defp pass_through?(_head, _body), do: false

  defp var?({name, _meta, context}) when is_atom(name) and is_atom(context), do: true
  defp var?(_ast), do: false

  defp cond_arms(seq, meta, original, clauses) do
    if written?(meta), do: written_cond_arms(seq, meta, original, clauses), else: clauses
  end

  defp written_cond_arms(seq, meta, original, clauses) do
    point = position(meta)
    {:->, _, [[last], _]} = List.last(original)
    # Elixir raises CondClauseError when no condition is truthy, unless the
    # last one is a truthy atom.
    no_match? = not (is_atom(last) and last not in [false, nil])

    specs = for {clause, index} <- Enum.with_index(original), do: {index, clause_label(clause)}

    if length(specs) + if(no_match?, do: 1, else: 0) < 2 do
      clauses
    else
      if_point(point, fn ->
        {clauses, arms} = clause_probes(clauses, specs, point)

        {clauses, arms} =
          if no_match? do
            {{:->, last_meta, [[condition], body]}, init} = List.pop_at(clauses, -1)
            {_label, _line, _column, {:probe, last_id}} = List.last(arms)
            {line, column} = point
            reach = new_branch_probe(line)
            condition = branch_after(reach, line, condition)
            no_match = {"no clause matched", line, column, {:derived, reach, [last_id]}}
            {init ++ [{:->, last_meta, [[condition], body]}], arms ++ [no_match]}
          else
            {clauses, arms}
          end

        add_point(seq, point, :cond, arms)
        clauses
      end) || clauses
    end
  end

  defp receive_arms(seq, meta, opts) do
    point = position(meta)
    clauses = Keyword.get(opts, :do)
    clauses = if is_list(clauses), do: clauses, else: []
    after_clauses = Keyword.get(opts, :after, [])

    if length(clauses) + length(after_clauses) < 2 or not written?(meta) do
      opts
    else
      if_point(point, fn ->
        specs = for {clause, index} <- Enum.with_index(clauses), do: {index, clause_label(clause)}
        {clauses, arms} = clause_probes(clauses, specs, point)
        after_specs = if after_clauses == [], do: [], else: [{0, "after"}]
        {after_clauses, after_arms} = clause_probes(after_clauses, after_specs, point)
        add_point(seq, point, :receive, arms ++ after_arms)

        Enum.map(opts, fn
          {:do, _} when clauses != [] -> {:do, clauses}
          {:after, _} -> {:after, after_clauses}
          other -> other
        end)
      end) || opts
    end
  end

  # The "completed" arm fires after the `do` body returns, so a try whose
  # body only raised shows it untaken.
  defp try_arms(seq, meta, opts) do
    point = position(meta)
    written? = written?(meta)

    handlers =
      for {key, {_seq, clauses}} <- opts,
          key in [:rescue, :catch],
          clause <- clauses,
          do: {key, clause}

    {completed, arms} =
      if handlers != [] and written? and elem(point, 0) do
        {line, column} = point
        completed = new_branch_probe(line)
        {completed, [{"completed", line, column, {:probe, completed}}]}
      else
        {nil, []}
      end

    {opts, arms} =
      Enum.map_reduce(opts, arms, fn
        {:do, body}, arms when completed != nil ->
          {{:do, branch_after(completed, elem(point, 0), body)}, arms}

        {key, {_seq, clauses}}, arms when key in [:rescue, :catch] and completed != nil ->
          specs =
            for {clause, index} <- Enum.with_index(clauses), do: {index, clause_label(clause)}

          {clauses, clause_arms} = clause_probes(clauses, specs, point)
          {{key, clauses}, arms ++ clause_arms}

        {:else, {else_seq, [{:->, else_meta, _} | _] = clauses}}, arms when written? ->
          {{:else, clause_arms(else_seq, else_meta, :else, clauses)}, arms}

        {:else, {_seq, clauses}}, arms ->
          {{:else, clauses}, arms}

        {key, {_seq, clauses}}, arms when key in [:rescue, :catch] ->
          {{key, clauses}, arms}

        other, arms ->
          {other, arms}
      end)

    if completed, do: add_point(seq, point, :try, arms)
    opts
  end

  # A `with` step with a pattern is a point with a "matched" arm probe before
  # the next step (or the `do` body) and a "not matched" arm derived from a
  # reach probe on the right side. A step whose left side is a variable is
  # compiled as `=` and can't fail. Returns the steps and the "matched"
  # probe of the last step, if it's a point, for the `do` body.
  defp with_step_arms(steps, written?) do
    Enum.flat_map_reduce(steps, nil, fn {step_seq, step}, pending ->
      prefix = List.wrap(pending)

      case step do
        {:<-, meta, [left, right]} when step_seq != nil ->
          {line, column} = point = position(meta)

          if (written? and line) && not var?(left) do
            reach = new_branch_probe(line)
            matched = new_branch_probe(line)

            arms = [
              {"matched", line, column, {:probe, matched}},
              {"not matched", line, column, {:derived, reach, [matched]}}
            ]

            add_point(step_seq, point, :<-, arms)
            right = branch_after(reach, line, right)
            {prefix ++ [{:<-, meta, [left, right]}], branch_marker(matched, line)}
          else
            {prefix ++ [step], nil}
          end

        step ->
          {prefix ++ [step], nil}
      end
    end)
  end

  # A point with an arm for each clause, when there are two or more.
  defp clause_arms(seq, meta, construct, clauses) do
    if written?(meta) do
      specs = for {clause, index} <- Enum.with_index(clauses), do: {index, clause_label(clause)}
      add_clause_arms(seq, position(meta), construct, clauses, specs)
    else
      clauses
    end
  end

  # `specs` lists `{clause_index, label}` in arm order.
  defp add_clause_arms(seq, point, construct, clauses, specs) do
    if length(specs) < 2 do
      clauses
    else
      if_point(point, fn ->
        {clauses, arms} = clause_probes(clauses, specs, point)
        add_point(seq, point, construct, arms)
        clauses
      end) || clauses
    end
  end

  # Puts an arm probe first in the body of each clause in `specs`. Returns
  # the clauses and the arms in the order of `specs`.
  defp clause_probes(clauses, specs, point) do
    {probes, arms} =
      specs
      |> Enum.map(fn {index, label} ->
        {:->, meta, [_head, body]} = Enum.at(clauses, index)
        {probe, arm} = arm(label, arm_position(meta, body), point)
        {{index, probe}, arm}
      end)
      |> Enum.unzip()

    probes = Map.new(probes)

    clauses =
      clauses
      |> Enum.with_index()
      |> Enum.map(fn {{:->, meta, [head, body]} = clause, index} ->
        case probes do
          %{^index => probe} -> {:->, meta, [head, prepend(probe, body)]}
          %{} -> clause
        end
      end)

    {clauses, arms}
  end

  defp clause_label({:->, meta, [head, _body]}) do
    case source_clause(meta, head) do
      {source_head, _source_body} -> head_label(unencode(source_head))
      nil -> head_label(head)
    end
  end

  defp head_label([{:when, _, args}]) do
    {patterns, [guard]} = Enum.split(args, -1)
    Enum.map_join(patterns, ", ", &label/1) <> " when " <> label(guard)
  end

  defp head_label(patterns), do: Enum.map_join(patterns, ", ", &label/1)

  # Labels are printed on one line.
  defp label(ast), do: ast |> Macro.to_string() |> String.replace(~r/\s*\n\s*/, " ")

  # A clause the parser produced has the position of its `->`. A clause
  # Kernel generates for `if`, `unless`, `&&`, `||`, `and` and `or` has the
  # caller's line and no column, so its arm has the line its body starts on,
  # or the clause's line when the body has none (a literal).
  defp arm_position(meta, body) do
    if written?(meta), do: position(meta), else: {start_line(body) || line(meta), nil}
  end

  # An arm probe and its arm. An arm without a position reports its point's.
  defp arm(label, {nil, _column}, point), do: arm(label, point, point)

  defp arm(label, {line, column}, _point) do
    id = new_branch_probe(line)
    {branch_marker(id, line), {label, line, column, {:probe, id}}}
  end

  defp if_point({nil, _column}, _fun), do: nil
  defp if_point(_point, fun), do: fun.()

  defp prepend(nil, body), do: body

  defp prepend(probe, {:__block__, meta, statements}) when is_list(statements),
    do: {:__block__, meta, [probe | statements]}

  defp prepend(probe, body), do: {:__block__, [], [probe, body]}

  defp next_seq do
    state = Process.get({__MODULE__, :branches})
    Process.put({__MODULE__, :branches}, %{state | seq: state.seq + 1})
    state.seq
  end

  defp add_point(seq, {line, column}, construct, arms) do
    file = Process.get({__MODULE__, :file})
    state = Process.get({__MODULE__, :branches})
    point = {seq, {file, line, column, construct, arms}}
    Process.put({__MODULE__, :branches}, %{state | points: [point | state.points]})
  end

  defp new_branch_probe(line) do
    state = Process.get({__MODULE__, :branches})
    id = state.count + 1

    Process.put({__MODULE__, :branches}, %{state | count: id, probes: [{id, line} | state.probes]})

    id
  end

  defp branch_marker(id, line), do: {{:., [], [@marker, :branch]}, [line: line], [id]}

  # A branch probe that fires after `ast` is evaluated, returning its value.
  defp branch_after(id, line, ast), do: {{:., [], [@marker, :branch]}, [line: line], [id, ast]}

  ## Source

  # The written `->` clause, as `{head, body}`, at the position of the
  # expanded clause with `meta` and `head` in the current file, or nil. A
  # written clause with another number of patterns is another clause,
  # except that Elixir gives a `catch` clause with one pattern the kind
  # `:throw` as its first.
  defp source_clause(meta, head) do
    with {line, column} when line != nil and column != nil <- position(meta),
         %{{^line, ^column} => {source_head, _} = clause} <- source_index(),
         true <- same_arity?(patterns(source_head), patterns(head)) do
      clause
    else
      _ -> nil
    end
  end

  defp patterns([{:when, _, args}]), do: Enum.drop(args, -1)
  defp patterns(patterns), do: patterns

  defp same_arity?([_written], [:throw, _expanded]), do: true
  defp same_arity?(written, expanded), do: length(written) == length(expanded)

  # The line a body of the `kind` clause with `meta` and `args` whose first
  # statement has no line (a literal, or `alias`, `require` and `import`,
  # which expand to atoms) is counted on: the line its written body starts
  # on, or the clause's line.
  # A clause has the line of its `def` and the column of its head, which
  # find the written definition of the same kind and arity in its file.
  defp def_body_line(kind, meta, args, body) do
    first = with {:__block__, _, [first | _]} <- body, do: first

    with nil <- start_line(first),
         {line, column} when line != nil and column != nil <- position(meta),
         %{{^kind, ^line, ^column} => {source_args, source_body}} <- source_index(),
         true <- length(source_args) == length(args) do
      source_body_line(source_body) || line
    else
      _ -> clause_line(meta)
    end
  end

  # The written code of the current clause's file, parsed at most once per
  # module, or nothing for a clause from another file:
  #
  #   * `{line, column}` of a `->` gives the clause, as `{head, body}`
  #   * `{kind, line, column}` of a `def`, `defp` or `defmacro` with a `do`
  #     body, where `column` is its head's, gives its arguments and `do` body
  #     as `{args, body}`, or `:ambiguous` when definitions of the same kind
  #     on one line have heads in the same column
  #
  # Literals are parsed into blocks with a position, as the formatter does,
  # so a literal body has a line. Only Elixir source files are parsed:
  # templates compile from another syntax.
  defp source_index do
    file = Process.get({__MODULE__, :source_file})
    sources = Process.get({__MODULE__, :sources})

    case sources do
      %{^file => index} ->
        index

      %{} ->
        index = parse_source(file)
        Process.put({__MODULE__, :sources}, Map.put(sources, file, index))
        index
    end
  end

  defp parse_source(file) do
    opts = [
      columns: true,
      emit_warnings: false,
      file: file,
      literal_encoder: &{:ok, {:__block__, &2, [&1]}}
    ]

    with true <- is_binary(file) and Path.extname(file) in [".ex", ".exs"],
         {:ok, source} <- File.read(file),
         {:ok, ast} <- Code.string_to_quoted(source, opts) do
      ast
      |> Macro.prewalker()
      |> Enum.reduce(%{}, fn
        {:->, meta, [head, body]}, index when is_list(head) ->
          Map.put(index, position(meta), {head, body})

        {kind, meta, [head, [{{:__block__, _, [:do]}, body} | _]]}, index
        when kind in [:def, :defp, :defmacro] ->
          case def_head(head) do
            {head_meta, args} ->
              key = {kind, line(meta), column(head_meta)}
              Map.update(index, key, {args, body}, fn _ -> :ambiguous end)

            nil ->
              index
          end

        _ast, index ->
          index
      end)
    else
      _ -> %{}
    end
  end

  # The metadata and arguments of a written definition's head, which Elixir
  # takes the clause's column from: the call before `when`, or a name
  # without parentheses.
  defp def_head({:when, _, [call | _]}), do: def_head(call)
  defp def_head({_name, meta, args}) when is_list(args), do: {meta, args}
  defp def_head({name, meta, context}) when is_atom(name) and is_atom(context), do: {meta, []}
  defp def_head(_head), do: nil

  # The line a statement without a line (a literal) in the body of the
  # `->` clause with `meta` and `head` is counted on: the line the written
  # body starts on, or the clause's line.
  defp body_line(meta, head) do
    case source_clause(meta, head) do
      {_source_head, source_body} -> source_body_line(source_body) || line(meta)
      nil -> line(meta)
    end
  end

  # The line a written body starts on. A literal the encoder wrapped starts
  # on its own line, such as a list's `[`, not its first element's.
  defp source_body_line({:__block__, block_meta, [_]} = body),
    do: min_line(line(block_meta), start_line(body))

  defp source_body_line(body), do: start_line(body)

  # Removes the blocks the literal encoder wraps literals in.
  defp unencode(ast) do
    Macro.postwalk(ast, fn
      {:__block__, _meta, [literal]} when not is_tuple(literal) or tuple_size(literal) == 2 ->
        literal

      other ->
        other
    end)
  end

  ## Positions

  # Nodes from the parser have a column and nodes from `quote` don't, so a
  # construct without one comes from a macro.
  defp written?(meta), do: Keyword.has_key?(meta, :column)

  # Whether `ast` or a node inside it has a column, so the user wrote part of
  # it. A literal (`true`, a module attribute's value) has none.
  defp written_within?(ast) do
    ast
    |> Macro.prewalker()
    |> Enum.any?(fn
      {_, meta, _} when is_list(meta) -> written?(meta)
      _ -> false
    end)
  end

  defp position(meta), do: {line(meta), column(meta)}

  defp line(meta) do
    case Keyword.get(meta, :line) do
      line when is_integer(line) and line > 0 -> line
      _ -> nil
    end
  end

  defp column(meta) do
    case Keyword.get(meta, :column) do
      column when is_integer(column) and column > 0 -> column
      _ -> nil
    end
  end

  defp literal?(ast), do: not is_tuple(ast) and not is_list(ast)

  defp min_line(nil, other), do: other
  defp min_line(other, nil), do: other
  defp min_line(left, right), do: min(left, right)

  defp max_line(nil, _floor), do: nil
  defp max_line(line, nil), do: line
  defp max_line(line, floor), do: max(line, floor)

  # The first line of an expression: its own line or the first line of the
  # sub-expression written first (a pipeline's input, the left side of `=`).
  # A match whose left side has no line, such as the variable EEx assigns
  # each `<%= expr %>` to, starts where its right side does.
  @doc false
  def start_line({:__block__, meta, [first | _]}), do: start_line(first) || line(meta)

  def start_line({:=, meta, [left, right]}) do
    min_line(line(meta), start_line(left) || start_line(right))
  end

  def start_line({:case, meta, [subject, _]}), do: min_line(line(meta), start_line(subject))

  def start_line({{:., _, [left, _]}, meta, args}) when is_list(args) do
    left = if is_atom(left), do: nil, else: start_line(left)
    min_line(min_line(line(meta), left), first_arg_line(args))
  end

  def start_line({{:., _, [fun]}, meta, args}) when is_list(args),
    do: min_line(min_line(line(meta), start_line(fun)), first_arg_line(args))

  def start_line({name, meta, args}) when is_atom(name) and is_list(meta) and is_list(args) do
    if name in [:fn, :cond, :receive, :try, :with, :for, :&],
      do: line(meta),
      else: min_line(line(meta), first_arg_line(args))
  end

  def start_line({name, meta, context}) when is_atom(name) and is_atom(context), do: line(meta)
  def start_line({left, right}), do: start_line(left) || start_line(right)
  def start_line([{:|, _, [head, _]} | _]), do: start_line(head)
  def start_line([head | _]), do: start_line(head)
  def start_line(_), do: nil

  defp first_arg_line([first | _]), do: start_line(first)
  defp first_arg_line([]), do: nil
end
