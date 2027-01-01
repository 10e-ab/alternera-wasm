defmodule Alternera.PluginWasmFramework.Installation do
  @moduledoc """
  The framework's installation settings (`Alternera.Plugin.Installation`):
  the section `alternera_plugin_wasm_framework:` of the installation's
  settings file, which the proxy checks against this schema before it
  starts and puts into the application environment, where the modules
  that use each key read it. Every key is optional: an absent one keeps
  the default its module documents. The package names this module in its
  application environment (`:installation_schema`), since it holds no
  plugin of its own.
  """

  @behaviour Alternera.Plugin.Installation

  @max 2_147_483_647

  @impl true
  def installation_schema do
    [
      %{
        key: "runtime",
        type: :enum,
        required: false,
        values: [:port, :wasmex],
        description:
          "Where guests run: port (OS processes of the host program) or wasmex (in the node). " <>
            "Unset, the port runtime when its program starts, else wasmex (Runtime)."
      },
      %{
        key: "host_path",
        type: :string,
        required: false,
        description:
          "The host program, in place of the one the package carries (Runtime.Port.Binary)."
      },
      %{
        key: "cache_dir",
        type: :string,
        required: false,
        description:
          "Where the port runtime keeps compiled modules (default the system's temporary directory)."
      },
      int("port_min", {0, 4_096}, "Host processes kept warm (default the slot limit)."),
      int(
        "port_max",
        {1, 4_096},
        "The most host processes (default four times port_min; below port_min it is port_min)."
      ),
      int(
        "port_tenant_max",
        {1, 4_096},
        "The most host processes one tenant's calls hold (default three quarters of port_max)."
      ),
      int(
        "port_idle_ms",
        {1, @max},
        "Milliseconds before an idle process past port_min closes (default 60000)."
      ),
      int("port_max_calls", {1, @max}, "Calls before a process is replaced (default 100000)."),
      int(
        "port_max_rss_mib",
        {1, 1_048_576},
        "Resident MiB past which an idle process is replaced (default 512)."
      ),
      int("max_running_calls", {1, 65_536}, "Guest calls running at once on the node (Slots)."),
      int(
        "max_memory_mib",
        {1, 4_096},
        "The most memory a guest may grow to, at most 4096 for a 32-bit guest (MemoryLimit)."
      ),
      int("guest_free_mib", {0, 1_048_576}, "Free MiB a port process keeps for its guests."),
      int("keep_resident_bytes", {0, @max}, "Compiled module bytes a port process keeps loaded."),
      int(
        "kept_instances",
        {0, 64},
        "Instances a port process keeps between calls for its latest steps (default 4; 0 keeps none)."
      ),
      int("compile_concurrency", {1, 1_024}, "Uploaded modules compiled at once."),
      int("compile_timeout_ms", {1, @max}, "Milliseconds a module's compile may take."),
      int(
        "uploaded_cache_bytes",
        {1, 1_099_511_627_776},
        "Bytes of compiled uploaded modules kept per node (UploadedModules)."
      )
    ]
  end

  defp int(key, range, description),
    do: %{key: key, type: :integer, required: false, range: range, description: description}
end
