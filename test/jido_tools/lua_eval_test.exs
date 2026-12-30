defmodule Jido.Tools.LuaEvalTest do
  use ExUnit.Case, async: true

  alias Jido.Action.Error
  alias Jido.Tools.LuaEval

  @context %{}

  describe "basic execution" do
    test "executes simple arithmetic" do
      assert {:ok, %{results: [4]}} = LuaEval.run(%{code: "return 2 + 2"}, @context)
    end

    test "executes string operations" do
      assert {:ok, %{results: ["hello world"]}} =
               LuaEval.run(%{code: "return 'hello ' .. 'world'"}, @context)
    end

    test "executes multiple return values" do
      assert {:ok, %{results: [1, 2, 3]}} = LuaEval.run(%{code: "return 1, 2, 3"}, @context)
    end
  end

  describe "globals injection" do
    test "injects number globals" do
      params = %{code: "return x + 5", globals: %{"x" => 10}}
      assert {:ok, %{results: [15]}} = LuaEval.run(params, @context)
    end

    test "injects string globals" do
      params = %{code: "return greeting .. ' world'", globals: %{"greeting" => "hello"}}
      assert {:ok, %{results: ["hello world"]}} = LuaEval.run(params, @context)
    end

    test "injects atom-keyed globals" do
      params = %{code: "return x * 2", globals: %{x: 21}}
      assert {:ok, %{results: [42]}} = LuaEval.run(params, @context)
    end

    test "injects multiple globals" do
      params = %{code: "return a + b", globals: %{"a" => 10, "b" => 32}}
      assert {:ok, %{results: [42]}} = LuaEval.run(params, @context)
    end

    test "returns a structured error for unsupported global values" do
      params = %{code: "return bad", globals: %{"bad" => self()}}

      assert {:error, %Error.ExecutionFailureError{} = error} = LuaEval.run(params, @context)
      assert error.details[:type] == :lua_error
      assert %{type: :lua_error, message: message} = error.details[:reason]
      assert message =~ "Failed to encode"
      refute message =~ "Lua task exited"
    end
  end

  describe "return modes" do
    test "returns first value only" do
      params = %{code: "return 1, 2, 3", return_mode: :first}
      assert {:ok, %{result: 1}} = LuaEval.run(params, @context)
    end

    test "returns list of values" do
      params = %{code: "return 1, 2, 3", return_mode: :list}
      assert {:ok, %{results: [1, 2, 3]}} = LuaEval.run(params, @context)
    end

    test "returns empty list for no return values" do
      params = %{code: "local x = 1", return_mode: :list}
      assert {:ok, %{results: []}} = LuaEval.run(params, @context)
    end

    test "returns nil for first when no return values" do
      params = %{code: "local x = 1", return_mode: :first}
      assert {:ok, %{result: nil}} = LuaEval.run(params, @context)
    end
  end

  describe "error handling" do
    test "handles compile errors" do
      assert {:error, %Error.ExecutionFailureError{} = error} =
               LuaEval.run(%{code: "return 2 +"}, @context)

      assert error.details[:type] == :compile_error
      assert %{type: :compile_error, message: message} = error.details[:reason]
      assert is_binary(message)
    end

    test "handles runtime errors" do
      assert {:error, %Error.ExecutionFailureError{} = error} =
               LuaEval.run(%{code: "error('boom')"}, @context)

      assert error.details[:type] == :lua_error
      assert %{type: :lua_error, message: message} = error.details[:reason]
      assert message =~ "boom"
    end

    test "handles invalid operations" do
      assert {:error, %Error.ExecutionFailureError{} = error} =
               LuaEval.run(%{code: "return nil + 5", timeout_ms: 3_000}, @context)

      assert error.details[:type] == :lua_error
      assert %{type: :lua_error, message: _} = error.details[:reason]
    end
  end

  describe "timeout enforcement" do
    test "enforces timeout on infinite loop" do
      params = %{code: "while true do end", timeout_ms: 50}
      assert {:error, %Error.TimeoutError{} = error} = LuaEval.run(params, @context)
      assert error.timeout == 50
      assert error.details[:reason] == %{type: :timeout, timeout_ms: 50}
    end

    test "allows execution within timeout" do
      params = %{code: "return 42", timeout_ms: 1000}
      assert {:ok, %{results: [42]}} = LuaEval.run(params, @context)
    end

    test "waits briefly for a result after a normal task down message" do
      ref = make_ref()
      monitor_ref = make_ref()
      pid = spawn(fn -> Process.sleep(200) end)
      parent = self()

      spawn(fn ->
        send(parent, {:DOWN, monitor_ref, :process, pid, :normal})
        Process.sleep(10)
        send(parent, {:lua_eval_result, ref, {:ok, %{results: [42]}}})
      end)

      assert {:ok, {:ok, %{results: [42]}}} =
               LuaEval.await_lua_result(ref, pid, monitor_ref, 50)
    end
  end

  describe "sandbox security" do
    test "blocks os.getenv by default" do
      params = %{code: "return os.getenv('HOME')"}
      assert {:error, %Error.ExecutionFailureError{} = error} = LuaEval.run(params, @context)
      assert error.details[:type] == :lua_error
    end

    test "blocks require by default" do
      params = %{code: "require('os')"}
      assert {:error, %Error.ExecutionFailureError{} = error} = LuaEval.run(params, @context)
      assert error.details[:type] == :lua_error
    end

    test "allows safe math operations" do
      params = %{code: "return math.sqrt(16)", timeout_ms: 3000}
      assert {:ok, %{results: [4.0]}} = LuaEval.run(params, @context)
    end

    test "allows safe string operations" do
      params = %{code: "return string.upper('hello')", timeout_ms: 3000}
      assert {:ok, %{results: ["HELLO"]}} = LuaEval.run(params, @context)
    end

    test "allows safe table operations" do
      params = %{code: "local t = {1,2,3}; return table.concat(t, ',')", timeout_ms: 3000}
      assert {:ok, %{results: ["1,2,3"]}} = LuaEval.run(params, @context)
    end

    test "allows unsafe libs when explicitly enabled" do
      params = %{code: "return os.getenv('HOME')", enable_unsafe_libs: true, timeout_ms: 3000}

      assert {:ok, %{results: [home]}} = LuaEval.run(params, @context)
      assert is_binary(home)
    end
  end

  describe "resource limits" do
    test "limits nested Lua call depth" do
      params = %{
        code: "local function recurse() return recurse() end; return recurse()",
        max_call_depth: 8,
        timeout_ms: 1000
      }

      assert {:error, %Error.ExecutionFailureError{} = error} = LuaEval.run(params, @context)
      assert error.details[:type] == :lua_error
      assert %{type: :lua_error, message: message} = error.details[:reason]
      assert message =~ "stack overflow"
    end

    @tag :capture_log
    test "enforces max heap limit in the isolated Lua task" do
      params = %{
        code: "local t = {}; for i = 1, 1000000 do t[i] = i end; return #t",
        max_heap_bytes: 1_000_000,
        timeout_ms: 3000
      }

      assert {:error, %Error.ExecutionFailureError{} = error} = LuaEval.run(params, @context)
      assert error.details[:type] == :lua_error
      assert %{type: :lua_error, message: message} = error.details[:reason]
      assert message =~ "Lua task exited"
    end
  end

  describe "instruction budget" do
    test "stops a runaway loop when the budget is exceeded" do
      params = %{
        code: "local i = 0; while true do i = i + 1 end",
        max_instructions: 10_000,
        timeout_ms: 5000
      }

      assert {:error, %Error.ExecutionFailureError{} = error} = LuaEval.run(params, @context)
      assert error.details[:type] == :lua_error
      assert %{type: :lua_error, message: message} = error.details[:reason]
      assert message =~ "instruction budget exceeded"
    end

    test "allows execution within the budget" do
      params = %{
        code: "local s = 0; for i = 1, 10 do s = s + i end; return s",
        max_instructions: 10_000
      }

      assert {:ok, %{results: [55]}} = LuaEval.run(params, @context)
    end

    test "passes max_instructions through for lua 1.0" do
      assert {:ok, opts} = LuaEval.put_max_instructions([], 500, ~c"1.0.2")
      assert opts[:max_instructions] == 500
    end

    test "leaves options unchanged when max_instructions is 0" do
      assert {:ok, []} = LuaEval.put_max_instructions([], 0, ~c"0.4.0")
    end

    test "rejects max_instructions for lua 0.4 with a dependency error" do
      assert {:error, %Error.ExecutionFailureError{} = error} =
               LuaEval.put_max_instructions([], 500, ~c"0.4.0")

      assert error.details[:type] == :dependency_error
      assert %{type: :dependency_error, message: message} = error.details[:reason]
      assert message =~ "requires lua >= 1.0.0-rc.3"
    end
  end

  describe "additional sandboxed paths" do
    test "default sandbox leaves os.time reachable" do
      assert {:ok, %{result: time}} =
               LuaEval.run(%{code: "return os.time()", return_mode: :first}, @context)

      assert is_integer(time)
    end

    for {name, code} <- [
          {"os.time", "return os.time()"},
          {"os.date", "return os.date('%Y')"},
          {"os.clock", "return os.clock()"},
          {"debug", "return debug.traceback()"},
          {"collectgarbage", "return collectgarbage('count')"}
        ] do
      test "blocks #{name} when listed" do
        params = %{
          code: unquote(code),
          sandboxed_paths: [
            ["os", "time"],
            ["os", "date"],
            ["os", "clock"],
            ["debug"],
            ["collectgarbage"]
          ]
        }

        assert {:error, %Error.ExecutionFailureError{} = error} = LuaEval.run(params, @context)
        assert error.details[:type] == :lua_error
        assert %{type: :lua_error, message: message} = error.details[:reason]
        # A listed function raises "... is sandboxed"; a listed table (debug) is replaced by
        # a sandboxed function, so indexing it fails.
        assert message =~ "sandboxed" or message =~ "global 'debug'"
      end
    end

    test "keeps the default sandbox when extra paths are given" do
      params = %{code: "return os.getenv('HOME')", sandboxed_paths: [["os", "time"]]}
      assert {:error, %Error.ExecutionFailureError{}} = LuaEval.run(params, @context)
    end

    test "leaves unlisted functions available" do
      params = %{
        code: "return math.floor(7 / 2)",
        sandboxed_paths: [["os", "time"]],
        return_mode: :first
      }

      assert {:ok, %{result: 3}} = LuaEval.run(params, @context)
    end
  end

  describe "string size cap" do
    test "refuses a string past the cap before building it" do
      params = %{code: "return #string.rep('x', 100000)", max_string_bytes: 65_536}

      assert {:error, %Error.ExecutionFailureError{} = error} = LuaEval.run(params, @context)
      assert %{type: :lua_error, message: message} = error.details[:reason]
      assert message =~ "resulting string too large"
    end

    test "refuses concatenation past the cap" do
      params = %{
        code: "local s = 'x' for i = 1, 20 do s = s .. s end return #s",
        max_string_bytes: 65_536
      }

      assert {:error, %Error.ExecutionFailureError{}} = LuaEval.run(params, @context)
    end

    test "allows strings within the cap" do
      params = %{
        code: "return #string.rep('x', 1000)",
        max_string_bytes: 65_536,
        return_mode: :first
      }

      assert {:ok, %{result: 1000}} = LuaEval.run(params, @context)
    end

    test "leaves options unchanged when max_string_bytes is 0" do
      assert {:ok, []} = LuaEval.put_max_string_bytes([], 0)
    end
  end

  describe "heap limit and large strings" do
    @tag :capture_log
    test "counts large strings, which live outside the process heap" do
      params = %{
        code: "local t = {} for i = 1, 200 do t[i] = string.rep('x', 1000000) .. i end return #t",
        max_heap_bytes: 16_000_000,
        timeout_ms: 5000
      }

      assert {:error, %Error.ExecutionFailureError{} = error} = LuaEval.run(params, @context)
      assert %{type: :lua_error, message: message} = error.details[:reason]
      assert message =~ "Lua task exited"
    end
  end

  describe "lua dependency compatibility" do
    test "builds default options for lua 0.4" do
      assert {:ok, []} = LuaEval.build_lua_options(false, 0, ~c"0.4.0")
    end

    test "preserves unsafe-lib opt-in for lua 0.4" do
      assert {:ok, [sandboxed: []]} = LuaEval.build_lua_options(true, 0, ~c"0.4.0")
    end

    test "passes max_call_depth through for lua 1.0" do
      assert {:ok, opts} = LuaEval.build_lua_options(false, 8, ~c"1.0.0-rc.1")
      assert opts[:max_call_depth] == 8
    end

    test "passes max_call_depth through for lua 1.1" do
      assert {:ok, opts} = LuaEval.build_lua_options(false, 8, ~c"1.1.0")
      assert opts[:max_call_depth] == 8
    end

    test "falls back to installed capabilities when lua version is unavailable" do
      assert {:ok, opts} = LuaEval.build_lua_options(false, 8, nil)
      assert opts[:max_call_depth] == 8
    end

    test "falls back to installed capabilities when lua version is not semver" do
      assert {:ok, opts} = LuaEval.build_lua_options(false, 8, "local-dev")
      assert opts[:max_call_depth] == 8
    end

    test "rejects max_call_depth for lua 0.4 with a dependency error" do
      assert {:error, %Error.ExecutionFailureError{} = error} =
               LuaEval.build_lua_options(false, 8, ~c"0.4.0")

      assert error.details[:type] == :dependency_error
      assert %{type: :dependency_error, message: message} = error.details[:reason]
      assert message =~ "requires lua ~> 1.0.0-rc"
    end
  end

  describe "tool definition" do
    test "generates valid tool definition" do
      tool = LuaEval.to_tool()

      assert tool.name == "lua_eval"
      assert tool.description =~ "Execute a Lua code string"
      assert tool.parameters_schema["required"] == ["code"]

      # Verify all parameters are present
      properties = tool.parameters_schema["properties"]
      assert Map.has_key?(properties, "code")
      assert Map.has_key?(properties, "globals")
      assert Map.has_key?(properties, "return_mode")
      assert Map.has_key?(properties, "enable_unsafe_libs")
      assert Map.has_key?(properties, "timeout_ms")
      assert Map.has_key?(properties, "max_call_depth")
      assert Map.has_key?(properties, "max_heap_bytes")
      assert Map.has_key?(properties, "max_instructions")
      assert Map.has_key?(properties, "sandboxed_paths")
      assert Map.has_key?(properties, "max_string_bytes")
    end
  end
end
