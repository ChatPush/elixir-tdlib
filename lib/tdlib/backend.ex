defmodule TDLib.Backend do
  @moduledoc false

  alias TDLib.Session
  alias TDLib.StateHolder
  require Logger
  use GenServer

  @backend_verbosity_level Application.compile_env(:tdlib, :backend_verbosity_level, 2)

  @port_opts [:binary, :line, :exit_status]

  @stderr_lines_limit 50
  @transmit_timeout 5_000
  @retry_ms 10

  # How long terminate/2 waits for tdlib_json_cli to close TDLib and exit.
  # The CLI waits up to 30 seconds for authorizationStateClosed and up to 1 more
  # for its last lines (close_timeout and final_write_timeout in its main.cpp),
  # keep it above their sum. Port.close/1 doesn't stop a CLI that is still
  # closing: it keeps writing the databases after the session is gone.
  # Keep it below the shutdown of the backend child in TDLib.Session.
  @exit_grace_ms 1_500
  @close_timeout :timer.seconds(35)

  defstruct [:name, :port, :stderr_path, buffer: "", pending: :queue.new()]

  def start_link(name) do
    GenServer.start_link(__MODULE__, name, [])
  end

  def transmit(pid, msg) do
    deadline = System.monotonic_time(:millisecond) + @transmit_timeout
    GenServer.call(pid, {:transmit, msg, deadline}, @transmit_timeout)
  end

  def init(name) do
    # Without it the supervisor kills the backend on shutdown without calling
    # terminate/2, the port closes and the session is gone while the CLI is
    # still closing TDLib.
    Process.flag(:trap_exit, true)

    binary = TDLib.get_backend_binary()
    stderr_path = stderr_file_path(name)
    port = open_cli_port(binary, stderr_path)

    state = %__MODULE__{
      name: name,
      buffer: "",
      stderr_path: stderr_path,
      port: port
    }

    {:ok, state, {:continue, :init}}
  end

  def handle_continue(:init, %{name: name} = state) do
    StateHolder.update_state(name, %{backend_pid: self()})
    {:noreply, state}
  end

  ###

  # Keep callers waiting in order without suspending the port owner.
  # Only the head of the queue schedules a retry.
  def handle_call({:transmit, msg, deadline}, from, state) do
    command = {self(), {:command, msg <> "\n"}}
    pending = :queue.in({from, command, deadline}, state.pending)

    if :queue.is_empty(state.pending) do
      transmit_next(%{state | pending: pending})
    else
      {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info(:transmit_next, state), do: transmit_next(state)

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    meta = build_port_exit_meta(state, status)
    log_port_exit(state.name, status, meta)
    notify_client(state.name, status, meta)

    reason = {:port_exit, status, meta}

    stop_session_async(state.name, reason)

    cleanup_stderr_file(state.stderr_path)

    {:stop, reason, %{state | port: nil, stderr_path: nil}}
  end

  # The port is linked to the backend. A normal exit is reported by
  # {:exit_status, _} above, any other one stops the backend as before
  # trap_exit was set.
  def handle_info({:EXIT, port, :normal}, %{port: port} = state), do: {:noreply, state}

  def handle_info({:EXIT, port, reason}, %{port: port} = state) do
    {:stop, reason, %{state | port: nil}}
  end

  def handle_info({_from, {:data, data}}, state) do
    case data do
      {:eol, tail} ->
        # complete buffered line part if required
        {new_state, msg} =
          if state.buffer != "" do
            {struct(state, buffer: ""), state.buffer <> tail}
          else
            {state, tail}
          end

        # resolve handler's pid
        %{handler_pid: handler_pid} = StateHolder.get_state(state.name)

        if handler_pid != nil do
          # Forward msg to the client
          Kernel.send(handler_pid, {:tdlib, msg})
        else
          Logger.warning("#{state.name}: incoming message but no handler registered.")
        end

        {:noreply, new_state}

      {:noeol, part} ->
        # incomplete line, fill the buffer
        new_state = struct(state, buffer: state.buffer <> part)
        {:noreply, new_state}

      _ ->
        raise "unknown input structure"
        {:noreply, state}
    end
  end

  def terminate(_reason, %{port: nil} = state) do
    cleanup_stderr_file(state.stderr_path)
    :ok
  end

  def terminate(_reason, %{port: port} = state) do
    close_cli(state.name, port, state.stderr_path)
    cleanup_stderr_file(state.stderr_path)
    :ok
  end

  ###

  defp transmit_next(state) do
    {{:value, {from, command, deadline}}, rest} = :queue.out(state.pending)

    cond do
      # The caller times out independently. Never replay a stale request.
      remaining_ms(deadline) == 0 ->
        advance_queue(state, rest)

      :erlang.send(state.port, command, [:nosuspend]) == :nosuspend ->
        Process.send_after(self(), :transmit_next, @retry_ms)
        {:noreply, state}

      true ->
        GenServer.reply(from, command)
        advance_queue(state, rest)
    end
  end

  defp advance_queue(state, rest) do
    unless :queue.is_empty(rest), do: send(self(), :transmit_next)
    {:noreply, %{state | pending: rest}}
  end

  defp open_cli_port(binary, stderr_path) do
    verbosity = "#{@backend_verbosity_level}"

    cmd =
      "exec #{shell_quote(binary)} #{shell_quote(verbosity)} 2>#{shell_quote(stderr_path)}"

    Port.open({:spawn_executable, "/bin/sh"}, @port_opts ++ [args: ["-c", cmd]])
  end

  # "exit" makes tdlib_json_cli close TDLib, which flushes its databases, and
  # exit. Closing the port right away would leave the CLI running after the
  # session is gone, while its files are copied or opened by a new session.
  defp close_cli(name, port, stderr_path) do
    started_ms = System.monotonic_time(:millisecond)
    {:os_pid, pid} = Port.info(port, :os_pid) || {:os_pid, nil}
    grace = if send_exit(port), do: @exit_grace_ms, else: 0

    result =
      with :timeout <- wait_cli(port, pid, started_ms + grace),
           # A queued exit may never be read. Wake the watcher independently of stdin.
           # Older CLI builds ignore SIGURG. SIGTERM would interrupt a slow database flush.
           :ok <- signal_cli(name, pid, "URG"),
           :timeout <- wait_cli(port, pid, started_ms + @close_timeout) do
        Logger.warning("#{name}: TDLib close timed out, sending SIGKILL")
        signal_cli(name, pid, "KILL")
        # The supervisor enforces the outer 40s deadline.
        wait_cli(port, pid, :infinity)
      end

    case result do
      {:exit_status, status} ->
        log_close(name, status, elapsed_ms(started_ms), stderr_path)

      :gone ->
        Logger.warning(
          "#{name}: CLI exited without exit status, elapsed_ms=#{elapsed_ms(started_ms)}" <>
            close_stderr_suffix(stderr_path)
        )
    end
  end

  defp wait_cli(port, pid, deadline) do
    open = Port.info(port) != nil

    receive do
      {^port, {:exit_status, _} = result} -> result
      {:EXIT, ^port, _} -> wait_pid(pid, deadline)
    after
      if(open, do: remaining_ms(deadline), else: 0) ->
        if open, do: :timeout, else: wait_pid(pid, deadline)
    end
  end

  # Pending writes can break the pipe before BEAM reports the exit status.
  defp wait_pid(nil, _), do: :gone

  defp wait_pid(pid, deadline) do
    cond do
      not match?({_, 0}, kill(pid, "0")) ->
        :gone

      remaining_ms(deadline) == 0 ->
        :timeout

      true ->
        Process.sleep(100)
        wait_pid(pid, deadline)
    end
  end

  defp remaining_ms(:infinity), do: :infinity
  defp remaining_ms(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  defp send_exit(port) do
    Port.command(port, "exit\n", [:nosuspend])
  rescue
    # The CLI may have exited with its status already in the mailbox.
    ArgumentError -> false
  end

  defp signal_cli(_name, nil, _signal), do: :ok

  defp signal_cli(name, pid, signal) do
    case kill(pid, signal) do
      {_, 0} -> :ok
      {message, _} -> Logger.warning("#{name}: SIG#{signal} failed: #{message}")
    end
  end

  defp kill(pid, signal) do
    System.cmd("/bin/kill", ["-" <> signal, Integer.to_string(pid)], stderr_to_stdout: true)
  end

  defp elapsed_ms(started_ms), do: System.monotonic_time(:millisecond) - started_ms

  # Exit 0 is the CLI seeing authorizationStateClosed and calling _exit(0).
  # A non-zero status is the CLI giving up (exit 1 after 30s) or crashing.
  # The "no authorizationStateClosed" line is on the CLI stderr, not on stdout.
  defp log_close(name, 0, elapsed_ms, stderr_path) do
    Logger.info(
      "#{name}: TDLib closed, exit_status=0, elapsed_ms=#{elapsed_ms}" <>
        cli_note_suffix(stderr_path)
    )
  end

  defp log_close(name, status, elapsed_ms, stderr_path) do
    Logger.warning(
      "#{name}: TDLib port exited with status #{status} while closing, " <>
        "elapsed_ms=#{elapsed_ms}" <>
        close_signal_suffix(status) <> close_stderr_suffix(stderr_path)
    )
  end

  defp close_signal_suffix(status) do
    case status_to_signal(status) do
      nil -> ""
      signal -> ", signal=#{signal}#{signal_name(signal)}"
    end
  end

  defp close_stderr_suffix(stderr_path) do
    case read_stderr_tail(stderr_path) do
      "" -> ""
      stderr -> ", stderr=#{inspect(stderr)}"
    end
  end

  # TDLib's own stderr is noisy. Keep only the CLI's own lines.
  defp cli_note_suffix(stderr_path) do
    notes =
      stderr_path
      |> read_stderr_tail()
      |> String.split("\n", trim: true)
      |> Enum.filter(&String.contains?(&1, "tdlib_json_cli:"))

    case notes do
      [] -> ""
      lines -> ", cli=#{inspect(Enum.join(lines, " | "))}"
    end
  end

  defp shell_quote(value) do
    "'" <> String.replace(to_string(value), "'", "'\"'\"'") <> "'"
  end

  defp stderr_file_path(name) do
    safe_name =
      name
      |> to_string()
      |> String.replace(~r/[^A-Za-z0-9._-]/, "_")

    Path.join(
      System.tmp_dir!(),
      "tdlib_stderr_#{safe_name}_#{System.unique_integer([:positive])}"
    )
  end

  defp build_port_exit_meta(state, status) do
    stderr = read_stderr_tail(state.stderr_path)

    %{
      stderr: stderr,
      signal: status_to_signal(status),
      hints: stderr_hints(stderr)
    }
  end

  defp read_stderr_tail(nil), do: ""

  defp read_stderr_tail(path) do
    case File.read(path) do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.take(-@stderr_lines_limit)
        |> Enum.join("\n")

      {:error, _} ->
        ""
    end
  end

  defp cleanup_stderr_file(nil), do: :ok

  defp cleanup_stderr_file(path) do
    File.rm(path)
    :ok
  end

  # 134 → 6 (SIGABRT), 137 → 9 (SIGKILL).
  defp status_to_signal(status) when is_integer(status) and status > 128, do: status - 128
  defp status_to_signal(_), do: nil

  defp stderr_hints(stderr) do
    []
    |> maybe_hint(stderr, ~r/JsonBuilder/i, :json_builder)
    |> maybe_hint(stderr, ~r/binlog/i, :binlog)
    |> Enum.reverse()
  end

  defp maybe_hint(hints, stderr, regex, hint) do
    if Regex.match?(regex, stderr), do: [hint | hints], else: hints
  end

  defp log_port_exit(session, status, meta) do
    extras =
      [
        meta.signal && "signal=#{meta.signal}#{signal_name(meta.signal)}",
        meta.hints != [] && "hints=#{inspect(meta.hints)}",
        meta.stderr != "" && "stderr=#{inspect(meta.stderr)}"
      ]
      |> Enum.reject(&(&1 in [nil, false]))

    suffix = if extras == [], do: "", else: " (" <> Enum.join(extras, ", ") <> ")"

    Logger.error("#{session}: TDLib port exited with status #{status}#{suffix}")
  end

  defp signal_name(6), do: " SIGABRT"
  defp signal_name(9), do: " SIGKILL"
  defp signal_name(_), do: ""

  defp notify_client(session_name, status, meta) do
    client_pid = StateHolder.get_state(session_name).client_pid

    if is_pid(client_pid) and Process.alive?(client_pid) do
      send(client_pid, {:tdlib_port_exit, session_name, status, meta})
    end
  end

  defp stop_session_async(session_name, reason) do
    spawn(fn -> Session.close(session_name, reason) end)
  end
end
