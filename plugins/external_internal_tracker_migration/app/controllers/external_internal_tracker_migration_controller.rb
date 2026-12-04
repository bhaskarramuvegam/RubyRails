require 'csv'

class ExternalInternalTrackerMigrationController < ApplicationController
  menu_item :external_internal_tracker_migration

  before_action :require_login
  before_action :check_tool_access

  RESULT_ROWS_SHOWN = 1000

  Access       = ExternalInternalTrackerMigration::Access
  FieldCatalog = ExternalInternalTrackerMigration::FieldCatalog
  RunLogger    = ExternalInternalTrackerMigration::RunLogger
  Migrator     = ExternalInternalTrackerMigration::Migrator

  # Tool page: project pair + scope + fields.
  def index
    @catalog       = Access.catalog
    @cross_project = Setting.cross_project_issue_relations?
    @recent_runs   = RunLogger.runs.first(5)
  end

  # JSON for the selected pair: trackers with counts, fields, external trackers.
  def preview
    catalog = Access.catalog
    error   = Access.pair_error(params[:internal_id], params[:external_id], User.current, catalog)
    return render(json: { error: error }, status: 422) if error

    internal = Project.find(params[:internal_id])
    external = Project.find(params[:external_id])
    migrator = Migrator.new(internal, external, build_options(tracker_ids: []), User.current, catalog)
    scope    = migrator.source_scope
    links    = Migrator.links_for(scope, Access.external_project_ids(catalog))

    tracker_col = "#{Issue.table_name}.tracker_id"
    totals     = scope.group(tracker_col).count
    linked     = links.empty? ? {} : scope.where(id: links.keys).group(tracker_col).count
    ext_trackers = external.trackers.to_a

    trackers = Tracker.sorted.to_a.select { |t| totals[t.id].to_i > 0 || internal.trackers.include?(t) }.map do |t|
      total = totals[t.id].to_i
      {
        id:         t.id,
        name:       t.name,
        total:      total,
        linked:     linked[t.id].to_i,
        missing:    total - linked[t.id].to_i,
        in_external: ext_trackers.include?(t)
      }
    end

    render json: {
      internal:        { id: internal.id, name: internal.name },
      external:        { id: external.id, name: external.name },
      trackers:        trackers,
      external_trackers: ext_trackers.map { |t| { id: t.id, name: t.name } },
      standard_fields: FieldCatalog.standard_fields,
      custom_fields:   FieldCatalog.custom_fields(internal, external)
    }
  end

  def run
    catalog = Access.catalog
    error   = Access.pair_error(params[:internal_id], params[:external_id], User.current, catalog)
    if error
      flash[:error] = error
      return redirect_to(tracker_migration_path)
    end

    options = build_options(
      tracker_ids: Array(params[:tracker_ids]).reject(&:blank?).map(&:to_i)
    )
    if options.tracker_ids.empty?
      flash[:error] = 'Select at least one internal tracker to process.'
      return redirect_to(tracker_migration_path)
    end
    if !options.dry_run && !Setting.cross_project_issue_relations?
      flash[:error] = 'Cross-project task relations are disabled (Administration » Settings » Issue tracking). ' \
                      'Enable them before a live run.'
      return redirect_to(tracker_migration_path)
    end

    internal = Project.find(params[:internal_id])
    external = Project.find(params[:external_id])
    migrator = Migrator.new(internal, external, options, User.current, catalog).run

    if migrator.run_id
      if migrator.counts[:aborted] > 0
        flash[:error] = 'The run stopped with an error, see error.log.'
      else
        flash[:notice] = options.dry_run ? 'Dry run finished. Nothing was created.' : 'Migration finished.'
      end
      redirect_to tracker_migration_log_path(run_id: migrator.run_id)
    else
      flash[:error] = "Could not create the log folder in #{Access.log_root}. Nothing was done."
      redirect_to tracker_migration_path
    end
  end

  def logs
    @runs = RunLogger.runs
  end

  def show_log
    @run_id = params[:run_id]
    dir = RunLogger.path_for(@run_id)
    return render_404 unless dir

    @summary = read_file(dir, 'summary.txt')
    @files   = RunLogger::FILES.select { |f| File.exist?(File.join(dir, f)) }
    @rows    = []
    @row_count = 0
    @counts    = Hash.new(0)
    csv_path = File.join(dir, 'results.csv')
    if File.exist?(csv_path)
      CSV.foreach(csv_path, headers: true) do |row|
        @row_count += 1
        @counts[row['Action']] += 1
        @rows << row.to_h if @rows.size < RESULT_ROWS_SHOWN
      end
    end
    @errors = read_file(dir, 'error.log')
  end

  def download_log
    path = RunLogger.path_for(params[:run_id], params[:file])
    return render_404 unless path

    type = params[:file].end_with?('.csv') ? 'text/csv' : 'text/plain'
    send_file path, filename: "#{params[:run_id]}_#{params[:file]}", type: type, disposition: 'attachment'
  end

  private

  def check_tool_access
    render_403 unless Access.available?(User.current)
  end

  def build_options(overrides = {})
    limit = params[:limit].to_s.strip
    Migrator::Options.new({
      standard_fields:      Array(params[:standard_fields]).map(&:to_s) & FieldCatalog.standard_keys,
      custom_field_ids:     Array(params[:custom_field_ids]).reject(&:blank?).map(&:to_i),
      include_subprojects:  params[:include_subprojects].to_s == '1',
      open_only:            params[:open_only].to_s == '1',
      fallback_tracker_id:  params[:fallback_tracker_id].presence,
      enable_custom_fields: params[:enable_custom_fields].to_s == '1',
      # A live run must be asked for explicitly; anything else is a dry run.
      dry_run:              params[:mode].to_s != 'live',
      notify:               params[:notify].to_s == '1',
      limit:                limit =~ /\A\d+\z/ && limit.to_i > 0 ? limit.to_i : nil
    }.merge(overrides))
  end

  def read_file(dir, name)
    path = File.join(dir, name)
    File.exist?(path) ? File.read(path, encoding: 'UTF-8') : nil
  end
end
