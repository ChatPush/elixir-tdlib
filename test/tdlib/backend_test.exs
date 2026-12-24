defmodule TDLib.BackendTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias TDLib.{Backend, Session, StateHolder}

  setup do
    Process.flag(:trap_exit, true)

    session = :"backend_test_#{System.unique_integer([:positive])}"
    binary = fake_cli_path()

    previous_binary = Application.get_env(:tdlib, :backend_binary)
    previous_app = Application.get_env(:tdlib, :app_name)

    Application.put_env(:tdlib, :backend_binary, binary)
    Application.put_env(:tdlib, :app_name, nil)

    {:ok, state_holder_pid} =
      StateHolder.start_link(session, %{
        config: TDLib.default_config(),
        client_pid: self(),
        encryption_key: ""
      })

    on_exit(fn ->
      restore_env(:backend_binary, previous_binary)
      restore_env(:app_name, previous_app)

      if Process.alive?(state_holder_pid), do: Agent.stop(state_holder_pid)
      File.rm_rf!(Path.dirname(binary))
    end)

    {:ok, session: session}
  end

  test "stops on CLI exit, notifies client with status and stderr meta", %{session: session} do
    write_fake_cli("""
    #!/bin/sh
    echo "[JsonBuilder.cpp:103] Check failed" >&2
    echo '{"@type":"ok"}'
    exit 134
    """)

    log =
      capture_log(fn ->
        {:ok, backend_pid} = Backend.start_link(session)
        ref = Process.monitor(backend_pid)

        assert_receive {:tdlib_port_exit, ^session, 134, meta}, 2_000
        assert meta.signal == 6
        assert :json_builder in meta.hints
        assert meta.stderr =~ "JsonBuilder"

        assert_receive {:DOWN, ^ref, :process, ^backend_pid, {:port_exit, 134, _}}, 2_000
        refute Process.alive?(backend_pid)
      end)

    assert log =~ "TDLib port exited with status 134"
    assert log =~ "SIGABRT"
  end

  test "logs a clean close with elapsed time", %{session: session} do
    write_fake_cli("""
    #!/bin/sh
    while IFS= read -r line; do
      if [ "$line" = "exit" ]; then
        exit 0
      fi
    done
    """)

    log =
      capture_log(fn ->
        {:ok, backend_pid} = Backend.start_link(session)
        ref = Process.monitor(backend_pid)
        assert :ok = GenServer.stop(backend_pid)
        assert_receive {:DOWN, ^ref, :process, ^backend_pid, :normal}, 2_000
      end)

    assert log =~ "TDLib closed, exit_status=0, elapsed_ms="
  end

  test "logs a CLI note from stderr on a clean close", %{session: session} do
    write_fake_cli("""
    #!/bin/sh
    while IFS= read -r line; do
      if [ "$line" = "exit" ]; then
        echo "tdlib_json_cli: stdin hung up while the input thread was busy, forcing close" >&2
        exit 0
      fi
    done
    """)

    log =
      capture_log(fn ->
        {:ok, backend_pid} = Backend.start_link(session)
        ref = Process.monitor(backend_pid)
        assert :ok = GenServer.stop(backend_pid)
        assert_receive {:DOWN, ^ref, :process, ^backend_pid, :normal}, 2_000
      end)

    assert log =~ "TDLib closed, exit_status=0"
    assert log =~ "stdin hung up while the input thread was busy, forcing close"
  end

  test "logs CLI stderr when close exits without authorizationStateClosed", %{session: session} do
    write_fake_cli("""
    #!/bin/sh
    while IFS= read -r line; do
      if [ "$line" = "exit" ]; then
        echo "tdlib_json_cli: no authorizationStateClosed recognized in 30 seconds" >&2
        exit 1
      fi
    done
    """)

    log =
      capture_log(fn ->
        {:ok, backend_pid} = Backend.start_link(session)
        ref = Process.monitor(backend_pid)
        assert :ok = GenServer.stop(backend_pid)
        assert_receive {:DOWN, ^ref, :process, ^backend_pid, :normal}, 2_000
      end)

    assert log =~ "TDLib port exited with status 1 while closing"
    assert log =~ "no authorizationStateClosed recognized in 30 seconds"
    assert log =~ "elapsed_ms="
  end

  test "does not leave a zombie backend when CLI exits immediately", %{session: session} do
    write_fake_cli("""
    #!/bin/sh
    exit 137
    """)

    capture_log(fn ->
      {:ok, backend_pid} = Backend.start_link(session)
      ref = Process.monitor(backend_pid)

      assert_receive {:tdlib_port_exit, ^session, 137, meta}, 2_000
      assert meta.signal == 9

      assert_receive {:DOWN, ^ref, :process, ^backend_pid, {:port_exit, 137, _}}, 2_000
      refute Process.alive?(backend_pid)
    end)
  end

  test "allows an older CLI to finish flushing past the watcher grace period", %{session: session} do
    closed_marker =
      Path.join(Path.dirname(Application.get_env(:tdlib, :backend_binary)), "closed")

    write_fake_cli("""
    #!/bin/sh
    while IFS= read -r line; do
      if [ "$line" = exit ]; then
        sleep 2
        touch '#{closed_marker}'
        exit 0
      fi
    done
    """)

    start_supervised!(%{id: :backend, start: {Backend, :start_link, [session]}, shutdown: 5_000})
    stop_supervised!(:backend)

    assert File.exists?(closed_marker)
  end

  test "retries pending commands in order and skips expired requests", %{session: session} do
    path = Application.fetch_env!(:tdlib, :backend_binary)

    write_fake_cli("""
    #!/bin/sh
    while [ ! -f '#{path}.ready' ]; do sleep 0.05; done
    exec awk '/^exit$/ {exit} !/^x/ {print}' > '#{path}.received'
    """)

    {:ok, backend} = Backend.start_link(session)
    fill_port(:sys.get_state(backend).port)

    first = request_transmit(backend, "first")
    request_transmit(backend, "expired", 20)
    last = request_transmit(backend, "last")
    assert :timeout = :gen_server.wait_response(first, 100)
    File.touch!("#{path}.ready")

    assert {:reply, {^backend, {:command, "first\n"}}} = :gen_server.wait_response(first, 2_000)
    assert {:reply, {^backend, {:command, "last\n"}}} = :gen_server.wait_response(last, 2_000)
    assert {^backend, {:command, "public\n"}} = TDLib.transmit(session, "public")
    GenServer.stop(backend)
    assert File.read!("#{path}.received") == "first\nlast\npublic\n"
  end

  defp fill_port(port) do
    data = String.duplicate("xxx\n", 16_384)
    assert Enum.any?(1..100, fn _ -> not Port.command(port, data, [:nosuspend]) end)
  end

  defp request_transmit(backend, message, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    :gen_server.send_request(backend, {:transmit, message, deadline})
  end

  for queue <- [:empty, :full] do
    test "waits for a stuck CLI to exit with queue #{queue}", %{session: session} do
      write_fake_cli("""
      #!/bin/sh
      trap 'sleep 0.2; exit 1' URG
      echo ready >&2
      while true; do sleep 0.1; done
      """)

      {:ok, backend} = Backend.start_link(session)
      %{port: port, stderr_path: path} = :sys.get_state(backend)
      {:os_pid, pid} = Port.info(port, :os_pid)
      pid = Integer.to_string(pid)

      try do
        assert Enum.any?(1..100, fn _ ->
                 Process.sleep(10)
                 File.read(path) == {:ok, "ready\n"}
               end)

        if unquote(queue) == :full do
          fill_port(port)
          request = request_transmit(backend, "test")
          assert :timeout = :gen_server.wait_response(request, 50)
        end

        log = capture_log(fn -> GenServer.stop(backend, :normal, 5_000) end)

        assert log =~ "TDLib port exited with status 1 while closing" or
                 log =~ "CLI exited without exit status"

        assert {_, 1} = System.cmd("/bin/kill", ["-0", pid], stderr_to_stdout: true)
      after
        if Port.info(port), do: System.cmd("/bin/kill", ["-KILL", pid], stderr_to_stdout: true)
      end
    end
  end

  describe "session teardown" do
    setup do
      Process.flag(:trap_exit, true)

      session = :"backend_session_test_#{System.unique_integer([:positive])}"
      binary = fake_cli_path()

      previous_binary = Application.get_env(:tdlib, :backend_binary)
      previous_app = Application.get_env(:tdlib, :app_name)

      Application.put_env(:tdlib, :backend_binary, binary)
      Application.put_env(:tdlib, :app_name, nil)

      write_fake_cli(
        binary,
        """
        #!/bin/sh
        echo "fatal binlog error" >&2
        exit 134
        """
      )

      on_exit(fn ->
        restore_env(:backend_binary, previous_binary)
        restore_env(:app_name, previous_app)
        File.rm_rf!(Path.dirname(binary))
      end)

      {:ok, session: session}
    end

    test "stops the whole session after port exit", %{session: session} do
      capture_log(fn ->
        {:ok, session_pid} =
          Session.start_link(%{
            name: session,
            params: %{
              config: TDLib.default_config(),
              client_pid: self(),
              encryption_key: ""
            }
          })

        ref = Process.monitor(session_pid)

        assert_receive {:tdlib_port_exit, ^session, 134, meta}, 2_000
        assert :binlog in meta.hints

        assert_receive {:DOWN, ^ref, :process, ^session_pid, {:port_exit, 134, _}}, 2_000
        refute Process.alive?(session_pid)
      end)
    end
  end

  defp write_fake_cli(script) do
    path = Application.get_env(:tdlib, :backend_binary)
    write_fake_cli(path, script)
  end

  defp write_fake_cli(path, script) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end

  defp fake_cli_path do
    dir = Path.join(System.tmp_dir!(), "tdlib_backend_test_#{System.unique_integer([:positive])}")
    Path.join(dir, "tdlib_json_cli")
  end

  defp restore_env(key, nil), do: Application.delete_env(:tdlib, key)
  defp restore_env(key, value), do: Application.put_env(:tdlib, key, value)
end
