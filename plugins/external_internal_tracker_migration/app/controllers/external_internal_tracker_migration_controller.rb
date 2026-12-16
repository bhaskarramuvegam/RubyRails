require 'csv'

class ExternalInternalTrackerMigrationController < ApplicationController
  menu_item :external_internal_tracker_migration

  before_action :require_login
  before_action :check_tool_access

  RESULT_ROWS_SHOWN = 1000
  LOG_LINES_SHOWN   = 15
  LOG_TEXT_MAX_BYTES = 1_000_000

  Access       = ExternalInternalTrackerMigration::Access
  FieldCatalog = ExternalInternalTrackerMigration::FieldCatalog
  RunLogger    = ExternalInternalTrackerMigration::RunLogger
  Migrator     = ExternalInternalTrackerMigration::Migrator

  # Tool page: project pair + scope + fields.
  def index
    @catalog       = Access.catalog
    @cross_project = Setting.cross_project_issue_relations?
    @recent_runs   = RunLogger.runs.first(30)
    @log_problem   = Access.log_root_problem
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

    default_tracker = Access.external_tracker
    render json: {
      default_tracker: {
        name:    Access.external_tracker_name,
        id:      default_tracker.try(:id),
        enabled: !!(default_tracker && ext_trackers.include?(default_tracker))
      },
      internal:        { id: internal.id, name: internal.name },
      external:        { id: external.id, name: external.name },
      trackers:        trackers,
      external_trackers: ext_trackers.map { |t| { id: t.id, name: t.name } },
      standard_fields: FieldCatalog.standard_fields,
      custom_fields:   FieldCatalog.custom_fields(internal, external)
    }
  end

  # Starts a run. With ajax=1 (tool page) it answers JSON and the Logs tab
  # drives the run; otherwise it redirects to the run page.
  def run
    catalog = Access.catalog
    error   = Access.pair_error(params[:internal_id], params[:external_id], User.current, catalog)
    return run_failed(error) if error

    if (problem = Access.log_root_problem)
      return run_failed("The log folder is not writable, so nothing was done. #{problem} " \
                        'Clear "Log folder" in the plugin configuration to use the default folder, ' \
                        'or give the Redmine user write access to it.')
    end

    options = build_options(
      tracker_ids: Array(params[:tracker_ids]).reject(&:blank?).map(&:to_i)
    )
    return run_failed('Select at least one internal tracker to process.') if options.tracker_ids.empty?
    if options.target_tracker_id.blank?
      return run_failed('Select the tracker for the external tasks.')
    end
    if options.target_tracker_id != 'same'
      target  = Tracker.find_by(id: options.target_tracker_id.to_i)
      ext_prj = Project.find(params[:external_id])
      unless target && ext_prj.trackers.include?(target)
        return run_failed("Tracker \"#{target.try(:name) || options.target_tracker_id}\" is not enabled in #{ext_prj.name}. " \
                          'Enable it in that project (Settings > Issue tracking > Trackers) or pick another tracker.')
      end
    end
    if !options.dry_run && !Setting.cross_project_issue_relations?
      return run_failed('Cross-project task relations are disabled (Administration » Settings » Issue tracking). ' \
                        'Enable them before a live run.')
    end

    internal = Project.find(params[:internal_id])
    external = Project.find(params[:external_id])
    begin
      run_id = Migrator.start(internal, external, options, User.current, catalog)
    rescue StandardError => e
      Rails.logger.error("[tracker_migration] start failed: #{e.class}: #{e.message}\n#{Array(e.backtrace).first(10).join("\n")}")
      return run_failed("#{e.message} (log folder: #{Access.log_root}). Nothing was done.")
    end

    if ajax?
      render json: { run_id: run_id, status: 'running', dry_run: options.dry_run,
                     url: tracker_migration_log_path(run_id: run_id) }
    else
      redirect_to tracker_migration_log_path(run_id: run_id)
    end
  end

  # GET, JSON: text of one log file from byte +offset+ on, for the Logs tab.
  def log_text
    dir = RunLogger.path_for(params[:run_id])
    return render(json: { error: 'Unknown run.' }, status: 404) unless dir

    path  = File.join(dir, params[:file])
    state = RunLogger.read_state_file(dir) || {}
    base  = { status: state['status'] || 'finished', processed: state['processed'].to_i,
              total: state['total'].to_i, counts: state['counts'] || {}, dry_run: state['options'].to_h['dry_run'] }
    return render(json: base.merge(content: '', offset: 0, size: 0, missing: true)) unless File.exist?(path)

    size   = File.size(path)
    offset = params[:offset].to_i
    offset = 0 if offset > size || offset < 0
    truncated = false
    if offset.zero? && size > LOG_TEXT_MAX_BYTES
      offset    = size - LOG_TEXT_MAX_BYTES
      truncated = true
    end
    content = File.open(path, 'rb') { |f| f.seek(offset); f.read(size - offset) }.to_s
    content = content.force_encoding('UTF-8').scrub('?')
    content = content.sub(/\A[^\n]*\n/, '') if truncated # start at a full line

    render json: base.merge(content: content, offset: size, size: size, truncated: truncated)
  end

  # POST, JSON: processes the next batch of a running run.
  def step
    return unless find_run_state

    result = Migrator.step(params[:run_id], User.current)
    render json: progress_json(result)
  rescue StandardError => e
    Rails.logger.error("[tracker_migration] step failed: #{e.class}: #{e.message}\n#{Array(e.backtrace).first(10).join("\n")}")
    render json: { status: 'error', message: "#{e.class}: #{e.message}" }, status: 500
  end

  # POST, JSON: stops a running run (already created tasks stay).
  def stop
    return unless find_run_state

    render json: progress_json(Migrator.stop(params[:run_id], User.current))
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
    @state  = RunLogger.read_state_file(dir)
    @log_tail = RunLogger.tail(File.join(dir, 'info.log'), LOG_LINES_SHOWN)
  end

  def download_log
    path = RunLogger.path_for(params[:run_id], params[:file])
    return render_404 unless path

    type = params[:file].end_with?('.csv') ? 'text/csv' : 'text/plain'
    send_file path, filename: "#{params[:run_id]}_#{params[:file]}", type: type, disposition: 'attachment'
  end

  private

  def ajax?
    params[:ajax].to_s == '1'
  end

  def run_failed(message)
    if ajax?
      render json: { error: message }, status: 422
    else
      flash[:error] = message
      redirect_to tracker_migration_path
    end
  end

  # Loads the run's state for step/stop; renders an error and returns nil
  # when the run is unknown or belongs to another (non-admin) user.
  def find_run_state
    dir   = RunLogger.path_for(params[:run_id])
    state = dir && RunLogger.read_state_file(dir)
    unless state
      render json: { status: 'error', message: 'Unknown run.' }, status: 404
      return nil
    end
    unless User.current.admin? || state['user_id'].to_i == User.current.id
      render json: { status: 'error', message: 'This run was started by another user.' }, status: 403
      return nil
    end
    state
  end

  def progress_json(result)
    return { status: 'busy' } if result == :busy
    return { status: 'error', message: 'Unknown run.' } unless result.is_a?(Hash)

    dir = RunLogger.path_for(params[:run_id])
    {
      status:    result['status'],
      processed: result['processed'].to_i,
      total:     result['total'].to_i,
      counts:    result['counts'] || {},
      lines:     RunLogger.tail(dir && File.join(dir, 'info.log'), LOG_LINES_SHOWN)
    }
  end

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
      target_tracker_id:    params[:target_tracker_id].to_s.strip.presence,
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
