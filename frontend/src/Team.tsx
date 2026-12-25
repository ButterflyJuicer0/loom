import { ArrowUpRight, Check, MessageSquare, PanelLeft, Pause, Play, Plus, Settings as SettingsIcon, Undo2, Users, Wallet, X } from "lucide-react"
import { useEffect, useState, type ReactNode } from "react"
import { createPortal } from "react-dom"
import { Confirm } from "./Confirm"
import { Avatar, STATUS, StatusIcon, money } from "./Employees"
import { t, tc } from "./i18n"
import {
  addTeamTask,
  changeTeamTask,
  createTeam,
  deleteTeam,
  deleteTeamTask,
  pauseEmployee,
  updateTeam,
  wakeEmployee,
  type Employee,
  type Kpi,
  type Project,
  type Team,
  type TeamTask,
  type TeamTaskStatus,
} from "./api"
import "./Team.css"

/**
 * A team of virtual employees (`Loom.Employees.Teams`): who is in it and
 * where each stands, and its tasks as a board — by status, or by person.
 * The boss adds, hands out, accepts and sends back tasks here; the members
 * move their own in their work cards, and the page follows over the lobby.
 */

const COLUMNS: TeamTaskStatus[] = ["todo", "doing", "blocked", "review", "done"]
const OPEN: TeamTaskStatus[] = ["todo", "doing", "blocked", "review"]
const label = (s: TeamTaskStatus) =>
  ({
    todo: tc("task", "To do"),
    doing: tc("task", "Doing"),
    blocked: tc("task", "Blocked"),
    review: tc("task", "To check"),
    done: tc("task", "Done"),
  })[s]

/** The team an employee is in, if any. */
export const teamOf = (teams: Team[], employeeId: string) => teams.find((team) => team.member_ids.includes(employeeId))

/** Its members, in the team's order, less any that were let go. */
export const membersOf = (team: Team, employees: Employee[]) =>
  team.member_ids.map((id) => employees.find((e) => e.id === id)).filter((e): e is Employee => e !== undefined)

/** How many are at work, and how many are waiting for the boss. */
export function teamCounts(team: Team, employees: Employee[]) {
  const members = membersOf(team, employees)
  return {
    members: members.length,
    working: members.filter((e) => e.status === "working").length,
    needs: members.filter((e) => e.status === "blocked" || e.status === "approval").length,
    // Finished tasks the boss raised: the boss's to accept.
    toCheck: team.tasks.filter((task) => task.status === "review" && task.by === "boss").length,
  }
}

