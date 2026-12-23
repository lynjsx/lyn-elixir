defmodule Lyn.Live.Push do
  @moduledoc """
  Sends live events to browsers as they happen, over one answer that stays open (server-sent events).

  Each open answer is a process. One process for the node, this one, looks for new events, however many browsers are
  open: at once when this node publishes something, and every second for what other processes and machines published
  (in the database or in Redis). An event goes out after the channel's guard has said yes again, for who the visitor is
  at that moment, so signing out or losing a role ends it. Browsers that find no place keep asking instead.
  """
  use GenServer

  alias Lyn.Auth
  alias Lyn.Auth.Session
  alias Lyn.Http.Request
  alias Lyn.{Live, State}

  @ns :live_push
  @defaults %{enabled: true, per_browser: 1, per_address: 50, total: 1000, idle: 600, max_age: 3600, check: 15, every: 1.0}

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # --- Settings ---------------------------------------------------------------------------------------------------------

  def configure(false), do: State.put_global(@ns, :options, %{enabled: false})

  def configure(opts) do
    opts = Map.new(opts)
    unknown = Map.keys(opts) -- Map.keys(@defaults)
    if unknown != [], do: raise(ArgumentError, "Live.push has no option #{inspect(hd(unknown))}")
    State.put_global(@ns, :options, Map.put_new(opts, :enabled, true))
  end

  def options, do: Map.merge(@defaults, State.get_global(@ns, :options, %{}))
  def reset, do: State.clear_global(@ns)

  # --- For the request ----------------------------------------------------------------------------------------------------

  @doc """
  Whether this browser may keep an answer open now. The guards have to say yes for what the request itself says about the
  visitor (its cookie or token), because that is what they are asked with later on.
  """
  def offer?(req, channels) do
    opts = options()
    opts.enabled and room?(who(req), opts) and Task.await(Task.async(fn -> allowed?(req, channels) end))
  end

  @doc "The body of the open answer: runs in the process of the request until one of the two has enough."
  def stream(emit, req, channels, since) do
    opts = options()
    latest = Live.latest_cursor()

    case GenServer.call(__MODULE__, {:open, channels, latest, who(req), opts}) do
      :ok ->
        try do
          now = now()
          first = Live.since(channels, since)
          cursor = first["cursor"]
          state = %{emit: emit, req: req, channels: channels, cursor: cursor, opts: opts, opened: now, heard: now}

          if emit.("retry: 2000\n: cursor #{cursor}\n\n") == :ok and send_events(state, first["events"]) == :ok do
            loop(if(first["events"] == [], do: state, else: more(state, length(first["events"]))))
          end
        after
          GenServer.cast(__MODULE__, {:close, self()})
        end

      :full ->
        emit.("retry: 8000\n: no place\n\n")
    end

    :ok
  end

  # Since more than one page of events were waiting. The browser says how many: after the first 1000 it gets the newest one of
  # each channel, which is what a page shows in the end
  @most_missed 1000

  defp more(state, sent) do
    {done?, %{"events" => events, "cursor" => cursor}} =
      if sent < @most_missed, do: {false, Live.since(state.channels, state.cursor, 200)}, else: {true, Live.newest_of_each(state.channels, state.cursor)}

    cond do
      events == [] -> %{state | cursor: max(cursor, state.cursor)}
      send_events(state, events) != :ok -> %{state | opts: %{state.opts | max_age: -1}}
      done? -> %{state | cursor: cursor}
      true -> more(%{state | cursor: cursor}, sent + length(events))
    end
  end

  defp loop(%{opts: opts} = state) do
    now = now()

    if now - state.opened < opts.max_age and now - state.heard < opts.idle do
      receive do
        {:lyn_live, events, cursor} ->
          fresh = Enum.filter(events, &(&1["id"] > state.cursor and &1["channel"] in state.channels))

          cond do
            fresh == [] -> loop(%{state | cursor: max(cursor, state.cursor)})
            allowed?(state.req, state.channels) and send_events(state, fresh) == :ok -> loop(%{state | cursor: max(cursor, state.cursor), heard: now})
            true -> :ok
          end

        {closed, _} when closed in [:tcp_closed, :ssl_closed] -> :ok
        {error, _, _} when error in [:tcp_error, :ssl_error] -> :ok
      after
        round(opts.check * 1000) ->
          if allowed?(state.req, state.channels) and state.emit.(": ping\n\n") == :ok, do: loop(state)
      end
    end
  end

  defp send_events(_state, []), do: :ok

  defp send_events(state, events) do
    state.emit.(Enum.map_join(events, "", fn ev -> "id: #{ev["id"]}\ndata: #{JSON.encode!(ev)}\n\n" end))
  end

  # As a new request with the same cookie or token would be answered. An error in a guard is a no
  defp allowed?(req, channels) do
    State.reset_request_state()
    State.pput(:lyn_req_current, req)
    Session.load_from_request(req)
    user = Auth.user()
    Enum.all?(channels, &Live.can_subscribe?(&1, user))
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # A browser is known by its session, and without one by its address and name
  defp who(req) do
    cookie = Map.get(req.cookies || %{}, Session.cookie_name())
    agent = Request.header(req, "user-agent", "")
    {if(cookie, do: :erlang.phash2({:cookie, cookie}), else: :erlang.phash2({req.ip, agent})), req.ip}
  end

  defp room?(who, opts), do: GenServer.call(__MODULE__, {:room?, who, opts})
  defp now, do: System.monotonic_time(:second)

  # --- For all of them ----------------------------------------------------------------------------------------------------

  @doc "Something was published here: no need to wait for the next look."
  def wake, do: GenServer.cast(__MODULE__, :wake)

  @doc "How many answers are open."
  def count, do: GenServer.call(__MODULE__, :count)

  @doc "The channels of each answer that is open. (For Lyn Studio)"
  def channels, do: GenServer.call(__MODULE__, :channels)

  # open: pid => {monitor, channels, who}; looking: the process that reads events now; again: look once more after it
  @impl true
  def init(_), do: {:ok, %{open: %{}, cursor: 0, timer: nil, looking: nil, again: false}}

  @impl true
  def handle_call(:count, _, s), do: {:reply, map_size(s.open), s}
  def handle_call(:channels, _, s), do: {:reply, for({_, {_, channels, _}} <- s.open, do: channels), s}
  def handle_call({:room?, who, opts}, _, s), do: {:reply, place?(s.open, who, opts), s}

  def handle_call({:open, channels, latest, who, opts}, {pid, _}, s) do
    if place?(s.open, who, opts) do
      first? = s.open == %{}
      s = %{s | open: Map.put(s.open, pid, {Process.monitor(pid), channels, who})}
      # (what a look that is under way brings for those who left isn't for this one)
      s = if first?, do: s |> Map.put(:cursor, latest) |> schedule(), else: s
      {:reply, :ok, s}
    else
      {:reply, :full, s}
    end
  end

  defp place?(open, {browser, address}, opts) do
    map_size(open) < opts.total and
      Enum.count(open, fn {_, {_, _, {b, _}}} -> b == browser end) < opts.per_browser and
      Enum.count(open, fn {_, {_, _, {_, a}}} -> a == address end) < opts.per_address
  end

  @impl true
  def handle_cast(:wake, s), do: {:noreply, look(s)}
  def handle_cast({:close, pid}, s), do: {:noreply, left(s, pid)}

  @impl true
  def handle_info(:look, s), do: {:noreply, look(%{s | timer: nil})}

  def handle_info({:found, pid, events, cursor}, %{looking: {pid, _}} = s) do
    for {to, {_, channels, _}} <- s.open do
      case Enum.filter(events, &(&1["channel"] in channels)) do
        [] -> :ok
        theirs -> send(to, {:lyn_live, theirs, List.last(theirs)["id"]})
      end
    end

    # A full page: there is more
    {:noreply, %{s | cursor: max(cursor, s.cursor), again: s.again or length(events) >= 200}}
  end

  def handle_info({:DOWN, monitor, :process, pid, _}, %{looking: {pid, monitor}} = s) do
    s = %{s | looking: nil}
    {:noreply, if(s.again, do: look(s), else: schedule(s))}
  end

  def handle_info({:DOWN, _, :process, pid, _}, s), do: {:noreply, left(s, pid)}
  def handle_info(_, s), do: {:noreply, s}

  defp left(s, pid) do
    case Map.pop(s.open, pid) do
      {nil, _} ->
        s

      {{monitor, _, _}, open} ->
        Process.demonitor(monitor, [:flush])
        %{s | open: open}
    end
  end

  defp look(%{open: open} = s) when open == %{}, do: s
  defp look(%{looking: {_, _}} = s), do: %{s | again: true}

  # In a process of its own: the database may make it wait for somebody's transaction
  defp look(s) do
    me = self()
    channels = s.open |> Enum.flat_map(fn {_, {_, channels, _}} -> channels end) |> Enum.uniq()
    cursor = s.cursor

    looking =
      spawn_monitor(fn ->
        try do
          data = Live.since(channels, cursor, 200)
          send(me, {:found, self(), data["events"], data["cursor"]})
        rescue
          _ -> :ok
        end
      end)

    if s.timer, do: Process.cancel_timer(s.timer)
    %{s | looking: looking, again: false, timer: nil}
  end

  defp schedule(%{open: open} = s) when open == %{}, do: s
  defp schedule(%{timer: nil} = s), do: %{s | timer: Process.send_after(self(), :look, round(options().every * 1000))}
  defp schedule(s), do: s
end
