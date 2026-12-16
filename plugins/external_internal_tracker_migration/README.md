# External/Internal Tracker Migration (Redmine plugin)

Every task in an **internal** Surventis / BASF project should have a
*Related to* task in the matching **external** project. This tool finds the
internal tasks that do not have one yet, creates the external task and adds the
relation.

Open it from the top menu: **Tracker Migration** (`/tracker_migration`).

## What one run does

1. You pick **one pair**: an internal project (left) and an external project
   (right). Only projects of the configured customers (default **Surventis**,
   **BASF**) are listed, and both projects must belong to the same customer.
   The server checks this again, so other projects cannot be used even with a
   hand-made request.
2. You pick the internal trackers to check (with counts: tasks / already
   related / to create), and optionally sub-projects and *open tasks only*.
3. You tick the **standard fields** and **custom fields** whose values are
   copied from the internal task into the new external task.
4. For each internal task:
   * already related (any relation type) to a task in any external project →
     **SKIPPED**, noted in `info.log`;
   * otherwise → the external task is created in the selected external project
     with the tracker **Customization (External)** (configurable; the tool page
     can also pick another tracker or "same tracker as the internal task"), the ticked field
     values are copied, and a **Related to** relation is added between the two.
     Creation and relation are one transaction: if the relation fails, the
     external task is rolled back.

**Dry run** (the default) runs every check and writes the logs, but creates
nothing. Use it first.

### Field copy rules

| Field | Rule |
|---|---|
| Subject | Always copied (required) |
| Status | Kept only if the external tracker uses that status, otherwise default status |
| Assignee | Kept only if assignable in the external project |
| Category / Target version | Matched by name in the external project, otherwise empty |
| Author | Unticked = the user running the tool |
| Watchers | Only users who are members of the external project |
| Attachments | Attachment records are copied, files on disk are shared |
| Custom fields | Copied when the field is enabled for the external project + tracker. An invalid value there (e.g. a user who is not a member) is left empty |

Every value that could not be copied is written as a `WARN` line in `info.log`
and in the *Message* column of `results.csv`. Optionally the tool can enable the
ticked custom fields on the external project/trackers first (this changes the
custom field configuration and is logged as `CONFIG`).

## Logs

Each run writes its own folder:

```
<log folder>/<YYYYMMDD_HHMMSS>_<internal-identifier>_to_<external-identifier>/
  summary.txt   settings of the run and totals
  info.log      every event: CREATE, SKIP, DRY-RUN, WARN, CONFIG, FAIL
  error.log     failures only
  results.csv   one row per internal task (action, external task, message)
```

Default log folder: `<redmine>/log/external_internal_tracker_migration`. The runs
can also be opened and downloaded from **Tracker Migration → Previous runs / logs**.

## Install

1. Copy the `external_internal_tracker_migration` folder into `redmine/plugins/`.
2. No database migration is needed.
3. Restart Redmine.
4. *Administration → Settings → Issue tracking*: tick **Allow cross-project
   issue relations** (a live run is blocked without it).

## Configure

*Administration → Plugins → External/Internal Tracker Migration → Configure*

| Setting | Purpose |
|---|---|
| Enable Tracker Migration | Master on/off switch |
| Log folder | Where run folders are written (must be writable by Redmine) |
| Tracker for new external tasks | Tracker every created external task gets. Default `Customization (External)`; it must be enabled in the external projects |
| Customers | Keywords; a project (or a parent) whose name contains one is in scope |
| **Configure projects** (button) | Popup with *Internal projects* (left) and *External projects* (right). Type part of a name and pick from the suggestions; only customer projects are suggested and a project can be on one side only. Click **Done**, then **Apply** to save |
| **Migrate** (button) | Opens the tool with the saved projects |
| Automatic detection | Used only when no project is configured: marker word such as `Internal` / `External` in the project or parent name |
| Always allow administrators | Admins can use the tool |
| Allowed users | Other users who can use it; they also need *Add issues* on the external project and *Manage issue relations* on the internal project |

The settings page shows which projects are currently resolved as internal and
external, so you can check the naming before a run.

## Notes

* The tool page has two tabs: **Migration** (the form) and **Logs**. After
  **Run** the page switches to **Logs** and processes the tasks in batches of 20
  (one short request each). The Logs tab shows the progress bar, live counters
  and the log text as it is written (`info.log`, `error.log`, `summary.txt`,
  coloured by level, with a line filter, auto-scroll and download links). The
  *Run* list in the Logs tab opens any earlier run.
* Keep the page open while a run is in progress; if it is closed, select the
  run again in the Logs tab and click **Continue run**. **Stop run** ends it
  early (tasks already created stay). Progress is kept in `state.json` in the
  run folder.
* *Create at most N tasks* limits one run; run again to continue, because
  already-related tasks are skipped.
* E-mail notifications are off unless *Send e-mail notifications* is ticked.
* The parent task is not copied.
