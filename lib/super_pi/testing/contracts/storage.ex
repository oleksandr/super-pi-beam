defmodule SuperPi.Testing.Contracts.Storage do
  @moduledoc """
  A shared test suite for the durable operations of `SuperPi.Durable`: append, sequence numbers,
  snapshots and task transitions. Every storage backend must pass it.

      defmodule StorageContractSQLiteTest do
        use SuperPi.Testing.Contracts.Storage, backend: :sqlite
      end

      defmodule StorageContractPostgresTest do
        use SuperPi.Testing.Contracts.Storage, backend: :postgres
      end

  `backend:` names the backend that the module covers. The module runs only when the run uses
  that backend (`SUPER_PI_STORAGE_BACKEND`, read as `:storage_backend`). Otherwise every test is
  skipped with a reason that names both backends, so a skip is visible in the output.

  A `:postgres` module also gets `@moduletag :postgres`. The default run excludes the tag.
  `make test-postgres` runs it, after it has run the whole suite on PostgreSQL.

  ## What the suite checks

  - **Append.** Entries get strictly increasing `seq` values, keep their kind, data and edits, and
    read back in order. `head_entry_id: :self` and an explicit head work. A commit that raises
    leaves no entry.
  - **Sequence.** `next_seq!/0` is strictly increasing and `current_seq/0` reports the last value.
  - **Snapshot.** `pi.agent` changes are visible to `Doc.snapshot/3`, and `Doc.snapshot_as_of/3`
    returns the value at an earlier `seq`. A snapshot that is rebuilt from the database after the
    cache is cleared equals the cached one. A fork copies the agent as of its entry and gets a
    new provider session.
  - **Task transitions.** `pending -> running -> completed`, a second `start_task/1` is refused,
    `checkpoint_task/3` needs a running task, a settled task does not move, `fail_task/2` and
    `cancel_task/2` settle, an owner with a live child is `completing` until the child settles,
    and `reconcile_on_open!/1` puts a running task back to `pending`.

  The generated module uses `SuperPi.DataCase` and is not `async`.

  ## Compilation

  This module compiles in every environment. The macro references `ExUnit` in the generated
  module only.
  """

  @backends [:sqlite, :postgres]

  @doc "The backends that a module can cover."
  @spec backends() :: [:sqlite | :postgres]
  def backends, do: @backends

  @doc "The backend of this run, as `:sqlite` or `:postgres`."
  @spec active_backend() :: :sqlite | :postgres
  def active_backend, do: Application.get_env(:super_pi, :storage_backend, :sqlite)

  @doc false
  defmacro __using__(opts) do
    backend = Keyword.fetch!(opts, :backend)

    unless backend in @backends,
      do:
        raise(
          ArgumentError,
          "backend must be one of #{inspect(@backends)}, got #{inspect(backend)}"
        )

    quote do
      use SuperPi.DataCase, async: false

      import Ecto.Query

      alias SuperPi.Repo
      alias SuperPi.Durable.{Doc, Storage, TaskEngine}
      alias SuperPi.Durable.Schemas.Entry
      alias SuperPi.Testing.Contracts.Storage, as: StorageContract

      @contract_backend unquote(backend)

      if @contract_backend == :postgres, do: @moduletag(:postgres)

      if StorageContract.active_backend() != @contract_backend do
        @moduletag skip:
                     "this module covers #{@contract_backend}; the run uses " <>
                       "#{StorageContract.active_backend()}"
      end

      describe "#{@contract_backend} append" do
        test "entries get increasing seq values and read back in order" do
          conv = Storage.create_conversation!()

          appended =
            for {kind, n} <- [{"pi.message", 1}, {"pi.event", 2}, {"pi.message", 3}] do
              Storage.append_entry!(conv.id, kind, %{"n" => n, "nested" => %{"k" => [n]}})
            end

          seqs = Enum.map(appended, & &1.seq)
          assert seqs == Enum.sort(seqs)
          assert length(Enum.uniq(seqs)) == 3
          assert hd(seqs) > conv.created_seq

          stored =
            Repo.all(from(e in Entry, where: e.conversation_id == ^conv.id, order_by: e.seq))

          assert Enum.map(stored, & &1.kind) == ["pi.message", "pi.event", "pi.message"]
          assert Enum.map(stored, & &1.data["n"]) == [1, 2, 3]

          assert Enum.map(stored, & &1.data["nested"]) == [
                   %{"k" => [1]},
                   %{"k" => [2]},
                   %{"k" => [3]}
                 ]
        end

        test "edits and head entries are kept" do
          conv = Storage.create_conversation!()
          first = Storage.append_entry!(conv.id, "pi.message", %{"n" => 1})

          second =
            Storage.append_entry!(conv.id, "pi.message", %{"n" => 2}, head_entry_id: first.id)

          reset = Storage.append_entry!(conv.id, "pi.reset", %{}, head_entry_id: :self)

          edits = [%{"op" => "replace", "path" => "/n", "value" => 9}]
          edited = Storage.append_entry!(conv.id, "pi.message", %{"n" => 3}, edits: edits)

          assert Repo.get!(Entry, first.id).head_entry_id == nil
          assert Repo.get!(Entry, second.id).head_entry_id == first.id
          assert Repo.get!(Entry, reset.id).head_entry_id == reset.id
          assert Repo.get!(Entry, edited.id).edits == %{"items" => edits}
        end

        test "a commit that raises leaves no entry" do
          conv = Storage.create_conversation!()
          Storage.append_entry!(conv.id, "pi.message", %{"n" => 1})

          assert_raise RuntimeError, "abort the commit", fn ->
            Storage.commit(fn seq ->
              Repo.insert!(%Entry{
                conversation_id: conv.id,
                seq: seq,
                kind: "pi.message",
                data: %{}
              })

              raise "abort the commit"
            end)
          end

          kinds = Repo.all(from(e in Entry, where: e.conversation_id == ^conv.id, select: e.kind))
          assert kinds == ["pi.message"]
        end

        test "commit returns the value of its function and hands it a fresh seq" do
          first = Storage.commit(& &1)
          second = Storage.commit(& &1)
          assert is_integer(first) and second > first
        end
      end

      describe "#{@contract_backend} sequence" do
        test "next_seq! is strictly increasing and current_seq reports the last value" do
          values = for _ <- 1..5, do: Storage.next_seq!()
          assert values == Enum.sort(values)
          assert length(Enum.uniq(values)) == 5
          assert Storage.current_seq() == List.last(values)
        end
      end

      describe "#{@contract_backend} snapshot" do
        test "agent changes are visible, and as-of reads return the older value" do
          conv = Storage.create_conversation!(agent: %{"model" => "a", "keep" => true})
          at_a = Storage.current_seq()

          Storage.configure_agent!(conv.id, %{"model" => "b"})
          at_b = Storage.current_seq()
          Storage.configure_agent!(conv.id, %{"model" => "c", "keep" => nil})

          assert %{"model" => "c"} = latest = Doc.snapshot("conversation", conv.id, "pi.agent")
          refute Map.has_key?(latest, "keep")
          assert %{"model" => "b", "keep" => true} = Doc.snapshot_as_of(conv.id, "pi.agent", at_b)
          assert %{"model" => "a", "keep" => true} = Doc.snapshot_as_of(conv.id, "pi.agent", at_a)
        end

        test "a snapshot rebuilt from the database equals the cached one" do
          conv = Storage.create_conversation!(agent: %{"model" => "a"})
          for n <- 1..3, do: Storage.configure_agent!(conv.id, %{"step" => n})

          cached = Doc.snapshot("conversation", conv.id, "pi.agent")
          assert cached["step"] == 3

          :ets.delete_all_objects(:super_pi_doc_cache)
          assert Doc.snapshot("conversation", conv.id, "pi.agent") == cached
          assert Doc.snapshot_for_update("conversation", conv.id, "pi.agent") == cached
        end

        test "a fork copies the agent as of its entry and gets a new provider session" do
          parent = Storage.create_conversation!(agent: %{"model" => "a"})
          entry = Storage.append_entry!(parent.id, "pi.message", %{"n" => 1})
          Storage.configure_agent!(parent.id, %{"model" => "later"})

          fork = Storage.fork_conversation!(parent.id, entry.id)

          assert fork.parent_conversation_id == parent.id
          assert fork.parent_entry_id == entry.id
          assert Doc.snapshot("conversation", fork.id, "pi.agent")["model"] == "a"
          assert Doc.snapshot("conversation", parent.id, "pi.agent")["model"] == "later"

          parent_session = Doc.snapshot("conversation", parent.id, "pi.provider")["sessionId"]
          fork_session = Doc.snapshot("conversation", fork.id, "pi.provider")["sessionId"]
          assert is_binary(fork_session) and fork_session != parent_session
        end
      end

      describe "#{@contract_backend} task transitions" do
        setup do
          %{conv: Storage.create_conversation!()}
        end

        test "pending to running to completed, with a rising updated_seq", %{conv: conv} do
          {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation", %{"k" => 1})
          assert %{status: "pending", phase: "init", input: %{"k" => 1}} = task

          {:ok, running} = TaskEngine.start_task(task.id)
          assert running.status == "running"
          assert running.owner_node == Atom.to_string(node())
          assert running.updated_seq > task.updated_seq

          {:ok, checkpointed} = TaskEngine.checkpoint_task(task.id, "streaming_llm", %{"m" => 1})
          assert %{status: "running", phase: "streaming_llm"} = checkpointed
          assert checkpointed.state == %{"m" => 1, "phase" => "streaming_llm"}

          {:ok, done} = TaskEngine.complete_task(task.id, %{"answer" => 42})
          assert %{status: "completed", result: %{"answer" => 42}} = done
          assert done.updated_seq > checkpointed.updated_seq
        end

        test "a second start is refused, and a task that is not running cannot checkpoint", %{
          conv: conv
        } do
          {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation")

          assert {:error, {:invalid_status, "pending"}} =
                   TaskEngine.checkpoint_task(task.id, "p", %{})

          assert {:ok, _} = TaskEngine.start_task(task.id)
          assert {:error, :already_running} = TaskEngine.start_task(task.id)
          assert TaskEngine.get_task(task.id).status == "running"
        end

        test "a settled task does not move", %{conv: conv} do
          {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation")
          {:ok, _} = TaskEngine.start_task(task.id)
          {:ok, _} = TaskEngine.complete_task(task.id, %{"n" => 1})

          assert {:error, _changeset} = TaskEngine.transition_task(task.id, "running")

          assert {:error, {:invalid_status, "completed"}} =
                   TaskEngine.checkpoint_task(task.id, "p", %{})

          # Settling again returns the stored task and keeps its result.
          assert {:ok, %{status: "completed", result: %{"n" => 1}}} =
                   TaskEngine.fail_task(task.id, "too late")

          assert {:error, :not_found} = TaskEngine.transition_task(-1, "running")
        end

        test "fail_task and cancel_task settle a running task", %{conv: conv} do
          {:ok, failing} = TaskEngine.create_task(conv.id, "pi.generation")
          {:ok, _} = TaskEngine.start_task(failing.id)

          assert {:ok, %{status: "failed", result: %{"error" => "boom"}}} =
                   TaskEngine.fail_task(failing.id, "boom")

          {:ok, cancelling} = TaskEngine.create_task(conv.id, "pi.generation")
          {:ok, _} = TaskEngine.start_task(cancelling.id)

          assert {:ok, %{status: "cancelled", result: %{"reason" => "cancelled"}}} =
                   TaskEngine.cancel_task(cancelling.id)
        end

        test "an owner with a live child completes only after the child settles", %{conv: conv} do
          {:ok, owner} = TaskEngine.create_task(conv.id, "pi.generation")
          {:ok, _} = TaskEngine.start_task(owner.id)
          {:ok, child} = TaskEngine.create_task(conv.id, "pi.tool", %{}, owner_task_id: owner.id)
          {:ok, _} = TaskEngine.start_task(child.id)

          assert {:ok, %{status: "completing"}} = TaskEngine.complete_task(owner.id, %{"r" => 1})
          assert {:ok, %{status: "completed"}} = TaskEngine.complete_task(child.id)
          assert %{status: "completed", result: %{"r" => 1}} = TaskEngine.get_task(owner.id)
        end

        test "a task cannot be created for a missing conversation or a settled owner", %{
          conv: conv
        } do
          assert {:error, :conversation_not_found} = TaskEngine.create_task(-1, "pi.generation")

          {:ok, owner} = TaskEngine.create_task(conv.id, "pi.generation")
          {:ok, _} = TaskEngine.start_task(owner.id)
          {:ok, _} = TaskEngine.complete_task(owner.id)

          assert {:error, :invalid_owner_state} =
                   TaskEngine.create_task(conv.id, "pi.tool", %{}, owner_task_id: owner.id)
        end

        test "reconcile_on_open! resets a running task to pending and counts the attempt", %{
          conv: conv
        } do
          {:ok, task} = TaskEngine.create_task(conv.id, "pi.generation")
          {:ok, _} = TaskEngine.start_task(task.id)

          TaskEngine.reconcile_on_open!(conv.id)

          assert %{status: "pending", attempt: 1} = TaskEngine.get_task(task.id)
          assert TaskEngine.next_pending_generation(conv.id).id == task.id
        end
      end
    end
  end
end
