defmodule Jido.Action.ToolTest do
  use JidoTest.ActionCase, async: true

  alias Jido.Action.Tool
  alias JidoTest.TestActions

  @moduletag :capture_log

  describe "to_tool/1" do
    test "converts a Jido Exec to a tool representation" do
      tool = Tool.to_tool(TestActions.BasicAction)

      assert tool.name == "basic_action"
      assert tool.description == "A basic action for testing"
      assert is_function(tool.function, 2)
      assert is_map(tool.parameters_schema)
    end

    test "generates correct parameters schema" do
      tool = Tool.to_tool(TestActions.BasicAction)

      assert tool.parameters_schema == %{
               "type" => "object",
               "properties" => %{
                 "value" => %{
                   "type" => "integer",
                   "description" => "No description provided."
                 }
               },
               "required" => ["value"]
             }
    end
  end

  describe "to_tool/2 strict mode" do
    test "to_tool/1 remains legacy non-strict by default" do
      tool = Tool.to_tool(TestActions.BasicAction)
      refute Map.has_key?(tool.parameters_schema, "additionalProperties")
    end

    test "applies strict additionalProperties recursively when enabled" do
      tool = Tool.to_tool(TestActions.SchemaAction, strict: true)

      assert tool.parameters_schema["additionalProperties"] == false
      assert tool.parameters_schema["properties"]["map"]["additionalProperties"] == false
    end

    test "supports explicit strict false override" do
      tool = Tool.to_tool(TestActions.BasicAction, strict: false)
      refute Map.has_key?(tool.parameters_schema, "additionalProperties")
    end

    test "Action module to_tool/0 defaults to strict schemas" do
      tool = TestActions.BasicAction.to_tool()
      assert tool.parameters_schema["additionalProperties"] == false
    end
  end

  describe "execute_action/3" do
    test "keeps permissive numeric conversion by default" do
      assert {:ok, result} =
               Tool.execute_action(TestActions.BasicAction, %{"value" => "42abc"}, %{})

      assert Jason.decode!(result) == %{"value" => 42}
    end

    test "returns JSON-encoded error on failure" do
      params = %{"invalid" => "params"}
      context = %{}

      assert {:error, error} = Tool.execute_action(TestActions.BasicAction, params, context)
      assert {:ok, %{"error" => _}} = Jason.decode(error)
    end

    test "sanitizes successful structured results before JSON encoding" do
      defmodule StructuredResultAction do
        use Jido.Action,
          name: "structured_result_action",
          description: "Returns a structured result"

        defmodule Result do
          defstruct [:state, :meta]
        end

        def run(_params, _context) do
          {:ok, %Result{state: :done, meta: {:ok, 1}}}
        end
      end

      assert {:ok, result} = Tool.execute_action(StructuredResultAction, %{}, %{})
      assert {:ok, decoded} = Jason.decode(result)
      assert decoded["__struct__"] =~ "StructuredResultAction.Result"
      assert decoded["state"] == "done"
      assert decoded["meta"] == ["ok", 1]
    end

    test "returns JSON-encoded error when exception inspection is unsafe" do
      defmodule UninspectableErrorAction do
        use Jido.Action,
          name: "uninspectable_error_action",
          description: "Returns an uninspectable action error"

        def run(_params, _context) do
          {:error,
           Jido.Action.Error.execution_error(%JidoTest.Support.RaisingInspectStruct{value: 1})}
        end
      end

      assert {:error, error} = Tool.execute_action(UninspectableErrorAction, %{}, %{})
      assert {:ok, %{"error" => message}} = Jason.decode(error)
      assert message =~ "RaisingInspectStruct"
    end
  end

  describe "numeric coercion for NimbleOptions schemas" do
    @schema [count: [type: :integer], rate: [type: :float]]

    test "the default and explicit permissive mode accept numeric prefixes" do
      params = %{"count" => "123junk", "rate" => "3.5ms"}
      expected = %{count: 123, rate: 3.5}

      assert Tool.convert_params_using_schema(params, @schema) === expected

      assert Tool.convert_params_using_schema(params, @schema, numeric_coercion: :permissive) ===
               expected

      assert Tool.convert_params_using_schema(%{count: "2.5"}, @schema) === %{count: 2}
    end

    test "strict mode converts complete numbers and preserves invalid strings for validation" do
      opts = [numeric_coercion: :strict]

      assert Tool.convert_params_using_schema(%{"count" => "-42", "rate" => "3.5"}, @schema, opts) ===
               %{count: -42, rate: 3.5}

      assert Tool.convert_params_using_schema(%{count: 42, rate: 3}, @schema, opts) ===
               %{count: 42, rate: 3.0}

      for {count, rate} <- [{"123junk", "3.5ms"}, {"2.5", "3.5 "}, {"", "invalid"}] do
        params = %{"count" => count, "rate" => rate}

        assert Tool.convert_params_using_schema(params, @schema, opts) ===
                 %{count: count, rate: rate}
      end
    end

    test "disabled mode preserves numeric types and still normalizes keys" do
      opts = [numeric_coercion: :disabled]

      assert Tool.convert_params_using_schema(%{"count" => "42", "rate" => "3.5"}, @schema, opts) ===
               %{count: "42", rate: "3.5"}

      assert Tool.convert_params_using_schema(%{count: 42, rate: 3}, @schema, opts) ===
               %{count: 42, rate: 3}
    end

    test "execute_action/4 lets schema validation reject unconverted strings" do
      for {mode, value} <- [strict: "2.5", disabled: "42"] do
        assert {:error, error} =
                 Tool.execute_action(TestActions.BasicAction, %{"value" => value}, %{},
                   numeric_coercion: mode
                 )

        assert %{"error" => message} = Jason.decode!(error)
        assert message =~ "integer"
      end

      params = %{"value" => "3.5ms", "amount" => 2.0}

      assert {:error, error} =
               Tool.execute_action(TestActions.Divide, params, %{}, numeric_coercion: :strict)

      assert Jason.decode!(error)["error"] =~ "float"
    end

    test "tool callbacks keep their own mode independent of JSON Schema strictness" do
      strict = Tool.to_tool(TestActions.BasicAction, numeric_coercion: :strict)
      disabled = Tool.to_tool(TestActions.BasicAction, numeric_coercion: :disabled)
      default = TestActions.BasicAction.to_tool()

      assert strict.parameters_schema == Tool.to_tool(TestActions.BasicAction).parameters_schema
      assert {:ok, _} = default.function.(%{"value" => "42abc"}, %{})
      assert {:error, _} = strict.function.(%{"value" => "42abc"}, %{})
      assert {:ok, result} = strict.function.(%{"value" => "42"}, %{})
      assert Jason.decode!(result) == %{"value" => 42}
      assert {:error, _} = disabled.function.(%{"value" => "42"}, %{})
      assert {:ok, _} = disabled.function.(%{"value" => 42}, %{})
    end

    test "rejects an invalid mode before conversion or tool use" do
      assert_raise ArgumentError, ~r/numeric_coercion/, fn ->
        Tool.convert_params_using_schema(%{}, @schema, numeric_coercion: :invalid)
      end

      assert_raise ArgumentError, ~r/numeric_coercion/, fn ->
        Tool.to_tool(TestActions.BasicAction, numeric_coercion: :invalid)
      end
    end
  end

  test "numeric coercion leaves Zoi and JSON Schema values unchanged" do
    zoi = Zoi.map(%{count: Zoi.integer()})
    json = %{"type" => "object", "properties" => %{"count" => %{"type" => "integer"}}}

    for schema <- [zoi, json], mode <- [:permissive, :strict, :disabled] do
      assert Tool.convert_params_using_schema(%{"count" => "42"}, schema, numeric_coercion: mode) ===
               %{count: "42"}
    end
  end

  describe "convert_params_using_schema/2" do
    test "converts string parameters to correct types based on schema" do
      params = %{
        "integer" => "42",
        "float" => "3.14",
        "string" => "hello",
        "unspecified" => "value"
      }

      schema = [
        integer: [type: :integer],
        float: [type: :float],
        string: [type: :string]
      ]

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{
               "unspecified" => "value",
               integer: 42,
               float: 3.14,
               string: "hello"
             }
    end

    test "handles invalid number strings" do
      params = %{
        "integer" => "not_a_number",
        "float" => "invalid"
      }

      schema = [
        integer: [type: :integer],
        float: [type: :float]
      ]

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{
               integer: "not_a_number",
               float: "invalid"
             }
    end

    test "preserves parameters not in schema (open validation semantics)" do
      params = %{
        "in_schema" => "42",
        "not_in_schema" => "value"
      }

      schema = [
        in_schema: [type: :integer]
      ]

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{"not_in_schema" => "value", in_schema: 42}
    end

    test "accepts atom keys in input params" do
      params = %{integer: "42"}
      schema = [integer: [type: :integer]]

      assert Tool.convert_params_using_schema(params, schema) == %{integer: 42}
    end

    test "prefers atom keys over string keys when both provided" do
      params = %{"integer" => "42", integer: "41"}
      schema = [integer: [type: :integer]]

      assert Tool.convert_params_using_schema(params, schema) == %{integer: 41}
    end

    test "preserves unknown atom keys" do
      params = %{in_schema: "1", extra: "x"}
      schema = [in_schema: [type: :integer]]

      assert Tool.convert_params_using_schema(params, schema) == %{in_schema: 1, extra: "x"}
    end

    test "coerces integer to float when schema expects float" do
      params = %{"temperature" => 20}
      schema = [temperature: [type: :float]]

      result = Tool.convert_params_using_schema(params, schema)
      assert result == %{temperature: 20.0}
      assert is_float(result.temperature)
    end

    test "preserves float values when schema expects float" do
      params = %{"temperature" => 20.5}
      schema = [temperature: [type: :float]]

      result = Tool.convert_params_using_schema(params, schema)
      assert result == %{temperature: 20.5}
    end

    test "parses string to float and does not double-coerce" do
      params = %{"temperature" => "20"}
      schema = [temperature: [type: :float]]

      result = Tool.convert_params_using_schema(params, schema)
      assert result == %{temperature: 20.0}
      assert is_float(result.temperature)
    end

    test "preserves nested map payloads for NimbleOptions map fields" do
      params = %{
        "payload" => %{"nested" => %{"value" => "raw"}},
        "count" => "2"
      }

      schema = [
        payload: [type: :map],
        count: [type: :integer]
      ]

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{
               payload: %{"nested" => %{"value" => "raw"}},
               count: 2
             }
    end

    test "recursively converts string keys for nested Zoi map fields" do
      schema =
        Zoi.map(%{
          attributes:
            Zoi.map(%{
              title: Zoi.string() |> Zoi.optional(),
              description: Zoi.string() |> Zoi.optional() |> Zoi.default("")
            }),
          relationships:
            Zoi.map(%{
              workspace:
                Zoi.map(%{
                  data:
                    Zoi.map(%{
                      id: Zoi.uuid(),
                      type: Zoi.string() |> Zoi.default("workspace")
                    })
                })
            })
        })

      params = %{
        "attributes" => %{
          "title" => "Example",
          "description" => "Nested keys are converted"
        },
        "relationships" => %{
          "workspace" => %{
            "data" => %{
              "id" => "550e8400-e29b-41d4-a716-446655440000",
              "type" => "workspace"
            }
          }
        }
      }

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{
               attributes: %{
                 title: "Example",
                 description: "Nested keys are converted"
               },
               relationships: %{
                 workspace: %{
                   data: %{
                     id: "550e8400-e29b-41d4-a716-446655440000",
                     type: "workspace"
                   }
                 }
               }
             }

      assert {:ok, _parsed} = Zoi.parse(schema, result)
    end

    test "recursively converts Zoi map fields inside lists" do
      schema =
        Zoi.map(%{
          items:
            Zoi.list(
              Zoi.map(%{
                id: Zoi.string(),
                metadata: Zoi.map(%{rank: Zoi.integer()})
              })
            )
        })

      params = %{
        "items" => [
          %{"id" => "one", "metadata" => %{"rank" => 1}},
          %{"id" => "two", "metadata" => %{"rank" => 2}}
        ]
      }

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{
               items: [
                 %{id: "one", metadata: %{rank: 1}},
                 %{id: "two", metadata: %{rank: 2}}
               ]
             }

      assert {:ok, _parsed} = Zoi.parse(schema, result)
    end
  end

  describe "convert_params_using_schema/2 with nil values (NimbleOptions schema)" do
    defmodule OptionalNoteAction do
      use Jido.Action,
        name: "optional_note_action",
        schema: [
          name: [type: :string, required: true],
          note: [type: :string]
        ]
    end

    test "drops a nil value for an optional key so the action default applies and validation succeeds" do
      params = %{"name" => "x", "note" => nil}

      result = Tool.convert_params_using_schema(params, OptionalNoteAction.schema())

      assert result == %{name: "x"}
      assert {:ok, %{name: "x"}} = OptionalNoteAction.validate_params(result)
    end

    test "keeps a nil value for a required key so validation still rejects it" do
      params = %{"name" => nil, "note" => "hello"}

      result = Tool.convert_params_using_schema(params, OptionalNoteAction.schema())

      assert result == %{name: nil, note: "hello"}
      assert {:error, _} = OptionalNoteAction.validate_params(result)
    end

    test "preserves an explicit non-nil value for an optional key, coerced as before" do
      schema = [
        name: [type: :string, required: true],
        count: [type: :integer]
      ]

      params = %{"name" => "x", "count" => "3"}

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{name: "x", count: 3}
    end

    test "keeps nil for an optional key whose type accepts nil" do
      schema = [note: [type: :any]]

      result = Tool.convert_params_using_schema(%{"note" => nil}, schema)

      assert result == %{note: nil}
      assert {:ok, [note: nil]} = NimbleOptions.validate(Map.to_list(result), schema)
    end

    test "keeps nil for an optional nullable key" do
      schema = [note: [type: {:or, [:string, nil]}]]

      result = Tool.convert_params_using_schema(%{"note" => nil}, schema)

      assert result == %{note: nil}
      assert {:ok, [note: nil]} = NimbleOptions.validate(Map.to_list(result), schema)
    end

    test "preserves a nil value for an unknown key (open validation semantics)" do
      params = %{"name" => "x", "extra" => nil}

      result = Tool.convert_params_using_schema(params, OptionalNoteAction.schema())

      assert result == %{"extra" => nil, name: "x"}
    end
  end

  describe "convert_params_using_schema/2 with nil values (JSON Schema map)" do
    test "drops a nil value for an optional key" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "note" => %{"type" => "string"}
        },
        "required" => ["name"]
      }

      params = %{"name" => "x", "note" => nil}

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{name: "x"}
    end

    test "keeps a nil value for a required key" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string"},
          "note" => %{"type" => "string"}
        },
        "required" => ["name"]
      }

      params = %{"name" => nil, "note" => "hello"}

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{name: nil, note: "hello"}
    end

    test "keeps nil for an optional nullable key" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "note" => %{"type" => ["string", "null"]}
        },
        "required" => []
      }

      result = Tool.convert_params_using_schema(%{"note" => nil}, schema)

      assert result == %{note: nil}
    end
  end

  describe "convert_params_using_schema/2 with nil values (Zoi schema)" do
    test "drops a nil value for an optional key" do
      schema =
        Zoi.map(%{
          name: Zoi.string(),
          note: Zoi.string() |> Zoi.optional()
        })

      params = %{"name" => "x", "note" => nil}

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{name: "x"}
      assert {:ok, _parsed} = Zoi.parse(schema, result)
    end

    test "keeps a nil value for a required key" do
      schema =
        Zoi.map(%{
          name: Zoi.string(),
          note: Zoi.string() |> Zoi.optional()
        })

      params = %{"name" => nil, "note" => "hello"}

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{name: nil, note: "hello"}
      assert {:error, _} = Zoi.parse(schema, result)
    end

    test "keeps nil for an optional nullable key" do
      schema =
        Zoi.map(%{
          name: Zoi.string(),
          note: Zoi.string() |> Zoi.nullish()
        })

      params = %{"name" => "x", "note" => nil}

      result = Tool.convert_params_using_schema(params, schema)

      assert result == %{name: "x", note: nil}
      assert {:ok, %{name: "x", note: nil}} = Zoi.parse(schema, result)
    end
  end

  describe "build_parameters_schema/1" do
    test "builds correct schema from action schema" do
      schema = TestActions.SchemaAction.schema()
      result = Tool.build_parameters_schema(schema)

      assert result == %{
               "type" => "object",
               "properties" => %{
                 "string" => %{"type" => "string", "description" => "No description provided."},
                 "integer" => %{"type" => "integer", "description" => "No description provided."},
                 "atom" => %{"type" => "string", "description" => "No description provided."},
                 "boolean" => %{"type" => "boolean", "description" => "No description provided."},
                 "list" => %{
                   "type" => "array",
                   "items" => %{"type" => "string"},
                   "description" => "No description provided."
                 },
                 "keyword_list" => %{
                   "type" => "object",
                   "description" => "No description provided."
                 },
                 "map" => %{"type" => "object", "description" => "No description provided."},
                 "custom" => %{"type" => "string", "description" => "No description provided."}
               },
               "required" => []
             }
    end

    test "build_parameters_schema/2 applies strict mode recursively" do
      schema = TestActions.SchemaAction.schema()
      result = Tool.build_parameters_schema(schema, strict: true)

      assert result["additionalProperties"] == false
      assert result["properties"]["map"]["additionalProperties"] == false
    end

    test "build_parameters_schema/2 with strict false preserves legacy output" do
      schema = TestActions.SchemaAction.schema()
      legacy = Tool.build_parameters_schema(schema)
      strict_false = Tool.build_parameters_schema(schema, strict: false)

      assert strict_false == legacy
    end
  end

  # Note: parameter_to_json_schema/1 and nimble_type_to_json_schema_type/1 are now
  # private implementation details in Jido.Action.Schema. The public API is
  # Jido.Action.Schema.to_json_schema/1 and /2 which are tested via build_parameters_schema/1 and /2
end