export function TeamPage({
  team,
  employees,
  projects,
  showSidebarButton,
  onToggleSidebar,
  onOpenEmployee,
  onOpenProject,
  onEdit,
  onUpsertTeam,
  onUpsertEmployee,
}: {
  team: Team
  employees: Employee[]
  projects: Project[]
  showSidebarButton: boolean
  onToggleSidebar: () => void
  onOpenEmployee: (id: string, where?: "chat") => void
  onOpenProject: (id: string) => void
  onEdit: () => void
  onUpsertTeam: (team: Team) => void
  onUpsertEmployee: (e: Employee) => void
}) {
  const members = membersOf(team, employees)
  const counts = teamCounts(team, employees)
  const project = projects.find((p) => p.id === team.project_id)
  const [by, setBy] = useState<"status" | "person">(() => (localStorage.getItem(BY_KEY) === "person" ? "person" : "status"))
  useEffect(() => localStorage.setItem(BY_KEY, by), [by])
  // The task open in the dialog; "new" to add one, with its owner chosen.
  const [editing, setEditing] = useState<TeamTask | { owner: string | null } | null>(null)
  const [error, setError] = useState<string | null>(null)

  const usd = members.reduce((sum, e) => sum + (e.usd_today ?? 0), 0)
  const capUsd = members.filter((e) => e.budget_unit === "usd").reduce((sum, e) => sum + e.cap_today, 0)
  const awake = members.filter((e) => !e.paused)
  const name = (id: string | null) =>
    id === "boss" ? t("the boss") : id === null ? t("Nobody") : (employees.find((e) => e.id === id)?.name ?? t("someone who left"))

  const all = async (calls: Promise<Employee>[]) => {
    try {
      for (const e of await Promise.all(calls)) onUpsertEmployee(e)
      setError(null)
    } catch (err) {
      setError((err as Error).message)
    }
  }

  const change = async (call: Promise<Team>) => {
    try {
      onUpsertTeam(await call)
      setError(null)
    } catch (err) {
      setError((err as Error).message)
    }
  }

  const card = (task: TeamTask, withOwner: boolean) => (
    <button key={task.id} className={"team-card " + task.status} onClick={() => setEditing(task)}>
      <span className="team-card-title">{task.title}</span>
      <span className="team-card-meta">
        {withOwner ? (
          <span className="team-card-owner">
            {task.owner && members.some((e) => e.id === task.owner) && (
              <Avatar employee={members.find((e) => e.id === task.owner)!} size="sm" />
            )}
            {name(task.owner)}
          </span>
        ) : (
          <span className={"team-chip " + task.status}>{label(task.status)}</span>
        )}
        {task.by !== task.owner && <span className="emp-dim">← {name(task.by)}</span>}
      </span>
      {task.note && <span className="team-card-note">{task.note}</span>}
    </button>
  )

  return (
    <div className="chat team-page">
      <header className="chat-header">
        {showSidebarButton && (
          <button className="icon-btn" onClick={onToggleSidebar} title={t("Show sidebar")}>
            <PanelLeft />
          </button>
        )}
        <span className="chat-name emp-title">
          <Users className="team-title-icon" />
          <span className="emp-title-text">{team.name}</span>
        </span>
        <button className="icon-btn team-edit" onClick={onEdit} title={t("Team settings")}>
          <SettingsIcon />
        </button>
      </header>

      <div className="emp-bar team-bar">
        <div className="emp-state">
          <span className={"emp-status " + (counts.working > 0 ? "green" : "dim")}>
            <span className="emp-status-dot" />
            {t("{n} of {total} working", { n: counts.working, total: counts.members })}
          </span>
          {counts.needs > 0 && <span className="team-needs">{t("{n} need you", { n: counts.needs })}</span>}
          {counts.toCheck > 0 && <span className="team-needs check">{t("{n} to check", { n: counts.toCheck })}</span>}
          <span className="emp-spend" title={t("Spent today by the team, of its members' budgets")}>
            <Wallet />${money(usd)}
            {capUsd > 0 && <span className="emp-dim"> / ${money(capUsd)}</span>}
          </span>
          <span className="emp-state-actions">
            {awake.some((e) => e.status === "sleeping") && (
              <button
                className="emp-pill"
                title={t("Wake everyone who is asleep")}
                onClick={() => all(awake.filter((e) => e.status === "sleeping").map((e) => wakeEmployee(e.id)))}
              >
                <Play /> {t("Wake all")}
              </button>
            )}
            {members.length > 0 && (
              <button
                className="emp-pill"
                title={awake.length > 0 ? t("Stop everyone, now and until resumed") : t("Let everyone carry on")}
                onClick={() => all(members.map((e) => pauseEmployee(e.id, awake.length > 0)))}
              >
                {awake.length > 0 ? <Pause /> : <Play />} {awake.length > 0 ? t("Pause all") : t("Resume all")}
              </button>
            )}
          </span>
        </div>
        {error && <div className="emp-error">{error}</div>}
      </div>

      <div className="emp-scroll">
        <div className="emp-column team-column">
          {(team.goal || project) && (
            <p className="team-goal">
              {team.goal}
              {project && (
                <button className="team-project" onClick={() => onOpenProject(project.id)}>
                  {t("Project: {name}", { name: project.name })}
                </button>
              )}
            </p>
          )}

          {members.length === 0 && (
            <div className="emp-empty">
              {t("Nobody is in this team yet.")}{" "}
              <button className="text-btn" onClick={onEdit}>
                {t("Add members")}
              </button>
            </div>
          )}
          <div className="team-members">
            {[...members]
              .sort((a, b) => rank(a) - rank(b))
              .map((e) => (
                <MemberCard key={e.id} employee={e} tasks={team.tasks.filter((task) => task.owner === e.id)} onOpen={() => onOpenEmployee(e.id)} />
              ))}
          </div>

          <div className="team-board-head">
            <h2 className="emp-section">
              {t("Tasks")}
              <span className="emp-dim"> · {team.tasks.filter((task) => task.status !== "done").length}</span>
            </h2>
            <div className="team-by" role="tablist">
              {(["status", "person"] as const).map((which) => (
                <button key={which} role="tab" aria-selected={by === which} className={"emp-tab" + (by === which ? " on" : "")} onClick={() => setBy(which)}>
                  {which === "status" ? t("By status") : t("By person")}
                </button>
              ))}
            </div>
            <button className="emp-pill strong" onClick={() => setEditing({ owner: null })}>
              <Plus /> {t("Add a task")}
            </button>
          </div>

          {team.tasks.length === 0 && (
            <div className="emp-empty">
              {t("No tasks yet. Add one here, or let the team add its own: each member is told how at its next wake-up.")}
            </div>
          )}

          {team.tasks.length > 0 && by === "status" && (
            <div className="team-board">
              {COLUMNS.map((status) => {
                const tasks = team.tasks.filter((task) => task.status === status).sort((a, b) => b.updated_at - a.updated_at)
                const shown = status === "done" ? tasks.slice(0, DONE_SHOWN) : tasks
                return (
                  <section key={status} className={"team-col " + status + (tasks.length === 0 ? " is-empty" : "")}>
                    <h3>
                      {label(status)} <span className="emp-dim">{tasks.length}</span>
                    </h3>
                    {shown.map((task) => card(task, true))}
                    {tasks.length > shown.length && <span className="team-more emp-dim">{t("and {n} earlier", { n: tasks.length - shown.length })}</span>}
                  </section>
                )
              })}
            </div>
          )}

          {team.tasks.length > 0 && by === "person" && (
            <div className="team-people">
              {[...members.map((e) => e.id as string | null), null].map((owner) => {
                const tasks = team.tasks.filter((task) => (owner === null ? !members.some((e) => e.id === task.owner) : task.owner === owner))
                if (owner === null && tasks.length === 0) return null
                const open = tasks.filter((task) => OPEN.includes(task.status)).sort((a, b) => COLUMNS.indexOf(a.status) - COLUMNS.indexOf(b.status))
                const done = tasks.length - open.length
                const e = members.find((m) => m.id === owner)
                return (
                  <section key={owner ?? "nobody"} className="team-person">
                    <h3>
                      {e && <Avatar employee={e} size="sm" />}
                      {e ? e.name : t("Nobody's")}
                      <span className="emp-dim">
                        {" "}
                        {t("{open} open · {done} done", { open: open.length, done })}
                      </span>
                      <button className="icon-btn team-person-add" title={t("Add a task")} onClick={() => setEditing({ owner })}>
                        <Plus />
                      </button>
                    </h3>
                    <div className="team-person-tasks">
                      {open.map((task) => card(task, false))}
                      {open.length === 0 && <span className="emp-dim team-more">{t("Nothing open.")}</span>}
                    </div>
                  </section>
                )
              })}
            </div>
          )}
        </div>
      </div>

      {editing && (
        <TaskDialog
          task={"id" in editing ? editing : null}
          owner={"id" in editing ? editing.owner : editing.owner}
          members={members}
          name={name}
          onOpenEmployee={onOpenEmployee}
          onSave={(attrs) => change("id" in editing ? changeTeamTask(team.id, editing.id, attrs) : addTeamTask(team.id, attrs))}
          onDelete={"id" in editing ? () => change(deleteTeamTask(team.id, editing.id)) : undefined}
          onClose={() => setEditing(null)}
        />
      )}
    </div>
  )
}

