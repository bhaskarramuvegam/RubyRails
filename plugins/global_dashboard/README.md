# Global Dashboard (Redmine plugin)

Adds a **Global Dashboard** tab at the end of the project menu (after *Settings*) for
the **Surventis (External)** project and all of its sub-projects.

## Who sees the tab

The tab is shown only when **all** of these are true:

1. The plugin is enabled in its configuration.
2. The current project is the configured root project (default: the project
   named `Surventis (External)`) or one of its sub-projects.
3. The logged-in user is ticked in **Allowed users** — or is a Redmine
   administrator and *Always allow Redmine administrators* is on.

Opening the dashboard URL directly without meeting these rules returns 403.
The dashboard only counts tasks and time the user is already allowed to see.

## Install

1. Copy the `global_dashboard` folder into `redmine/plugins/`.
2. No database migration is needed.
3. Restart Redmine.

## Configure

*Administration → Plugins → Global Dashboard → Configure*

| Setting | Purpose |
|---|---|
| Enable Global Dashboard | Master on/off switch for the tab |
| Root project | Project whose tree gets the tab. Blank = auto-find `Surventis (External)` |
| Always allow Redmine administrators | Admins see the tab without being ticked |
| Allowed users | Users who can see and open the Dashboard |

## Dashboard contents

- Tiles: total / open / closed / overdue tasks, created and closed in the last
  30 days, total time logged (tiles link to the filtered task list).
- Breakdowns by status, tracker, priority, sub-project, and open tasks by
  assignee (top 10).
- The 15 most recently updated tasks.

URL: `/projects/<project-identifier>/global_dashboard`
