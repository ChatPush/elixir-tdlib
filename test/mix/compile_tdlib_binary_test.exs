defmodule Mix.Tasks.Compile.TdlibBinaryTest do
  # Mix.shell/1 is global state, so the download tests can't run concurrently
  # with the rest of the suite.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Compile.TdlibBinary

  @url "https://github.com/ChatPush/elixir-tdlib/releases/download/tag/tdlib_json_cli-linux-x86_64"

  setup do
    previous_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(previous_shell) end)
    :ok
  end

  test "maps supported platforms to release assets" do
    assert TdlibBinary.platform({:unix, :darwin}, ~c"aarch64-apple-darwin23.4.0") == "macos-arm64"
    assert TdlibBinary.platform({:unix, :darwin}, ~c"x86_64-apple-darwin21.6.0") == "macos-x86_64"
    assert TdlibBinary.platform({:unix, :linux}, ~c"x86_64-pc-linux-gnu") == "linux-x86_64"
  end

  test "returns nil for platforms without a prebuilt binary" do
    assert TdlibBinary.platform({:unix, :linux}, ~c"aarch64-unknown-linux-gnu") == nil
    assert TdlibBinary.platform({:unix, :linux}, ~c"x86_64-pc-linux-musl") == nil
    assert TdlibBinary.platform({:win32, :nt}, ~c"win32") == nil
  end

  test "manifest has a checksum for every supported platform" do
    {manifest, _} = Code.eval_file("tdlib_binary.exs")

    assert Map.keys(manifest.sha256) == ["linux-x86_64", "macos-arm64", "macos-x86_64"]
    assert Enum.all?(Map.values(manifest.sha256), &(&1 =~ ~r/^[0-9a-f]{64}$/))
  end

  describe "fetch_binary/3" do
    test "downloads once and does not wait when the first attempt succeeds" do
      {fetch, urls} = scripted_fetch([{:ok, "the binary"}])

      assert TdlibBinary.fetch_binary(@url, sha("the binary"), fetch: fetch, sleep: sleep()) ==
               {:ok, "the binary"}

      assert urls.() == [@url]
      assert sleeps() == []
      assert logged() == [{:info, "Downloading #{@url}, attempt 1 of 3"}]
    end

    test "retries after 10 and 30 seconds" do
      {fetch, urls} =
        scripted_fetch([{:error, ":timeout"}, {:error, "HTTP 503"}, {:ok, "the binary"}])

      assert TdlibBinary.fetch_binary(@url, sha("the binary"), fetch: fetch, sleep: sleep()) ==
               {:ok, "the binary"}

      assert urls.() == [@url, @url, @url]
      assert sleeps() == [10_000, 30_000]

      assert logged() == [
               {:info, "Downloading #{@url}, attempt 1 of 3"},
               {:info, "Attempt 1 of 3 failed: :timeout"},
               {:info, "Retrying in 10 seconds"},
               {:info, "Downloading #{@url}, attempt 2 of 3"},
               {:info, "Attempt 2 of 3 failed: HTTP 503"},
               {:info, "Retrying in 30 seconds"},
               {:info, "Downloading #{@url}, attempt 3 of 3"}
             ]
    end

    test "retries a checksum mismatch" do
      {fetch, urls} = scripted_fetch([{:ok, "corrupt"}, {:ok, "the binary"}])

      assert TdlibBinary.fetch_binary(@url, sha("the binary"), fetch: fetch, sleep: sleep()) ==
               {:ok, "the binary"}

      assert urls.() == [@url, @url]
      assert sleeps() == [10_000]

      assert {:info,
              "Attempt 1 of 3 failed: checksum mismatch, expected #{sha("the binary")}, got #{sha("corrupt")}"} in logged()
    end
  end

  describe "ensure_binary/4" do
    setup do
      build_path =
        Path.join(System.tmp_dir!(), "tdlib_binary_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(build_path, ".mix"))
      File.mkdir_p!(Path.join(build_path, "ebin"))
      File.write!(Path.join(build_path, ".mix/compile.elixir_scm"), "scm")
      File.write!(Path.join(build_path, ".mix/compile.elixir"), "elixir")
      File.write!(Path.join(build_path, "ebin/tdlib.app"), "app")

      on_exit(fn -> File.rm_rf!(build_path) end)
      {:ok, build_path: build_path}
    end

    test "downloads the executable binary and keeps the manifests", %{build_path: build_path} do
      {fetch, urls} = scripted_fetch([{:ok, "the binary"}])

      assert ensure(build_path, fetch: fetch) == {:ok, []}

      assert urls.() == [@url]
      assert File.read!(binary_path(build_path)) == "the binary"
      assert mode(binary_path(build_path)) == 0o755
      refute File.exists?(binary_path(build_path) <> ".tmp")

      assert manifests(build_path) == %{
               ".mix/compile.elixir_scm" => true,
               ".mix/compile.elixir" => true,
               "ebin/tdlib.app" => true
             }

      refute Enum.any?(logged(), &match?({:error, _}, &1))
    end

    test "does not download when the binary is already in place", %{build_path: build_path} do
      File.mkdir_p!(Path.join(build_path, "priv"))
      File.write!(binary_path(build_path), "the binary")
      File.chmod!(binary_path(build_path), 0o644)
      {fetch, urls} = scripted_fetch([{:error, "must not be called"}])

      assert ensure(build_path, fetch: fetch) == {:noop, []}

      assert urls.() == []
      assert mode(binary_path(build_path)) == 0o755

      assert manifests(build_path) == %{
               ".mix/compile.elixir_scm" => true,
               ".mix/compile.elixir" => true,
               "ebin/tdlib.app" => true
             }

      assert logged() == []
    end

    test "removes the manifests that make Mix consider the dependency built when every attempt fails",
         %{build_path: build_path} do
      {fetch, urls} =
        scripted_fetch([{:error, ":timeout"}, {:error, ":timeout"}, {:error, ":timeout"}])

      assert_raise Mix.Error, ~r/after 3 attempts/, fn -> ensure(build_path, fetch: fetch) end

      assert urls.() == [@url, @url, @url]
      refute File.exists?(binary_path(build_path))
      # compile.elixir manifest and beams stay, only the two files below are removed
      assert manifests(build_path) == %{
               ".mix/compile.elixir_scm" => false,
               ".mix/compile.elixir" => true,
               "ebin/tdlib.app" => false
             }

      assert {:error,
              "Removing .mix/compile.elixir_scm and ebin/tdlib.app " <>
                "so the next build recompiles tdlib and downloads tdlib_json_cli again"} in logged()
    end

    test "removes the manifests when the binary cannot be written", %{build_path: build_path} do
      # A file where the priv directory should be makes File.mkdir_p!/1 fail
      File.write!(Path.join(build_path, "priv"), "not a directory")
      {fetch, _urls} = scripted_fetch([{:ok, "the binary"}])

      assert_raise File.Error, ~r/could not make directory/, fn ->
        ensure(build_path, fetch: fetch)
      end

      assert manifests(build_path) == %{
               ".mix/compile.elixir_scm" => false,
               ".mix/compile.elixir" => true,
               "ebin/tdlib.app" => false
             }
    end
  end

  defp ensure(build_path, opts) do
    opts = [build_path: build_path, sleep: sleep()] ++ opts
    TdlibBinary.ensure_binary("tag", "linux-x86_64", sha("the binary"), opts)
  end

  defp sha(binary), do: :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)

  defp binary_path(build_path), do: Path.join(build_path, "priv/tdlib_json_cli")

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  defp manifests(build_path) do
    Map.new([".mix/compile.elixir_scm", ".mix/compile.elixir", "ebin/tdlib.app"], fn file ->
      {file, File.exists?(Path.join(build_path, file))}
    end)
  end

  # Returns a fetch function replying with the given responses in order and a
  # function listing the URLs it was called with.
  defp scripted_fetch(responses) do
    {:ok, agent} = Agent.start_link(fn -> {responses, []} end)

    fetch = fn url ->
      Agent.get_and_update(agent, fn
        {[response | rest], urls} -> {response, {rest, [url | urls]}}
        {[], urls} -> {{:error, "no more scripted responses"}, {[], [url | urls]}}
      end)
    end

    urls = fn -> agent |> Agent.get(fn {_, urls} -> urls end) |> Enum.reverse() end
    {fetch, urls}
  end

  # Replaces Process.sleep/1, recording the delays in the test mailbox
  defp sleep, do: fn ms -> send(self(), {:sleep, ms}) end

  defp sleeps(acc \\ []) do
    receive do
      {:sleep, ms} -> sleeps([ms | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Lines logged through Mix.Shell.Process, colors stripped, in order
  defp logged(acc \\ []) do
    receive do
      {:mix_shell, kind, [message]} ->
        text = message |> List.wrap() |> Enum.reject(&is_atom/1) |> IO.iodata_to_binary()
        logged([{kind, text} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
