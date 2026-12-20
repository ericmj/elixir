# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2021 The Elixir Team
# SPDX-FileCopyrightText: 2012 Plataformatec

Code.require_file("../test_helper.exs", __DIR__)

defmodule Kernel.InstrumentLocalTest do
  use ExUnit.Case

  def instrument(map, _opts), do: map

  def instrument_local(map, opts) do
    %{module: module, file: file, definitions: [{fun_arity, kind, _meta, clauses}]} = map
    ^file = __ENV__.file
    probe = {{:., [], [__MODULE__, :hit]}, [], [{:{}, [], [opts, module, kind, fun_arity]}]}

    for {meta, args, guards, body} <- clauses do
      {meta, args, guards, {:__block__, [], [probe, body]}}
    end
  end

  def hit(key) do
    send(self(), {:hit, key})
    :ok
  end

  defmodule WithoutLocal do
    def instrument(map, _opts), do: map
  end

  setup do
    Code.put_compiler_option(:instrument, {__MODULE__, :opts})
    on_exit(fn -> Code.put_compiler_option(:instrument, nil) end)
  end

  test "instruments private macros expanded locally" do
    defmodule PrivateMacro do
      defmacrop double(x), do: quote(do: unquote(x) * 2)
      def four, do: double(2)
      def six, do: double(3)
    end

    key = {:opts, PrivateMacro, :defmacrop, {:double, 1}}
    assert_received {:hit, ^key}
    assert_received {:hit, ^key}
    refute_received {:hit, _}

    assert PrivateMacro.four() == 4
    assert PrivateMacro.six() == 6
  end

  test "instruments public macros and the local functions they call when expanded locally" do
    defmodule PublicMacro do
      defmacro triple(x), do: build(x)
      defp build(x), do: quote(do: unquote(x) * 3)
      def nine, do: triple(3)
      def build_at_runtime, do: build(1)
    end

    assert_received {:hit, {:opts, PublicMacro, :defmacro, {:triple, 1}}}
    assert_received {:hit, {:opts, PublicMacro, :defp, {:build, 1}}}
    refute_received {:hit, _}

    assert PublicMacro.nine() == 9
    assert {:*, _, [1, 3]} = PublicMacro.build_at_runtime()
    refute_received {:hit, _}
  end

  test "instruments the clauses of macros with default arguments" do
    defmodule DefaultsMacro do
      defmacrop add(x, y \\ 1), do: quote(do: unquote(x) + unquote(y))
      def two, do: add(1)
    end

    assert_received {:hit, {:opts, DefaultsMacro, :defmacrop, {:add, 1}}}
    assert_received {:hit, {:opts, DefaultsMacro, :defmacrop, {:add, 2}}}
    refute_received {:hit, _}

    assert DefaultsMacro.two() == 2
  end

  test "passes a module given without options an empty list" do
    Code.put_compiler_option(:instrument, __MODULE__)

    defmodule NoOptions do
      defmacrop double(x), do: quote(do: unquote(x) * 2)
      def four, do: double(2)
    end

    assert_received {:hit, {[], NoOptions, :defmacrop, {:double, 1}}}
    assert NoOptions.four() == 4
  end

  test "does not instrument when the module doesn't export instrument_local/2" do
    Code.put_compiler_option(:instrument, WithoutLocal)

    defmodule NoLocalCallback do
      defmacrop double(x), do: quote(do: unquote(x) * 2)
      def four, do: double(2)
    end

    refute_received {:hit, _}
    assert NoLocalCallback.four() == 4
  end

  test "does not instrument without the :instrument option" do
    Code.put_compiler_option(:instrument, nil)

    defmodule NoInstrument do
      defmacrop double(x), do: quote(do: unquote(x) * 2)
      def four, do: double(2)
    end

    refute_received {:hit, _}
    assert NoInstrument.four() == 4
  end
end
