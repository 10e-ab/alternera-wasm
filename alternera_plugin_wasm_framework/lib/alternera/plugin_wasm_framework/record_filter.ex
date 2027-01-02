defmodule Alternera.PluginWasmFramework.RecordFilter do
  @moduledoc """
  A Stream script's body filter (`Alternera.Plugin.BodyFilter`): the body's
  array through the script's `each` as it arrives, never held whole.

  For each piece of the body it makes one ordinary call of the guest's
  `alternera_records` (`c_src/alternera_records.h`), a **batch**: the text
  not read yet goes in, the output of the whole elements in it comes back
  with how much of it was read, and the rest, an element cut in two, waits
  here for the next piece. Nothing is held in the guest between two
  batches: no instance, no slot, no process, however slowly a body comes.

  Each batch runs the script's setup again, its top level and its `head`,
  from the **setup log** of the first one, so it ends in the same state.
  What `each` changes outside itself is gone with its batch; a batch
  follows how the body arrived, so a script must not count on it. `tail`
  gets the counts.

  The array's place is the script's `stream` line
  (`PluginWasmFramework.StreamScript`). `JsonPathSeek` finds it; the keys
  before it are held until then and those after it to the end of the body,
  each up to #{div(16 * 1024 * 1024, 1_048_576)} MiB. A body without the array
  goes on as it came and the step is skipped.

  ## What bounds a batch

    * A piece goes in by at most 64 KiB, so a batch needs the same memory
      whatever sizes the body arrives in.
    * A piece with nothing in it that could end an element waits for one
      that has, and after several batches in vain for a few bytes more
      each time, so a body in tiny pieces is not a call for each.
    * An element larger than that is cut in every batch until it is whole,
      and each would read it from its start again. So a batch that read
      nothing of more than 64 KiB is followed by one only when the text has
      doubled. An element is at most 16 MiB.
    * The env, the keys before the array and the setup log go along with
      every batch. Together they are at most #{div(1_048_576, 1024)} KiB, and
      past 64 KiB a batch waits until its text is as long as they are, so
      they are never most of the work.
    * A batch has the step's time, the whole stream the tenant's read
      timeout, and each claims what it brings against the held-bytes budget
      while it runs (`Language.batch/6`).

  A failure after the first bytes went out cannot be taken back: the body
  is cut off where it is and the step fails. Nothing is tried again, since
  `each` may have written to a store.
  """

  @behaviour Alternera.Plugin.BodyFilter

  alias Alternera.Plugin.JsonOmit
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.JsonPathSeek
  alias Alternera.Plugin.Provisional.Reads
  alias Alternera.PluginWasmFramework.Frame
  alias Alternera.PluginWasmFramework.Language
  alias Alternera.PluginWasmFramework.MemoryLimit

  @piece_bytes 65_536
  @max_element_bytes 16 * 1024 * 1024
  @max_setup_bytes 1_048_576
  @ws ~c" \t\n\r"

  # What goes along with every batch may hold what a secret store gave, and
  # the text is the client's: a crash report shows neither.
  @derive {Inspect, only: [:mode, :records, :dropped]}
  defstruct [
    :lang,
    :opts,
    :context,
    :env,
    :deadline,
    :seek,
    mode: :seek,
    # The bytes before the array, until it begins; then the keys among them
    # as JSON, for `head` and `tail`.
    held: [],
    held_bytes: 0,
    head: "",
    # The array's text not read yet, and how much of it the next batch
    # waits for.
    text: [],
    text_bytes: 0,
    wait: 0,
    # Whether a byte that may end an element came since the last batch.
    ends?: false,
    # How many batches in a row read nothing.
    misses: 0,
    tail: [],
    tail_bytes: 0,
    log: nil,
    carried: %{},
    records: 0,
    dropped: 0,
    keys_left_out?: false,
    skipped: nil,
    memory: {0, 1}
  ]

  @type t :: %__MODULE__{}

  @doc "The most the env, the keys before the array and the setup log come to, in bytes."
  @spec max_setup_bytes() :: pos_integer()
  def max_setup_bytes, do: @max_setup_bytes

  @doc """
  The filter's state for a prepared Stream step: `env` the script's
  environment as JSON (`Language.call/4`), `context` the step's, whose
  time left is each batch's.
  """
  @spec new(Language.t(), map(), map(), binary()) ::
          {:ok, t()} | {:error, atom(), String.t()}
  def new(lang, opts, context, env) do
    path = opts.stream.path

    state = %__MODULE__{
      lang: lang,
      opts: opts,
      context: context,
      env: env,
      deadline: now() + Reads.read_timeout_ms(Map.get(context, :tenant_id)),
      mode: if(path == [], do: :start, else: :seek),
      seek: if(path != [], do: JsonPathSeek.new(path))
    }

    with {:ok, state} <- setup_fits(state), do: {:ok, state}
  end

  @impl true
  def chunk(bytes, %{mode: :pass} = state), do: {:ok, bytes, state}

  def chunk(<<piece::binary-size(@piece_bytes), rest::binary>>, state) when rest != <<>> do
    with {:ok, out, state} <- piece(piece, state),
         {:ok, more, state} <- chunk(rest, state),
         do: {:ok, [out, more], state}
  end

  def chunk(bytes, state), do: piece(bytes, state)

  # The body itself is the array: its `[` is the first byte that is not
  # whitespace, or there is none.
  defp piece(bytes, %{mode: :start} = state) do
    case skip_ws(bytes) do
      <<>> ->
        case hold(state, bytes) do
          {:ok, state} -> {:ok, [], state}
          :too_large -> malformed(:element_too_large)
        end

      <<?[, rest::binary>> ->
        array(rest, "[", %{state | mode: :array, held: []})

      _other ->
        pass(state, bytes, :each_not_an_array)
    end
  end

  defp piece(bytes, %{mode: :seek} = state) do
    case JsonPathSeek.feed(state.seek, bytes) do
      {:more, seek} ->
        case hold(state, bytes) do
          {:ok, state} -> {:ok, [], %{state | seek: seek}}
          :too_large -> pass(state, bytes, :records_not_found)
        end

      {:found, at} ->
        <<before::binary-size(^at), ?[, rest::binary>> = bytes

        case hold(state, before) do
          {:ok, state} ->
            with {:ok, head, state} <- open(state),
                 do: array(rest, [head, "["], %{state | mode: :array})

          :too_large ->
            pass(state, bytes, :records_not_found)
        end

      :absent ->
        pass(state, bytes, :records_not_found)
    end
  end

  defp piece(bytes, %{mode: :array} = state), do: array(bytes, [], state)

  defp piece(bytes, %{mode: :after} = state), do: after_array(bytes, state)

  # What was held goes out as it came, and so does the rest of the body.
  defp pass(state, bytes, reason),
    do: {:ok, [state.held, bytes], %{state | mode: :pass, skipped: reason, held: []}}

  defp hold(state, bytes) do
    held = state.held_bytes + byte_size(bytes)

    if held > JsonPathSeek.max_head_bytes(),
      do: :too_large,
      else: {:ok, %{state | held: [state.held, bytes], held_bytes: held}}
  end

  ## Before the array

  # At the `[`: the keys before it for the script, when it wants them, and
  # the text that goes out in their place, what `head` made of them or
  # only the objects on the way to the array.
  defp open(%{opts: %{stream: stream}} = state) do
    text = IO.iodata_to_binary(state.held)
    state = %{state | held: [], held_bytes: 0}

    with {:ok, state} <- keep_head(state, stream, text),
         {:ok, sent, state} <- head(state, stream),
         {:ok, out} <- framed(sent, stream, :head),
         do: {:ok, out, state}
  end

  defp keep_head(state, %{keep_head?: false}, _text), do: {:ok, state}

  defp keep_head(state, stream, text) do
    case JsonPathSeek.head_object(text, stream.path) do
      {:ok, object} -> setup_fits(%{state | head: Jason.encode!(object)})
      :error -> malformed("the keys before the array do not decode")
    end
  end

  defp head(state, stream) do
    if "head" in stream.hooks do
      with {:ok, batch, state} <- batch(state, :head, [], []),
           do: {:ok, part(batch.output), state}
    else
      {:ok, :drop, state}
    end
  end

  # What `head` or `tail` returned: nothing, or the JSON it became.
  defp part(<<>>), do: :drop

  defp part(json) do
    {:ok, value} = JsonPath.decode(json)
    value
  end

  defp framed(sent, stream, side) do
    sent = if sent == :drop, do: :drop, else: JsonOmit.prune_frame(sent, stream.path, stream.omit)

    with {:error, message} <- JsonPathSeek.framed(sent, stream.path, side, stream.as),
         do: {:error, :invalid_result, message}
  end

  ## The array

  defp array(bytes, out, state) do
    state = %{state | text: [state.text, bytes], text_bytes: state.text_bytes + byte_size(bytes)}

    # Only a comma or a bracket ends an element: a piece without one brings
    # nothing whole, however small the pieces are, so the guest is not asked.
    ends? = state.ends? or :binary.match(bytes, [",", "]", "}"]) != :nomatch
    state = %{state | ends?: ends?}

    if not ends? or state.text_bytes < state.wait do
      too_large(out, state)
    else
      with {:ok, more, state} <- each(state), do: too_large([out, more], state)
    end
  end

  defp too_large(out, %{mode: :array} = state) do
    if state.text_bytes > @max_element_bytes,
      do: malformed(:element_too_large),
      else: {:ok, out, state}
  end

  defp too_large(out, state), do: {:ok, out, state}

  # Every whole element of the text through `each`.
  defp each(state) do
    text = IO.iodata_to_binary(state.text)
    first? = state.records == state.dropped

    with {:ok, batch, state} <- batch(state, :each, text, []),
         :ok <- well_formed(batch) do
      rest = binary_part(text, batch.read, byte_size(text) - batch.read)
      out = if first? or batch.output == "", do: batch.output, else: [",", batch.output]

      state = %{
        state
        | records: state.records + batch.records,
          dropped: state.dropped + batch.dropped
      }

      if batch.closed?,
        do: close(out, rest, state),
        else: {:ok, out, waiting(state, rest, batch.read)}
    end
  end

  defp well_formed(%{problem: nil}), do: :ok
  defp well_formed(%{problem: :array}), do: malformed(:array)
  defp well_formed(%{problem: :element}), do: malformed(:element)

  # A batch that read nothing holds a part of one element. Once that is
  # longer than a piece the next waits for twice as much of it, and for no
  # more than an element may be, so a batch has looked before one is refused.
  # A short one is read again with the next piece that may end it, since what
  # follows it may be whole already; after several in vain the next waits for
  # 2, 4, 8 … bytes more, which a packet brings and a one-byte piece does not.
  # What goes along with each batch is never most of it.
  defp waiting(state, rest, read) do
    setup = setup_bytes(state)
    misses = if read == 0, do: state.misses + 1, else: 0

    %{
      state
      | text: [rest],
        text_bytes: byte_size(rest),
        ends?: false,
        misses: misses,
        wait: max(longer(byte_size(rest), misses), floor_of(setup))
    }
  end

  defp longer(_held, 0), do: 0
  defp longer(held, _misses) when held > @piece_bytes, do: min(2 * held, @max_element_bytes)
  defp longer(_held, 1), do: 0
  # No more than a piece: 64 KiB is 2 to the 16th.
  defp longer(held, misses), do: held + Integer.pow(2, min(misses - 1, 16))

  defp floor_of(setup) when setup > @piece_bytes, do: setup
  defp floor_of(_setup), do: 0

  ## After the array

  # The body's own `]` waits for its end (`finish/1`): only whitespace may
  # follow it. Inside the body it goes out at once, and without `tail` the
  # closing braces of the objects on the way with it.
  defp close(out, rest, state) do
    state = %{state | mode: :after, text: [], text_bytes: 0}
    stream = state.opts.stream

    closing =
      cond do
        stream.path == [] -> {:ok, []}
        "tail" in stream.hooks -> {:ok, "]"}
        true -> with {:ok, foot} <- framed(:drop, stream, :tail), do: {:ok, ["]", foot]}
      end

    with {:ok, closing} <- closing,
         {:ok, more, state} <- after_array(rest, state),
         do: {:ok, [out, closing, more], state}
  end

  defp after_array(bytes, %{opts: %{stream: stream}} = state) do
    cond do
      stream.path == [] ->
        if skip_ws(bytes) == <<>>, do: {:ok, [], state}, else: malformed(:text_after_array)

      "tail" in stream.hooks ->
        kept = state.tail_bytes + byte_size(bytes)

        if kept > JsonPathSeek.max_head_bytes(),
          do: malformed(:keys_after_too_large),
          else: {:ok, [], %{state | tail: [state.tail, bytes], tail_bytes: kept}}

      # A comma can only begin another key, which is left out: the summary
      # says so.
      true ->
        left_out? = state.keys_left_out? or :binary.match(bytes, ",") != :nomatch
        {:ok, [], %{state | keys_left_out?: left_out?}}
    end
  end

  @impl true
  def finish(%{mode: :pass} = state), do: {:skip, [], state.skipped}
  def finish(%{mode: :start} = state), do: {:skip, state.held, :not_json}
  def finish(%{mode: :seek} = state), do: {:skip, state.held, :records_not_found}

  # Text that waited for more of it, which will not come: one batch may
  # still find the array's end.
  def finish(%{mode: :array, ends?: true} = state) do
    with {:ok, out, state} <- each(state),
         {:ok, last, summary} <- finish(state),
         do: {:ok, [out, last], summary}
  end

  def finish(%{mode: :array}), do: malformed(:array_not_closed)

  def finish(%{mode: :after, opts: %{stream: %{path: []}}} = state),
    do: {:ok, "]", summary(state)}

  def finish(%{mode: :after, opts: %{stream: stream}} = state) do
    if "tail" in stream.hooks do
      with {:ok, foot, state} <- tail(state, stream), do: {:ok, foot, summary(state)}
    else
      {:ok, [], summary(state)}
    end
  end

  # The keys after the array and the counts through `tail`, and what it
  # returned in their place.
  defp tail(state, stream) do
    case JsonPathSeek.tail_object(IO.iodata_to_binary(state.tail), stream.path) do
      {:ok, object} ->
        stats = Jason.encode!(%{"records" => state.records, "dropped" => state.dropped})

        with {:ok, batch, state} <- batch(state, :tail, [], {Jason.encode!(object), stats}),
             {:ok, foot} <- framed(part(batch.output), stream, :tail),
             do: {:ok, foot, state}

      :error ->
        malformed("the keys after the array do not decode")
    end
  end

  defp summary(state) do
    {used, limit} = state.memory

    summary = %{
      records: state.records,
      dropped: state.dropped,
      memory: MemoryLimit.usage(used, limit)
    }

    if state.keys_left_out?, do: Map.put(summary, :keys_after_left_out, true), else: summary
  end

  ## A batch

  defp batch(state, phase, text, tail) do
    {tail, stats} = if tail == [], do: {"", ""}, else: tail

    # `head` runs in every setup, so it needs its keys in every batch; a
    # `tail` that asks for them gets them once, and a script without the
    # hook is told that they are not for its `head`.
    phase =
      if phase == :tail and "head" not in state.opts.stream.hooks, do: :tail_alone, else: phase

    head =
      if phase == :tail_alone or "head" in state.opts.stream.hooks, do: state.head, else: ""

    frame =
      Frame.batch_request(%{
        source: state.opts.source,
        env: state.env,
        log: log(state),
        head: head,
        tail: tail,
        stats: stats,
        phase: phase,
        started?: state.records > 0,
        text: text
      })

    with :ok <- within_stream_time(state),
         {:ok, batch, run} <-
           Language.batch(state.lang, state.opts, state.context, frame, state.carried),
         state = %{state | carried: run.carried, memory: peak(state.memory, run.memory)},
         {:ok, state} <- keep_log(state, batch),
         do: {:ok, batch, state}
  end

  defp log(%{log: nil}), do: nil
  defp log(%{log: log}), do: log

  # The first batch's log, which every later one reads back. A copy: the
  # reply it is part of holds the batch's output too.
  defp keep_log(%{log: nil} = state, batch),
    do: setup_fits(%{state | log: :binary.copy(batch.log)})

  defp keep_log(state, _batch), do: {:ok, state}

  defp peak({used, _limit} = peak, {now, _} = latest), do: if(now > used, do: latest, else: peak)

  defp setup_bytes(state),
    do: byte_size(state.env) + head_bytes(state) + byte_size(state.log || "")

  # Only `head` gets them in every batch.
  defp head_bytes(state),
    do: if("head" in state.opts.stream.hooks, do: byte_size(state.head), else: 0)

  defp setup_fits(state) do
    bytes = setup_bytes(state)

    if bytes <= @max_setup_bytes,
      do: {:ok, state},
      else:
        {:error, :script_error,
         "a Stream script gets its setup again with every part of the body, and it is #{kib(bytes)} KiB, " <>
           "over the #{kib(@max_setup_bytes)} KiB there is room for: " <>
           "#{kib(byte_size(state.env))} KiB of headers, variables and steps' outputs, " <>
           "#{kib(head_bytes(state))} KiB of keys before the array for head, " <>
           "#{kib(byte_size(state.log || ""))} KiB read from stores and variables at the top level and in head; " <>
           "use less there, or switch to Full body"}
  end

  defp kib(bytes), do: div(bytes + 1023, 1024)

  defp within_stream_time(state) do
    if now() <= state.deadline,
      do: :ok,
      else:
        {:error, :timeout,
         "the body took longer than the tenant's read timeout to go through the script"}
  end

  defp malformed(reason) when is_atom(reason),
    do: {:error, :malformed_body, "the body stopped being a JSON array (#{reason})"}

  defp malformed(message),
    do: {:error, :malformed_body, "the body stopped being a JSON array (#{message})"}

  defp skip_ws(<<byte, rest::binary>>) when byte in @ws, do: skip_ws(rest)
  defp skip_ws(rest), do: rest

  defp now, do: System.monotonic_time(:millisecond)
end
