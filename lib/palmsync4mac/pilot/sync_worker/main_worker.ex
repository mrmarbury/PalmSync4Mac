defmodule PalmSync4Mac.Pilot.SyncWorker.MainWorker do
  @moduledoc """
  When a sync is initiated it connects to the respective Palm and spawns dynamic sync processes until the sync queue is processed
  """
  use TypedStruct
  use GenServer

  require Logger

  alias PalmSync4Mac.Comms.Pidlp
  alias PalmSync4Mac.Pilot.Helper.SyncWorkers

  typedstruct module: PilotSyncRequest do
    plugin(TypedStructLens)
    plugin(TypedStructNimbleOptions)

    field(:sync_queue, list(mfa()),
      default: [],
      doc:
        "List of MFA to run in the main sync process. palm_user_id and sys_info are always added as the last two args. Workers receive client_sd from GenServer state"
    )

    field(:pre_sync_queue, list(mfa()),
      default: [],
      doc: """
      List of MFA that should always be included in the sync before the main sync happens.
      These are usually tasks to prepare the main sync. Like fetching user info
      """
    )

    field(:post_sync_queue, list(mfa()),
      default: [],
      doc: """
      List of MFA that should always be included in the sync after the main sync happens.
      These items are usually used for cleanup on the Palm and tasks that need to be run after the main sync.
      """
    )

    field(:client_sd, integer(),
      default: -1,
      doc:
        "The client socket descriptor. Default is -1 to indicate no client sd. Will be set automatically after connecting"
    )

    field(:parent_sd, integer(),
      default: -1,
      doc:
        "The parent socket descriptor. Default is -1 to indicate no parent sd. Will be set automatically after connecting"
    )

    field(:connect_wait_timeout, integer(),
      default: 300,
      doc:
        "Timeout in seconds to wait for the connection to the Palm device. Default: 300s. Set to 0 to wait indefinitely"
    )

    field(:port, String.t(),
      default: "usb:",
      doc: "The port to connect to the Palm device. Default: \"usb:\""
    )
  end

  def start_link(opts \\ %PilotSyncRequest{}) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    Logger.info("Starting #{__MODULE__}")
    {:ok, opts, {:continue, :connect}}
  end

  @impl true
  def terminate(reason, state) do
    Logger.info("Stopping #{__MODULE__} at the end of the sync")
    end_sync(state.client_sd, reason)
    Pidlp.pilot_disconnect(state.client_sd, state.parent_sd)
    terminate_children()
    :ok
  end

  # Palm OS commits the sync session bookkeeping — the HotSync log entry, the
  # last-sync timestamps and the user info — only when the device receives the
  # EndOfSync DLP command. A session that simply drops the connection makes
  # the device wait for a timeout and then roll the session back. pilot-link's
  # pi_close does send EndOfSync, but only while its internal socket state is
  # clean, and drops the command silently otherwise, which is why every
  # reference implementation (pilot-install-user, pilot-dlpsh, J-Pilot,
  # coldsync) sends it explicitly instead. A normal stop is reported with
  # status 0 so the device commits the session; every other termination
  # reason is reported with the non-zero "other" status, which the DLP
  # documentation prescribes as the reasonable way to abort a sync. A failed
  # EndOfSync only means the device may revert this session's bookkeeping —
  # it must never block the disconnect below, which releases the sockets.
  defp end_sync(client_sd, reason) when client_sd >= 0 do
    status = if reason == :normal, do: 0, else: 3

    case Pidlp.end_of_sync(client_sd, status) do
      {:ok, _client_sd, _result} ->
        Logger.info("Ended HotSync session with status #{status}")

      {:error, _client_sd, result} ->
        Logger.warning(
          "EndOfSync failed with result #{result}. The Palm may revert this session's bookkeeping."
        )
    end
  end

  defp end_sync(_client_sd, _reason), do: :ok

  @impl true
  def handle_continue(:connect, state) do
    Logger.info("Waiting for Palm for #{state.connect_wait_timeout}s (0 means forever)")

    case(Pidlp.pilot_connect(state.port, state.connect_wait_timeout)) do
      {:ok, client_sd, parent_sd} ->
        Logger.info("Connected to Palm device with client_sd: #{client_sd} on port #{state.port}")
        new_state = %{state | client_sd: client_sd, parent_sd: parent_sd}
        self() |> send(:sync)
        {:noreply, new_state}

      {:error, _client_sd, _parent_sd, message} ->
        Logger.error("Failed to connect: #{message}. Exiting sync.")
        {:stop, :normal, state}
    end
  end

  # pre_sync returns palm_user_id and sys_info from UserInfoWorker/SysInfoWorker,
  # which we inject into all subsequent sync_queue MFAs so workers can associate
  # records with the right device and access device capabilities
  @impl true
  def handle_info(:sync, state) do
    Logger.info("Starting Sync 👷‍♀️")

    case run_pre_sync(state.pre_sync_queue, state.client_sd) do
      {:ok, %{palm_user_id: palm_user_id, sys_info: sys_info}} ->
        Logger.info("Pre-sync succeeded, palm_user_id: #{palm_user_id}")

        sync_queue = inject_sync_context(state.sync_queue, palm_user_id, sys_info)
        full_queue = sync_queue ++ state.post_sync_queue
        do_sync(state, full_queue)

      {:error, reason} ->
        Logger.error(
          "Pre-sync failed: #{inspect(reason)}. Skipping sync queue, running post-sync only."
        )

        do_sync(state, state.post_sync_queue)
    end

    {:stop, :normal, state}
  end

  defp do_sync(_state, []), do: :empty_queue

  defp do_sync(state, mfas) do
    start_queue(mfas, state.client_sd)
    run_queue(mfas)
    :ok
  end

  defp start_queue([], _client_sd), do: :empty_queue

  defp start_queue(mfas, client_sd) do
    mfas
    |> Enum.map(fn {mod, _, _} -> mod end)
    |> Enum.uniq()
    |> Enum.reduce([], fn mod, _acc ->
      worker_struct = struct(mod, client_sd: client_sd)

      case SyncWorkers.start_child({mod, worker_struct}) do
        {:ok, _pid} ->
          Logger.info("Started sync worker #{mod}")

        {:error, reason} ->
          Logger.error("Failed to start #{mod}: #{inspect(reason)}")
      end
    end)
  end

  defp run_queue([]) do
    Logger.info("No more tasks to run")
    :ok
  end

  defp run_queue([{mod, fun, args} | rest]) do
    case apply(mod, fun, args) do
      :ok ->
        Logger.info("-> #{mod}.#{fun}(#{inspect(args)}) completed successfully")
        run_queue(rest)

      {:ok, summary} ->
        # Sync workers report through the summary map (the converter's
        # collectable warnings and per-event failure payloads) — logged
        # here until a reporting UI exists.
        Logger.info(
          "-> #{mod}.#{fun}(#{inspect(args)}) completed with summary: #{inspect(summary)}"
        )

        run_queue(rest)

      {:error, reason} ->
        Logger.error("-> #{mod}.#{fun}(#{inspect(args)}) failed with reason: #{inspect(reason)}")
        run_queue(rest)
    end
  end

  # Empty pre_sync_queue is a configuration error, not a runtime condition.
  # Neither UserInfoWorker nor SysInfoWorker ran, so we cannot have palm_user_id or sys_info.
  # Fail fast with :pre_sync_not_configured — sync_queue is skipped, post_sync runs for cleanup.
  defp run_pre_sync([], _client_sd), do: {:error, :pre_sync_not_configured}

  defp run_pre_sync(mfas, client_sd) do
    start_queue(mfas, client_sd)

    mfas
    |> Enum.reduce_while(%{palm_user_id: nil, sys_info: nil}, fn {mod, fun, args}, acc ->
      case apply(mod, fun, args) do
        :ok -> {:cont, acc}
        {:ok, value} -> {:cont, accumulate_pre_sync_result(acc, value)}
        {:error, reason} -> halt_pre_sync(mod, fun, reason)
      end
    end)
    |> validate_pre_sync_result()
  end

  defp accumulate_pre_sync_result(acc, %PalmSync4Mac.Comms.Pidlp.PilotSysInfo{} = sys_info) do
    %{acc | sys_info: sys_info}
  end

  defp accumulate_pre_sync_result(acc, value) when is_binary(value) do
    %{acc | palm_user_id: value}
  end

  defp accumulate_pre_sync_result(acc, _value), do: acc

  defp halt_pre_sync(mod, fun, reason) do
    Logger.error("Pre-sync #{mod}.#{fun} failed: #{inspect(reason)}")
    {:halt, {:error, reason}}
  end

  defp validate_pre_sync_result({:error, reason}), do: {:error, reason}
  defp validate_pre_sync_result(%{palm_user_id: nil}), do: {:error, :palm_user_id_missing}
  defp validate_pre_sync_result(%{sys_info: nil}), do: {:error, :sys_info_missing}

  defp validate_pre_sync_result(%{palm_user_id: palm_user_id, sys_info: sys_info}) do
    {:ok, %{palm_user_id: palm_user_id, sys_info: sys_info}}
  end

  @doc """
  Appends palm_user_id and sys_info as the last two arguments to each MFA in the sync queue.

  palm_user_id is always arg N-1, sys_info is always arg N (the last arg).
  Post-sync queue MFAs are NOT affected — no injection into post_sync.
  """
  def inject_sync_context(mfas, palm_user_id, sys_info) do
    Enum.map(mfas, fn {mod, fun, args} ->
      {mod, fun, args ++ [palm_user_id, sys_info]}
    end)
  end

  defp terminate_children do
    worker_list = SyncWorkers.which_children()

    Enum.each(worker_list, fn {_id, pid, _type, name} ->
      Logger.info("Terminating worker #{Enum.at(name, 0)}, with pid #{inspect(pid)}")
      _any = SyncWorkers.terminate_child(pid)
    end)

    :ok
  end
end