const BY_KEY = "loom_team_board_by"
const DONE_SHOWN = 12
// Whoever needs the boss first, then whoever is at work.
const rank = (e: Employee) => ({ blocked: 0, approval: 0, offline: 1, working: 2, sleeping: 3, paused: 4 })[e.status] ?? 5

/** The KPI to show for a member: the one it is on, else the last it finished. */
const currentKpi = (kpis: Kpi[]): Kpi | undefined =>
  kpis.find((k) => k.status === "doing") ?? kpis.find((k) => k.status === "review") ?? kpis.find((k) => k.status !== "done") ?? kpis[kpis.length - 1]

function MemberCard({ employee: e, tasks, onOpen }: { employee: Employee; tasks: TeamTask[]; onOpen: () => void }) {
  const status = STATUS[e.status]
  const kpi = currentKpi(e.kpis)
  const last = e.log.find((entry) => entry.summary)
  const count = (s: TeamTaskStatus) => tasks.filter((task) => task.status === s).length
  const needs = e.status === "blocked" || e.status === "approval"
  return (
    <button className={"team-member" + (needs ? " needs" : "")} onClick={onOpen}>
      <span className="team-member-top">
        <Avatar employee={e} size="sm" />
        <span className="team-member-name">{e.name}</span>
        <span className={"team-member-status " + status.tone}>
          <StatusIcon status={e.status} /> {t(status.label)}
          {e.status === "sleeping" && e.wake_at && <span className="emp-dim"> · {clock(e.wake_at)}</span>}
        </span>
      </span>
      {e.role && <span className="team-member-role emp-dim">{e.role}</span>}
      {needs && e.attention && <span className="team-member-needs">{e.attention.text}</span>}
      {kpi && (
        <span className="team-member-kpi">
          <span className="kpi-track">
            <span className="kpi-fill" style={{ width: `${kpi.progress}%` }} />
          </span>
          <span className="team-member-kpi-title">
            {kpi.title} <span className="emp-dim">· {kpi.status === "review" ? t("for you to accept") : `${kpi.progress}%`}</span>
          </span>
        </span>
      )}
      <span className="team-member-tasks emp-dim">
        {tasks.length === 0
          ? t("No tasks")
          : t("{doing} doing · {todo} to do · {review} to check · {done} done", {
              doing: count("doing") + count("blocked"),
              todo: count("todo"),
              review: count("review"),
              done: count("done"),
            })}
      </span>
      {last && (
        <span className="team-member-last">
          <span className="emp-dim">{clock(last.at)}</span> {last.summary}
        </span>
      )}
    </button>
  )
}

