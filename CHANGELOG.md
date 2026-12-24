# Changelog for elixir-tdlib

## v0.2.2 (2026-12-18)

* tdlib_json_cli forces close when stdin hangs up or it receives SIGTERM, SIGHUP or SIGINT, even if the input thread is stuck inside td_json_client_send. The process still exits within 30 seconds
* Wait for the CLI process to exit before completing shutdown, even with a full port queue. `TDLib.transmit/2` returns `{:error, :busy}` when the queue cannot accept a command
* Log the CLI exit status, elapsed time and stderr when a session closes TDLib

## v0.2.1 (2026-12-14)

* Retry the download of the prebuilt tdlib_json_cli up to 3 times. Each attempt is given up after 45 seconds, with pauses of 10 and 30 seconds, so a stuck download fails within 3 minutes
* When the download still fails, remove the build manifests of the dependency (`.mix/compile.elixir_scm`, `ebin/tdlib.app`) before raising, so the next build recompiles it and downloads the binary again instead of silently shipping a release without `priv/tdlib_json_cli`

## v0.2.0 (2026-10-29)

* Update TDLib to 1.8.67 ([tdlib/td@bc9c263](https://github.com/tdlib/td/commit/bc9c263e2bfee06aaab41e82db51a103376030bc), [cli@bf72474](https://github.com/ChatPush/elixir-tdlib/tree/bf72474c73d10dd295f00a3c2771a4431018d1cd/cli))
* tdlib_json_cli closes TDLib before exiting, so restarts no longer corrupt `td.binlog`
* Wait up to 35 seconds for tdlib_json_cli to close TDLib when a session stops
* Prebuilt binary for Intel macOS (`macos-x86_64`)
* No prebuilt binary for musl-based Linux (Alpine), the Linux one needs glibc 2.35+
* tdlib_json_cli sources moved from ChatPush/tdlib-json-cli to `cli/`

## v0.1.0 (2026-10-28)

* Update TDLib to 1.8.67 ([tdlib/td@bc9c263](https://github.com/tdlib/td/commit/bc9c263e2bfee06aaab41e82db51a103376030bc), [tdlib-json-cli@37238cc](https://github.com/ChatPush/tdlib-json-cli/commit/37238cc696771fd91808ff5afbaeed471facfcd5))
* Download the prebuilt tdlib_json_cli binary at compile time instead of building it
* Generate `TDLib.Object` and `TDLib.Method` directly from `td_api.tl`, one module per file
* Require Elixir 1.15+

## v0.0.3 (2019-09-13)

* Update tdlib-json-cli from v1.1.1 to v1.1.2
* Add @extra key support for all TDLib.Objects and TDLib.Methods
* tdlib-json-cli's sources are now fetched as a mix dependency (previously shipped as tarball)

## v0.0.2 (2018-03-13)

* Update tdlib from v1.0.0 to v1.1.1

## v0.0.1 (2018-01-21)

* Initial release
