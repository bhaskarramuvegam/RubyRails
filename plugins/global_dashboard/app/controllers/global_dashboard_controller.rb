class GlobalDashboardController < ApplicationController
  menu_item :global_dashboard

  before_action :find_project_by_project_id
  before_action :authorize
  before_action :check_dashboard_access

  RECENT_LIMIT   = 15
  ASSIGNEE_LIMIT = 10

  def index
    @projects   = @project.self_and_descendants.to_a
    project_ids = @projects.map(&:id)

    issues      = Issue.visible.where(project_id: project_ids)
    open_issues = issues.open
    tbl         = Issue.table_name

    @total_count   = issues.count
    @open_count    = open_issues.count
    @closed_count  = @total_count - @open_count
    @overdue_count = open_issues.where("#{tbl}.due_date < ?", User.current.today).count
    @created_30    = issues.where("#{tbl}.created_on >= ?", 30.days.ago).count
    @closed_30     = issues.where("#{tbl}.closed_on >= ?", 30.days.ago).count
    @spent_hours   = TimeEntry.visible.where(project_id: project_ids).sum(:hours).to_f

    @by_status   = breakdown(issues, "#{tbl}.status_id",   IssueStatus.sorted.to_a)
    @by_tracker  = breakdown(issues, "#{tbl}.tracker_id",  Tracker.sorted.to_a)
    @by_priority = breakdown(issues, "#{tbl}.priority_id", IssuePriority.sorted.to_a.reverse)
    @by_project  = @projects.size > 1 ? breakdown(issues, "#{tbl}.project_id", @projects) : []
    @by_assignee = assignee_breakdown(open_issues, tbl)

    @recent_issues = issues.includes(:tracker, :status, :priority, :assigned_to, :project)
                           .order("#{tbl}.updated_on DESC")
                           .limit(RECENT_LIMIT)
                           .to_a
  end

  private

  def check_dashboard_access
    render_403 unless GlobalDashboard::Access.available?(@project, User.current)
  end

  # => [{ label:, total:, open: }] for records that have at least one issue
  def breakdown(scope, column, records)
    totals = scope.group(column).count
    opens  = scope.open.group(column).count
    records.select { |r| totals[r.id].to_i > 0 }.map do |r|
      { label: r.to_s, total: totals[r.id].to_i, open: opens[r.id].to_i }
    end
  end

  def assignee_breakdown(open_scope, tbl)
    counts = open_scope.group("#{tbl}.assigned_to_id").count
    top    = counts.sort_by { |_id, n| -n }.first(ASSIGNEE_LIMIT)
    names  = Principal.where(id: top.map(&:first).compact).index_by(&:id)
    top.map do |id, n|
      { label: id ? (names[id]&.name || "##{id}") : 'Unassigned', open: n }
    end
  end
end