function clock(ms: number) {
  const d = new Date(ms)
  const time = d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit", hour12: false })
  return d.toDateString() === new Date().toDateString() ? time : `${d.toLocaleDateString(undefined, { month: "short", day: "numeric" })} ${time}`
}

function Modal({ title, onClose, children }: { title: string; onClose: () => void; children: ReactNode }) {
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && onClose()
    document.addEventListener("keydown", onKey)
    return () => document.removeEventListener("keydown", onKey)
  }, [onClose])
  return createPortal(
    <div className="modal-scrim" onMouseDown={(ev) => ev.target === ev.currentTarget && onClose()}>
      <div className="modal project-dialog emp-modal" role="dialog" aria-label={title}>
        <div className="modal-head">
          <span>{title}</span>
          <button className="icon-btn" onClick={onClose} title={t("Close")}>
            <X />
          </button>
        </div>
        {children}
      </div>
    </div>,
    document.body,
  )
}

/** A task, to add or to change: what, done when, whose, where it stands. */
function TaskDialog({
  task,
  owner,
  members,
  name,
  onOpenEmployee,
  onSave,
  onDelete,
  onClose,
}: {
  task: TeamTask | null
  owner: string | null
  members: Employee[]
  name: (id: string | null) => string
  onOpenEmployee: (id: string, where?: "chat") => void
  onSave: (attrs: Partial<Pick<TeamTask, "title" | "criteria" | "owner" | "status" | "note">>) => Promise<void>
  onDelete?: () => Promise<void>
  onClose: () => void
}) {
  const [draft, setDraft] = useState({
    title: task?.title ?? "",
    criteria: task?.criteria ?? "",
    owner: task ? task.owner : owner,
    status: task?.status ?? ("todo" as TeamTaskStatus),
    note: task?.note ?? "",
  })
  const [busy, setBusy] = useState(false)
  const save = async (extra: Partial<typeof draft> = {}) => {
    if (draft.title.trim() === "" || busy) return
    setBusy(true)
    await onSave({ ...draft, ...extra })
    onClose()
  }
  // Whose task it is now, as saved: the way to its work, and to a word with it.
  const holder = task ? members.find((e) => e.id === task.owner) : undefined
  return (
    <Modal title={task ? t("Task") : t("New task")} onClose={onClose}>
      <form
        className="project-form"
        onSubmit={(ev) => {
          ev.preventDefault()
          void save()
        }}
      >
        {task && (
          <small className="emp-dim">
            {t("Raised by {who}", { who: name(task.by) })} · {clock(task.created_at)}
            {task.updated_at !== task.created_at && <> · {t("changed {time}", { time: clock(task.updated_at) })}</>}
          </small>
        )}
        {task?.status === "review" && (
          <div className="team-review">
            <span>{t("{who} says this is finished.", { who: name(task.owner) })}</span>
            <button type="button" className="emp-pill strong" disabled={busy} onClick={() => void save({ status: "done" })}>
              <Check /> {t("Accept")}
            </button>
            <button type="button" className="emp-pill" disabled={busy} onClick={() => void save({ status: "doing" })}>
              <Undo2 /> {t("Send back")}
            </button>
          </div>
        )}
        <label>
          <span>{t("Task")}</span>
          <input value={draft.title} autoFocus={!task} onChange={(ev) => setDraft((d) => ({ ...d, title: ev.target.value }))} />
        </label>
        <label>
          <span>{t("Done when")}</span>
          <textarea rows={3} value={draft.criteria} onChange={(ev) => setDraft((d) => ({ ...d, criteria: ev.target.value }))} placeholder={t("How anyone can tell it is finished.")} />
        </label>
        <div className="emp-form-row">
          <label>
            <span>{t("Owner")}</span>
            <select value={draft.owner ?? ""} onChange={(ev) => setDraft((d) => ({ ...d, owner: ev.target.value || null }))}>
              <option value="">{t("Nobody yet")}</option>
              {members.map((e) => (
                <option key={e.id} value={e.id}>
                  {e.name}
                </option>
              ))}
            </select>
          </label>
          {task && (
            <label>
              <span>{t("Status")}</span>
              <select value={draft.status} onChange={(ev) => setDraft((d) => ({ ...d, status: ev.target.value as TeamTaskStatus }))}>
                {COLUMNS.map((s) => (
                  <option key={s} value={s}>
                    {label(s)}
                  </option>
                ))}
              </select>
            </label>
          )}
        </div>
        {holder && (
          <div className="team-task-go">
            <button type="button" className="emp-pill" onClick={() => onOpenEmployee(holder.id)}>
              <ArrowUpRight /> {t("See {who}'s work", { who: holder.name })}
            </button>
            <button type="button" className="emp-pill" onClick={() => onOpenEmployee(holder.id, "chat")}>
              <MessageSquare /> {t("Chat with {who}", { who: holder.name })}
            </button>
          </div>
        )}
        {task && (
          <label>
            <span>{t("Note")}</span>
            <textarea rows={2} value={draft.note} onChange={(ev) => setDraft((d) => ({ ...d, note: ev.target.value }))} placeholder={t("Where it stands; what to change, when you send it back.")} />
          </label>
        )}
        <small className="emp-dim">{t("Its owner reads a new task, or a change to it, at its next wake-up.")}</small>
        <div className="confirm-actions">
          {onDelete && (
            <button
              type="button"
              className="text-btn danger project-delete"
              onClick={async () => {
                await onDelete()
                onClose()
              }}
            >
              {t("Delete")}
            </button>
          )}
          <button type="button" className="text-btn" onClick={onClose}>
            {t("Cancel")}
          </button>
          <button type="submit" className="text-btn primary" disabled={draft.title.trim() === "" || busy}>
            {task ? t("Save") : t("Add")}
          </button>
        </div>
      </form>
    </Modal>
  )
}

