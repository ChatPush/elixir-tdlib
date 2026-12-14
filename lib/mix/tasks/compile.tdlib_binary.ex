defmodule Mix.Tasks.Compile.TdlibBinary do
  @shortdoc "Downloads the prebuilt tdlib_json_cli binary"

  @moduledoc """
  Downloads the prebuilt `tdlib_json_cli` binary listed in `tdlib_binary.exs`
  into `priv/tdlib_json_cli` of the build directory, so it ends up in releases.

  The binary is published by `.github/workflows/tdlib-update.yml` for
  `linux-x86_64` (glibc 2.35+), `macos-arm64` and `macos-x86_64`. On other
  platforms, including musl-based Linux (Alpine), or when
  `tdlib_binary.exs` has no checksum for the platform, the download is skipped
  and the binary has to be provided via the `:backend_binary` config.

  The download is attempted up to 3 times. Each attempt is given up after
  45 seconds, and the task waits 10 and 30 seconds between attempts, so a
  stuck download fails within 3 minutes. If the last attempt fails, the task
  removes the build manifests that Mix uses to consider the dependency
  compiled (`.mix/compile.elixir_scm` and `ebin/tdlib.app`) before raising:
  this compiler runs after `compile.elixir`
  and `compile.app`, which have already written them, and without the cleanup
  the next build would skip the dependency and ship a release without the binary.

  Set `TDLIB_SKIP_BINARY_DOWNLOAD=1` to skip the download (e.g. in tests that
  stub the backend).
  """

  use Mix.Task.Compiler

  # Loaded at runtime of the task via Mix.ensure_application!/1, so they don't
  # have to be started together with :tdlib.
  @compile {:no_warn_undefined, [:crypto, :httpc, :public_key]}

  @manifest "tdlib_binary.exs"
  @release_url "https://github.com/ChatPush/elixir-tdlib/releases/download"
  @attempts 3
  # Delays before the 2nd and 3rd attempts
  @retry_delays [10_000, 30_000]
  # A hung attempt is cut here. :httpc also uses this as connect_timeout.
  # 3 × 45s + 10s + 30s = 2m 55s, under the 3 minute failure budget.
  @attempt_timeout :timer.seconds(45)

  @impl true
  def run(_args) do
    cond do
      System.get_env("TDLIB_SKIP_BINARY_DOWNLOAD") in ["1", "true"] ->
        {:noop, []}

      platform = platform(:os.type(), :erlang.system_info(:system_architecture)) ->
        manifest = read_manifest()

        case manifest.sha256[platform] do
          nil -> warn_no_binary()
          sha256 -> ensure_binary(manifest.release_tag, platform, sha256)
        end

      true ->
        warn_no_binary()
    end
  end

  defp warn_no_binary do
    Mix.shell().info([
      :yellow,
      "warning: no prebuilt tdlib_json_cli for #{:erlang.system_info(:system_architecture)}, " <>
        "set the :backend_binary config of :tdlib",
      :reset
    ])

    {:noop, []}
  end

  @doc false
  def binary_path(build_path \\ Mix.Project.app_path()),
    do: Path.join(build_path, "priv/tdlib_json_cli")

  @doc false
  def platform({:unix, :darwin}, ~c"aarch64-" ++ _), do: "macos-arm64"
  def platform({:unix, :darwin}, ~c"x86_64-" ++ _), do: "macos-x86_64"
  # Built on Ubuntu 22.04 against glibc, it doesn't run on musl (Alpine).
  def platform({:unix, :linux}, ~c"x86_64-" ++ _ = arch) do
    if List.to_string(arch) =~ "-linux-gnu", do: "linux-x86_64"
  end

  def platform(_os, _arch), do: nil

  defp read_manifest do
    Mix.Project.project_file()
    |> Path.dirname()
    |> Path.join(@manifest)
    |> Code.eval_file()
    |> elem(0)
  end

  @doc false
  # Makes sure the binary with the given checksum is in `priv/tdlib_json_cli`
  # of the build path, downloading it if needed.
  #
  # On any failure removes the manifests that make Mix consider the dependency
  # compiled (see `invalidate_build/1`) and re-raises, so the next build
  # recompiles the dependency and runs this task again instead of shipping
  # without the binary.
  #
  # Options, used by tests:
  #
  #   * `:build_path` - where the binary is written and the manifests are
  #     removed from, defaults to `Mix.Project.app_path/0`
  #   * `:fetch` - 1-arity function returning `{:ok, binary}` or
  #     `{:error, reason}`, defaults to `download/1`
  #   * `:sleep` - 1-arity function called with the retry delay in
  #     milliseconds, defaults to `Process.sleep/1`
  def ensure_binary(release_tag, platform, sha256, opts \\ []) do
    build_path = Keyword.get(opts, :build_path, Mix.Project.app_path())

    try do
      put_binary(build_path, release_tag, platform, sha256, opts)
    rescue
      error ->
        invalidate_build(build_path)
        reraise error, __STACKTRACE__
    end
  end

  defp put_binary(build_path, release_tag, platform, sha256, opts) do
    path = binary_path(build_path)

    if File.exists?(path) and file_sha256(path) == sha256 do
      # The file may have been copied without the executable bit
      File.chmod!(path, 0o755)
      {:noop, []}
    else
      url = "#{@release_url}/#{release_tag}/tdlib_json_cli-#{platform}"
      {:ok, binary} = fetch_binary(url, sha256, opts)

      # Write to a temporary file first, so an interrupted build never leaves
      # a truncated binary behind.
      tmp_path = path <> ".tmp"
      File.mkdir_p!(Path.dirname(path))
      File.write!(tmp_path, binary)
      File.chmod!(tmp_path, 0o755)
      File.rename!(tmp_path, path)

      {:ok, []}
    end
  end

  @doc false
  # Downloads the URL and checks its checksum, retrying with delays from
  # `@retry_delays`. Raises `Mix.Error` when all attempts fail.
  def fetch_binary(url, sha256, opts \\ []) do
    fetch = Keyword.get(opts, :fetch, &download/1)
    sleep = Keyword.get(opts, :sleep, &Process.sleep/1)
    fetch_attempt(url, sha256, fetch, sleep, 1, [])
  end

  defp fetch_attempt(url, sha256, fetch, sleep, attempt, errors) do
    Mix.shell().info("Downloading #{url}, attempt #{attempt} of #{@attempts}")

    case verify(fetch.(url), sha256) do
      {:ok, binary} ->
        {:ok, binary}

      {:error, reason} ->
        Mix.shell().info([:yellow, "Attempt #{attempt} of #{@attempts} failed: #{reason}", :reset])

        if attempt == @attempts do
          details = [reason | errors] |> Enum.reverse() |> Enum.map_join("\n", &("  * " <> &1))
          Mix.raise("Failed to download #{url} after #{@attempts} attempts:\n#{details}")
        else
          delay = Enum.at(@retry_delays, attempt - 1)
          Mix.shell().info("Retrying in #{div(delay, 1000)} seconds")
          sleep.(delay)
          fetch_attempt(url, sha256, fetch, sleep, attempt + 1, [reason | errors])
        end
    end
  end

  defp verify({:ok, binary}, sha256) do
    if sha256(binary) == sha256 do
      {:ok, binary}
    else
      {:error, "checksum mismatch, expected #{sha256}, got #{sha256(binary)}"}
    end
  end

  defp verify({:error, reason}, _sha256), do: {:error, to_string(reason)}

  @doc false
  # Removes the files Mix.Dep.Loader reads to consider the dependency built:
  # `.mix/compile.elixir_scm` (`validate_manifest/1`) and `ebin/<app>.app`
  # (`validate_app/1`). After that the dependency is reported as not compiled
  # and the next build recompiles it.
  def invalidate_build(build_path \\ Mix.Project.app_path()) do
    app = Mix.Project.config()[:app]

    files = [
      Path.join([build_path, ".mix", "compile.elixir_scm"]),
      Path.join([build_path, "ebin", "#{app}.app"])
    ]

    Mix.shell().error([
      :red,
      "Removing #{Enum.map_join(files, " and ", &Path.relative_to(&1, build_path))} " <>
        "so the next build recompiles #{app} and downloads tdlib_json_cli again",
      :reset
    ])

    Enum.each(files, fn file ->
      case File.rm(file) do
        :ok ->
          :ok

        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          Mix.shell().error(
            "Could not remove #{file} (#{:file.format_error(reason)}), " <>
              "run `mix deps.compile #{app} --force`"
          )
      end
    end)

    :ok
  end

  defp download(url) do
    Enum.each([:crypto, :public_key, :ssl, :inets], &Mix.ensure_application!/1)
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    ssl_opts = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    request = {String.to_charlist(url), []}
    http_opts = [ssl: ssl_opts, autoredirect: true, timeout: @attempt_timeout]

    case :httpc.request(:get, request, http_opts, body_format: :binary) do
      {:ok, {{_, 200, _}, _headers, body}} ->
        {:ok, body}

      {:ok, {{_, status, _}, _headers, _body}} ->
        {:error, "HTTP #{status}"}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp file_sha256(path) do
    Mix.ensure_application!(:crypto)

    path
    |> File.stream!(2_097_152)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp sha256(binary), do: :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
end
