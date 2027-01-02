defmodule AlterneraPluginWasmFramework.MixProject do
  use Mix.Project

  @version "0.9.10"
  @source_url "https://github.com/10e-ab/alternera-wasm"

  def project do
    [
      app: :alternera_plugin_wasm_framework,
      version: @version,
      description:
        "The WebAssembly framework of Alternera's language steps: the runtime (a Wasmtime host program over a port, or wasmex), the step, the editor, module uploads, and the guest interface.",
      package: package(),
      docs: docs(),
      source_url: @source_url,
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps()
    ]
  end

  # The application holds the node's limit on guests running at once
  # (`PluginWasmFramework.Slots`); each language plugin compiles its own module
  # when its package starts (`PluginWasmFramework.Modules.load/2`).
  def application do
    [
      mod: {Alternera.PluginWasmFramework.Application, []},
      # Its installation settings' schema (Alternera.Plugin.Installation):
      # the package holds no plugin to declare it on.
      env: [installation_schema: Alternera.PluginWasmFramework.Installation],
      extra_applications: [:logger, :crypto]
    ]
  end

  # The test guest's step (`test/support/`) is a plugin of the package's
  # own tests only.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      sdk(:alternera_plugin_sdk, "~> 0.10.8"),
      sdk(:alternera_plugin_editor, "~> 0.10.0"),
      # The WebAssembly runtime binding (`PluginWasmFramework.Runtime.Wasmex`),
      # a precompiled NIF. Pinned: 0.16 and later are not taken without
      # asking (0.18.0 pins a runtime release candidate).
      {:wasmex, "0.18.1"},
      {:jason, "~> 1.2"},
      {:telemetry, "~> 1.0"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url, "Alternera" => "https://github.com/10e-ab/alternera"},
      files:
        ~w(lib priv/THIRD_PARTY_NOTICES.txt priv/native/checksums.term native/alternera_wasm_host/Cargo.toml native/alternera_wasm_host/Cargo.lock native/alternera_wasm_host/rust-toolchain.toml native/alternera_wasm_host/src c_src guest/rust/alternera-guest/Cargo.toml guest/rust/alternera-guest/README.md guest/rust/alternera-guest/src docs mix.exs README.md LICENSE NOTICE)
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md"],
      source_ref: "v#{@version}",
      source_url_pattern:
        "#{@source_url}/blob/v#{@version}/alternera_plugin_wasm_framework/%{path}#L%{line}"
    ]
  end

  # The SDK's packages from Hex (their source is github.com/10e-ab/alternera-sdk),
  # or from a checkout of that repository when ALTERNERA_SDK_PATH names one,
  # while a contract and this code change together. Overridden only from a
  # checkout, where the SDK's packages name each other by path (a Hex package
  # cannot override).
  defp sdk(app, requirement) do
    case System.get_env("ALTERNERA_SDK_PATH") do
      unset when unset in [nil, ""] ->
        {app, requirement}

      checkout ->
        # Absolute only: Mix evaluates a package's mix.exs from that package's
        # directory, where a relative path names somewhere else.
        if Path.type(checkout) != :absolute,
          do: Mix.raise("ALTERNERA_SDK_PATH must be an absolute path, got: #{checkout}")

        {app, path: Path.join(checkout, Atom.to_string(app)), override: true}
    end
  end
end