/** A team, to make or to change: its name, goal, project and members. */
export function TeamDialog({
  team,
  teams,
  employees,
  projects,
  onSaved,
  onDeleted,
  onClose,
}: {
  // null to make a new one.
  team: Team | null
  teams: Team[]
  employees: Employee[]
  projects: Project[]
  onSaved: (team: Team) => void
  onDeleted: (id: string) => void
  onClose: () => void
}) {
  const [name, setName] = useState(team?.name ?? "")
  const [goal, setGoal] = useState(team?.goal ?? "")
  const [projectId, setProjectId] = useState(team?.project_id ?? "")
  const [memberIds, setMemberIds] = useState<string[]>(team?.member_ids ?? [])
  const [error, setError] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const [asking, setAsking] = useState(false)

  const save = async () => {
    if (name.trim() === "" || busy) return
    setBusy(true)
    try {
      const attrs = { name, goal, project_id: projectId || null, member_ids: memberIds }
      onSaved(team ? await updateTeam(team.id, attrs) : await createTeam(attrs))
      onClose()
    } catch (err) {
      setError((err as Error).message)
      setBusy(false)
    }
  }

  return (
    <Modal title={team ? t("Team") : t("New team")} onClose={asking ? () => {} : onClose}>
      <form
        className="project-form"
        onSubmit={(ev) => {
          ev.preventDefault()
          void save()
        }}
      >
        <label>
          <span>{t("Name")}</span>
          <input value={name} autoFocus onChange={(ev) => setName(ev.target.value)} placeholder={t("e.g. Game team")} />
        </label>
        <label>
          <span>{t("Goal")}</span>
          <textarea rows={2} value={goal} onChange={(ev) => setGoal(ev.target.value)} placeholder={t("What the team is making, in a sentence. Every member is told.")} />
        </label>
        <label>
          <span>{t("Project")}</span>
          <select value={projectId} onChange={(ev) => setProjectId(ev.target.value)}>
            <option value="">{t("None")}</option>
            {projects.map((p) => (
              <option key={p.id} value={p.id}>
                {p.name}
              </option>
            ))}
          </select>
          <small>{t("Only a link from the team's page: which projects a member works on is set on the member.")}</small>
        </label>
        <div className="team-pick">
          <span>{t("Members")}</span>
          {employees.length === 0 && <small className="emp-dim">{t("No employees yet.")}</small>}
          {employees.map((e) => {
            const other = teams.find((x) => x.id !== team?.id && x.member_ids.includes(e.id))
            const on = memberIds.includes(e.id)
            return (
              <label key={e.id} className="team-pick-row">
                <input
                  type="checkbox"
                  checked={on}
                  onChange={() => setMemberIds((ids) => (on ? ids.filter((id) => id !== e.id) : [...ids, e.id]))}
                />
                <Avatar employee={e} size="sm" />
                <span className="team-pick-name">{e.name}</span>
                <span className="emp-dim team-pick-role">{other ? t("now in {team}: joining here leaves it", { team: other.name }) : e.role}</span>
              </label>
            )
          })}
        </div>

        {error && <div className="device-error">{error}</div>}
        <div className="confirm-actions">
          {team && (
            <button type="button" className="text-btn danger project-delete" onClick={() => setAsking(true)}>
              {t("Delete")}
            </button>
          )}
          <button type="button" className="text-btn" onClick={onClose}>
            {t("Cancel")}
          </button>
          <button type="submit" className="text-btn primary" disabled={name.trim() === "" || busy}>
            {team ? t("Save") : t("Create")}
          </button>
        </div>
      </form>
      {asking && team && (
        <Confirm
          title={t("Delete the team {name}?", { name: team.name })}
          detail={t(
            team.tasks.length === 1
              ? "The team and its {n} task. Its members stay, each on their own. This cannot be undone."
              : "The team and its {n} tasks. Its members stay, each on their own. This cannot be undone.",
            { n: team.tasks.length },
          )}
          onYes={async () => {
            await deleteTeam(team.id)
            onDeleted(team.id)
            onClose()
          }}
          onClose={() => setAsking(false)}
        />
      )}
    </Modal>
  )
}
