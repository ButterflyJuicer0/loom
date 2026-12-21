defmodule Loom.Employees.Teams do
  @moduledoc """
  Teams of virtual employees, and each team's tasks: its board.

  A team is a name, a goal, maybe a project, and its members; an employee is
  in one team at most, or none. Its tasks are what the members are doing for
  each other and for the boss: who owns each, who raised it, where it stands.
  KPIs stay what the boss measures an employee by; tasks are the work under
  them, which until now lived in a file the employees kept among themselves
  and Loom could not show.

  Everything here is a function of the team: `Loom.Employees` keeps the
  teams (in `employees.json`, beside the employees), calls these, and tells
  the members what changed. See docs/architecture.md §2.9.

  Who may move a task:

    * the boss (the page, the API): anything;
    * its owner: `todo`, `doing`, `blocked`, `review`, and a note. `done`
      from the owner is `review`, for whoever raised it to accept, unless
      the owner raised it;
    * whoever raised it: `done` (accepted), or back to `todo`/`doing` with a
      note, and who owns it;
    * any member: take one nobody owns.
  """

  @statuses ~w(todo doing blocked review done)
  @open ~w(todo doing blocked review)

  def statuses, do: @statuses

  @doc "A new team from `attrs` (`name`, and `goal`, `project_id`, `member_ids`)."
  def new(attrs, employees, now) do
    team = %{
      "id" => id("t_", 6),
      "name" => nil,
      "goal" => nil,
      "project_id" => nil,
      "member_ids" => [],
      "tasks" => [],
      "created_at" => now
    }

    with {:ok, team} <- change(team, attrs, employees) do
      if team["name"], do: {:ok, team}, else: {:error, "a team needs a name"}
    end
  end

  @doc "The team with what `attrs` changes of its name, goal, project and members."
  def change(team, attrs, employees) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    Enum.reduce_while(~w(name goal project_id member_ids), {:ok, team}, fn key, {:ok, team} ->
      case Map.fetch(attrs, key) do
        :error ->
          {:cont, {:ok, team}}

        {:ok, value} ->
          case setting(key, value, employees) do
            {:ok, v} -> {:cont, {:ok, Map.put(team, key, v)}}
            error -> {:halt, error}
          end
      end
    end)
    |> case do
      {:ok, team} -> {:ok, disown(team)}
      error -> error
    end
  end

  defp setting("name", v, _es) when is_binary(v) do
    case String.trim(v) do
      "" -> {:error, "a team needs a name"}
      name -> {:ok, String.slice(name, 0, 80)}
    end
  end

  defp setting("goal", v, _es) when is_binary(v), do: {:ok, text(v, 2_000)}
  defp setting("goal", nil, _es), do: {:ok, nil}
  defp setting("project_id", v, _es) when v in [nil, ""], do: {:ok, nil}

  defp setting("project_id", id, _es) when is_binary(id) do
    if Enum.any?(Loom.Projects.list(), &(&1.id == id)),
      do: {:ok, id},
      else: {:error, "no such project"}
  end

  defp setting("member_ids", ids, employees) when is_list(ids) do
    if Enum.all?(ids, &Map.has_key?(employees, &1)),
      do: {:ok, Enum.uniq(ids)},
      else: {:error, "no such employee"}
  end

  defp setting(key, _v, _es), do: {:error, "#{key} is not valid"}

  # A task whose owner left the team is nobody's.
  defp disown(team) do
    Map.update!(team, "tasks", fn tasks ->
      Enum.map(tasks, fn t ->
        if t["owner"] in [nil | team["member_ids"]], do: t, else: Map.put(t, "owner", nil)
      end)
    end)
  end

  @doc "Without that employee: let go, or moved to another team."
  def without(team, employee_id) do
    team |> Map.update!("member_ids", &List.delete(&1, employee_id)) |> disown()
  end

  # ── Tasks ───────────────────────────────────────────────────────────────

  @doc """
  A task added by `by` ("boss", or a member's id): `title`, and `criteria`,
  `owner` (a member's id or name, "me" for `by`), `status`, `note`. Returns
  the team and what its members are to hear, as `{employee_id, text}`.
  """
  def add_task(team, attrs, by, employees, now) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    with title when is_binary(title) <- text(attrs["title"], 300) || {:error, "a task needs a title"},
         {:ok, owner} <- owner(team, attrs["owner"], by, employees) do
      task = %{
        "id" => id("tk_", 4),
        "title" => title,
        "criteria" => text(attrs["criteria"], 4_000),
        "owner" => owner,
        "by" => by,
        "status" => if(attrs["status"] in @statuses, do: attrs["status"], else: "todo"),
        "note" => text(attrs["note"], 2_000),
        "created_at" => now,
        "updated_at" => now
      }

      notes =
        if owner not in [nil, by],
          do: [
            {owner,
             "#{who(by, employees)} gave you a team task: [#{task["id"]}] #{title}" <>
               if(task["criteria"], do: " — done when: #{task["criteria"]}", else: "")}
          ],
          else: []

      {:ok, Map.update!(team, "tasks", &(&1 ++ [task])), task, notes}
    end
  end

  @doc """
  A task changed by `actor` ("boss" or a member's id), within what that one
  may change (see the moduledoc). What is not allowed is left as it was, and
  said in the returned `refused` list.
  """
  def change_task(team, task_id, attrs, actor, employees, now) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    case Enum.find(team["tasks"], &(&1["id"] == task_id)) do
      nil ->
        {:error, :not_found}

      old ->
        {task, refused} =
          Enum.reduce(~w(title criteria owner status note), {old, []}, fn key, {task, refused} ->
            case Map.fetch(attrs, key) do
              :error ->
                {task, refused}

              {:ok, value} ->
                case field(team, task, key, value, actor, employees) do
                  {:ok, v} -> {Map.put(task, key, v), refused}
                  {:error, why} -> {task, refused ++ ["#{task_id}: #{why}"]}
                end
            end
          end)

        task = if task == old, do: old, else: Map.put(task, "updated_at", now)
        tasks = Enum.map(team["tasks"], &if(&1["id"] == task_id, do: task, else: &1))
        {:ok, Map.put(team, "tasks", tasks), task, told(old, task, actor, employees), refused}
    end
  end

  def delete_task(team, task_id) do
    if Enum.any?(team["tasks"], &(&1["id"] == task_id)),
      do: {:ok, Map.update!(team, "tasks", fn ts -> Enum.reject(ts, &(&1["id"] == task_id)) end)},
      else: {:error, :not_found}
  end

  defp field(_team, _task, "title", v, "boss", _es) when is_binary(v) do
    if t = text(v, 300), do: {:ok, t}, else: {:error, "a task needs a title"}
  end

  defp field(_team, _task, "criteria", v, "boss", _es), do: {:ok, text(v, 4_000)}

  defp field(_team, task, key, v, actor, _es) when key in ["title", "criteria"] do
    cond do
      task["by"] != actor -> {:error, "only whoever raised a task changes its #{key}"}
      key == "title" and text(v, 300) == nil -> {:error, "a task needs a title"}
      true -> {:ok, text(v, if(key == "title", do: 300, else: 4_000))}
    end
  end

  defp field(_team, _task, "note", v, _actor, _es), do: {:ok, text(v, 2_000)}

  defp field(team, task, "owner", v, actor, employees) do
    with {:ok, owner} <- owner(team, v, actor, employees) do
      cond do
        actor == "boss" or task["by"] == actor or task["owner"] == actor -> {:ok, owner}
        task["owner"] == nil and owner == actor -> {:ok, owner}
        true -> {:error, "it is #{who(task["owner"], employees)}'s; ask them or whoever raised it"}
      end
    end
  end

  defp field(_team, _task, "status", status, "boss", _es) when status in @statuses,
    do: {:ok, status}

  defp field(_team, task, "status", status, actor, _es) when status in @statuses do
    owner? = task["owner"] == actor
    raised? = task["by"] == actor

    cond do
      # Done is for whoever raised it to say; from its owner it is ready to check.
      status == "done" and raised? -> {:ok, "done"}
      status == "done" and owner? -> {:ok, "review"}
      owner? -> {:ok, status}
      raised? and status in ["todo", "doing"] -> {:ok, status}
      true -> {:error, "not your task: only its owner, or whoever raised it, moves it"}
    end
  end

  defp field(_team, _task, key, _v, _actor, _es), do: {:error, "#{key} is not valid"}

  # A member's id, from an id, a name, or "me".
  defp owner(_team, v, _actor, _es) when v in [nil, ""], do: {:ok, nil}

  defp owner(team, v, actor, employees) when is_binary(v) do
    v = String.trim(v)
    members = team["member_ids"]

    found =
      cond do
        v in ["me", "我"] and actor in members -> actor
        v in members -> v
        true -> Enum.find(members, &(get_in(employees, [&1, "name"]) == v))
      end

    if found, do: {:ok, found}, else: {:error, "#{v} is not in the team"}
  end

  defp owner(_team, _v, _actor, _es), do: {:error, "owner is a teammate's name"}

  # Who hears of a change they did not make themselves.
  defp told(old, new, actor, employees) do
    label = "[#{new["id"]}] #{new["title"]}"
    by = who(actor, employees)
    note = if new["note"] && new["note"] != old["note"], do: " — #{new["note"]}", else: ""

    [
      # A new owner.
      new["owner"] != old["owner"] and new["owner"] not in [nil, actor] &&
        {new["owner"],
         "#{by} gave you a team task: #{label}" <>
           if(new["criteria"], do: " — done when: #{new["criteria"]}", else: "")},
      # Ready for whoever raised it to check.
      new["status"] == "review" and old["status"] != "review" and
        new["by"] not in ["boss", actor] &&
        {new["by"], "#{by} says the team task you raised is ready for your check: #{label}#{note}"},
      # Accepted, or sent back, by someone else.
      new["status"] != old["status"] and old["status"] == "review" and
        new["owner"] not in [nil, actor] &&
        {new["owner"],
         if(new["status"] == "done",
           do: "#{by} accepted your team task: #{label}#{note}",
           else: "#{by} sent your team task back (now #{new["status"]}): #{label}#{note}"
         )},
      # The boss moved it otherwise, or left a note on it.
      actor == "boss" and new["owner"] != nil and new["owner"] == old["owner"] and
        old["status"] != "review" and
        (new["status"] != old["status"] or note != "") &&
        {new["owner"], "The boss changed your team task #{label}: now #{new["status"]}#{note}"}
    ]
    |> Enum.filter(&is_tuple/1)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  @doc """
  What a member's card says of the team's tasks, applied: `tasks` (changes,
  by id) and `task_add`. Returns the team, what the others are to hear, and
  what was refused, for the member itself to hear.
  """
  def apply_card(team, employee_id, card, employees, now) do
    acc = {team, [], []}

    acc =
      Enum.reduce(list(card["tasks"]), acc, fn change, {team, notes, refused} ->
        with %{"id" => id} when is_binary(id) <- change,
             {:ok, team, _task, told, no} <-
               change_task(team, id, Map.delete(change, "id"), employee_id, employees, now) do
          {team, notes ++ told, refused ++ no}
        else
          {:error, :not_found} -> {team, notes, refused ++ ["#{change["id"]}: no such team task"]}
          _ -> {team, notes, refused}
        end
      end)

    Enum.reduce(list(card["task_add"]), acc, fn attrs, {team, notes, refused} ->
      with %{} <- attrs,
           {:ok, team, _task, told} <- add_task(team, attrs, employee_id, employees, now) do
        {team, notes ++ told, refused}
      else
        {:error, why} when is_binary(why) -> {team, notes, refused ++ ["task_add: #{why}"]}
        _ -> {team, notes, refused}
      end
    end)
  end

  defp list(v) when is_list(v), do: Enum.take(v, 50)
  defp list(_), do: []

  # ── For the member ──────────────────────────────────────────────────────

  @doc """
  The team as one of its members is told of it, in every wake-up and in
  `.employee/status.md`: who the others are, the tasks, and how to move them.
  """
  def brief(team, employee_id, employees) do
    name = &who(&1, employees)
    open = Enum.filter(team["tasks"], &(&1["status"] in @open))
    mine = Enum.filter(open, &(&1["owner"] == employee_id))

    to_check =
      Enum.filter(open, &(&1["by"] == employee_id and &1["owner"] != employee_id and &1["status"] == "review"))

    others = (open -- mine) -- to_check
    done = Enum.count(team["tasks"], &(&1["status"] == "done"))

    mates =
      for id <- team["member_ids"], id != employee_id, e = employees[id] do
        "- #{e["name"]} — #{if e["role"] in [nil, ""], do: "no role given", else: e["role"]}"
      end

    """
    ## Your team: #{team["name"]}

    #{if team["goal"], do: "Goal: #{team["goal"]}\n", else: ""}
    Teammates (each a virtual employee like you, with their own sessions and workspace; you reach them through the tasks below, and through whatever files you share):
    #{if mates == [], do: "- nobody else yet", else: Enum.join(mates, "\n")}

    The team's tasks are its board in Loom: the boss reads it, and each teammate is shown it at every wake-up, as you are here. Keep it true — it replaces any task list you kept in a file. In your card:
    - `"tasks": [{"id": "tk_…", "status": "doing", "note": "where it stands"}]` moves a task. Yours: `todo`, `doing`, `blocked` (say on what, in the note), `review` (finished: whoever raised it checks it). One you raised: `done` to accept it, or `todo` with a note to send it back; `"owner": "a name"` hands it to someone else. Nobody's: `"owner": "me"` takes it.
    - `"task_add": [{"title": "…", "criteria": "done when …", "owner": "a teammate's name, or me"}]` adds one: to ask a teammate for something, or to put your own work on the board. They read it at their next wake-up, not at once.
    A task is for work someone can finish and check; what the boss must decide still goes in your report.

    Yours, open (#{length(mine)}):
    #{tasks(mine, name, :full)}

    Raised by you, waiting for your check (#{length(to_check)}):
    #{tasks(to_check, name, :full)}

    The others' open tasks (#{length(others)}):
    #{tasks(others, name, :line)}

    Done so far: #{done}.
    """
  end

  defp tasks([], _name, _how), do: "- none"

  defp tasks(list, name, :line) do
    Enum.map_join(list, "\n", fn t ->
      "- [#{t["id"]}] #{t["title"]} — #{name.(t["owner"])}, #{t["status"]}"
    end)
  end

  defp tasks(list, name, :full) do
    Enum.map_join(list, "\n", fn t ->
      "- [#{t["id"]}] #{t["title"]} — #{t["status"]}; owner #{name.(t["owner"])}; raised by #{name.(t["by"])}" <>
        if(t["criteria"], do: "\n  Done when: #{t["criteria"]}", else: "") <>
        if(t["note"], do: "\n  Note: #{t["note"]}", else: "")
    end)
  end

  @doc "A name for whoever raised or owns a task."
  def who("boss", _employees), do: "the boss"
  def who(nil, _employees), do: "nobody"
  def who(id, employees), do: get_in(employees, [id, "name"]) || "someone who left"

  @doc "What the page shows: the team as kept."
  def view(team), do: team

  defp text(v, max) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      t -> String.slice(t, 0, max)
    end
  end

  defp text(_v, _max), do: nil

  defp id(prefix, bytes),
    do: prefix <> (:crypto.strong_rand_bytes(bytes) |> Base.url_encode64(padding: false))
end
