defmodule LoomWeb.TeamController do
  @moduledoc """
  Teams of virtual employees and their tasks (`Loom.Employees.Teams`), for
  the team page: what the boss does there. Members move tasks in their work
  cards, not here.
  """
  use LoomWeb, :controller

  alias Loom.Employees

  # GET /api/teams
  def index(conn, _params), do: json(conn, %{teams: Employees.teams()})

  # POST /api/teams — `name`, and any of `goal`, `project_id`, `member_ids`.
  def create(conn, params), do: reply(conn, Employees.create_team(params))

  # PATCH /api/teams/:id — the same fields. A member added leaves the team it
  # was in.
  def update(conn, %{"id" => id} = params),
    do: reply(conn, Employees.update_team(id, Map.delete(params, "id")))

  # DELETE /api/teams/:id — the team and its tasks; its members stay.
  def delete(conn, %{"id" => id}) do
    case Employees.delete_team(id) do
      :ok -> send_resp(conn, :no_content, "")
      error -> reply(conn, error)
    end
  end

  # POST /api/teams/:id/tasks — `title`, and any of `criteria`, `owner` (a
  # member's id or name), `status`, `note`. Raised by the boss.
  def add_task(conn, %{"id" => id} = params),
    do: reply(conn, Employees.add_task(id, Map.delete(params, "id")))

  # PATCH /api/teams/:id/tasks/:task — any of those fields.
  def change_task(conn, %{"id" => id, "task" => task} = params),
    do: reply(conn, Employees.change_task(id, task, Map.drop(params, ["id", "task"])))

  # DELETE /api/teams/:id/tasks/:task
  def delete_task(conn, %{"id" => id, "task" => task}),
    do: reply(conn, Employees.delete_task(id, task))

  defp reply(conn, {:ok, team}), do: json(conn, %{team: team})

  defp reply(conn, {:error, :not_found}),
    do: conn |> put_status(:not_found) |> json(%{error: "no such team or task"})

  defp reply(conn, {:error, reason}) when is_binary(reason),
    do: conn |> put_status(:unprocessable_entity) |> json(%{error: reason})

  defp reply(conn, {:error, reason}),
    do: conn |> put_status(:unprocessable_entity) |> json(%{error: inspect(reason)})
end
