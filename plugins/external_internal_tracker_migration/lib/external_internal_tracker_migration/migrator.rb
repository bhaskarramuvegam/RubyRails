# Does the actual work for one internal -> external project pair.
#
# For every task of the internal project (filtered by the selected trackers):
#   * already related to a task in an external project -> SKIPPED (info log)
#   * otherwise -> create the task in the external project, copy the ticked
#     fields, and add a "Related to" relation from the internal task to it.
#     Creation + relation run in one transaction: if the relation cannot be
#     saved, the external task is rolled back too.
module ExternalInternalTrackerMigration
  class Migrator
    class Options
      ATTRS = [
        :standard_fields,      # ["description", "priority", ...]
        :custom_field_ids,     # [12, 15, ...]
        :tracker_ids,          # internal trackers to process ([] = all)
        :include_subprojects,  # also process sub-projects of the internal project
        :open_only,            # only open internal tasks
        :target_tracker_id,    # tracker of every new external task; 'same' = same tracker as the internal task
        :enable_custom_fields, # enable ticked custom fields on the external project/tracker if missing
        :dry_run,              # check everything, create nothing
        :notify,               # send e-mail notifications
        :limit                 # max tasks to create in this run (nil = no limit)
      ].freeze
      attr_accessor(*ATTRS)

      def initialize(attrs = {})
        attrs.each { |k, v| public_send("#{k}=", v) if ATTRS.include?(k.to_sym) }
      end

      def to_h
        ATTRS.each_with_object({}) { |a, h| h[a.to_s] = public_send(a) }
      end
    end

    # Tasks handled per step request. Small enough that one request never
    # gets near a web-server / proxy timeout.
    BATCH_SIZE = 20

    attr_reader :counts, :logger, :state

    def initialize(internal_project, external_project, options, user = User.current, logger = nil, state = nil)
      @internal = internal_project
      @external = external_project
      @options  = options
      @user     = user
      @logger   = logger
      @state    = state || {}
      @counts   = Hash.new(0)
      (@state['counts'] || {}).each { |k, v| @counts[k.to_sym] = v.to_i }
      @std      = Array(options.standard_fields) | ['subject']
      @cf_ids   = Array(options.custom_field_ids).map(&:to_i)
    end

    # ── Queries shared with the preview ───────────────────────────────────

    def source_project_ids
      @options.include_subprojects ? @internal.self_and_descendants.pluck(:id) : [@internal.id]
    end

    def source_scope
      scope = Issue.where(project_id: source_project_ids)
      scope = scope.where(tracker_id: @options.tracker_ids) if @options.tracker_ids.present?
      scope = scope.open if @options.open_only
      scope
    end

    # { internal_issue_id => [external_issue_id, ...] } for the given scope.
    def self.links_for(scope, external_project_ids)
      return {} if external_project_ids.blank?

      tbl           = Issue.table_name
      ext_issue_ids = Issue.where(project_id: external_project_ids).select("#{tbl}.id")
      src_ids       = scope.select("#{tbl}.id")
      links = Hash.new { |h, k| h[k] = [] }
      IssueRelation.where(issue_from_id: src_ids, issue_to_id: ext_issue_ids)
                   .pluck(:issue_from_id, :issue_to_id).each { |i, e| links[i] << e }
      IssueRelation.where(issue_to_id: src_ids, issue_from_id: ext_issue_ids)
                   .pluck(:issue_to_id, :issue_from_id).each { |i, e| links[i] << e }
      links
    end

    # ── Run: start, then one step per request until finished ──────────────

    # Creates the log folder and state file. Returns the run id.
    # Raises when the log folder cannot be created (nothing is done then).
    def self.start(internal, external, options, user, catalog)
      logger = RunLogger.create(internal, external)
      migrator = new(internal, external, options, user, logger)
      migrator.begin_run(Access.external_project_ids(catalog))
      logger.run_id
    ensure
      logger&.close
    end

    # Processes the next batch of the run. Returns the state hash,
    # :busy when another request is processing this run, or nil if unknown.
    def self.step(run_id, user)
      logger = RunLogger.open(run_id)
      return nil unless logger

      logger.with_lock do
        state = logger.read_state
        next state unless state && state['status'] == 'running'

        internal = Project.find_by(id: state['internal_id'])
        external = Project.find_by(id: state['external_id'])
        options  = Options.new(state['options'] || {})
        migrator = new(internal, external, options, user, logger, state)
        if internal.nil? || external.nil?
          logger.error('Internal or external project no longer exists.')
          migrator.end_run('aborted')
        else
          migrator.process_batch
        end
        migrator.state
      end
    ensure
      logger&.close
    end

    # Marks a running run as stopped by the user.
    def self.stop(run_id, user)
      logger = RunLogger.open(run_id)
      return nil unless logger

      logger.with_lock do
        state = logger.read_state
        next state unless state && state['status'] == 'running'

        migrator = new(Project.find_by(id: state['internal_id']), Project.find_by(id: state['external_id']),
                       Options.new(state['options'] || {}), user, logger, state)
        logger.warn("Run stopped by #{user.login} after #{state['processed']} of #{state['total']} task(s).")
        migrator.end_run('stopped')
        migrator.state
      end
    ensure
      logger&.close
    end

    def begin_run(external_project_ids)
      log_header
      total  = source_scope.count
      linked = self.class.links_for(source_scope, external_project_ids).size
      @logger.info("Tasks in scope   : #{total} (#{linked} already related to an external task, " \
                   "#{total - linked} to create)")
      @logger.warn('No internal task matches the selected project / trackers / status.') if total.zero?

      enable_custom_fields_on_external if @options.enable_custom_fields && !@options.dry_run

      @state = {
        'status'               => 'running',
        'internal_id'          => @internal.id,
        'external_id'          => @external.id,
        'user_id'              => @user.id,
        'options'              => @options.to_h,
        'external_project_ids' => external_project_ids,
        'last_id'              => 0,
        'processed'            => 0,
        'total'                => total,
        'counts'               => {},
        'started_at'           => Time.now.to_i
      }
      @logger.write_state(@state)
    end

    def process_batch
      tbl   = Issue.table_name
      batch = source_scope.where("#{tbl}.id > ?", @state['last_id'].to_i)
                          .includes(:tracker, :status, :priority, :author, :assigned_to, :category,
                                    :fixed_version, :project, :custom_values)
                          .reorder("#{tbl}.id ASC")
                          .limit(BATCH_SIZE).to_a
      return end_run('finished') if batch.empty?

      # Checked right before processing, so a task linked meanwhile (or by a
      # previous step) is never given a second external task.
      links   = self.class.links_for(Issue.where(id: batch.map(&:id)), @state['external_project_ids'])
      ext_map = Issue.where(id: links.values.flatten.uniq).includes(:project).index_by(&:id)
      limit_hit = false

      deliveries(@options.notify) do
        batch.each do |issue|
          if links.key?(issue.id)
            skip(issue, links[issue.id], ext_map)
          elsif @options.limit && (@counts[:created] + @counts[:would_create]) >= @options.limit.to_i
            limit_hit = true
            break
          else
            create_for(issue)
          end
          @state['last_id']   = issue.id
          @state['processed'] = @state['processed'].to_i + 1
        end
      end

      if limit_hit
        left = source_scope.where("#{tbl}.id > ?", @state['last_id'].to_i).count
        @counts[:not_processed] = left
        @logger.warn("Limit of #{@options.limit} reached: #{left} task(s) not checked, run again to continue.")
        end_run('finished')
      elsif batch.size < BATCH_SIZE
        end_run('finished')
      else
        save_state
      end
    rescue StandardError => e
      @logger.error("Run aborted: #{e.class}: #{e.message}\n#{Array(e.backtrace).first(10).join("\n")}")
      end_run('aborted')
    end

    def end_run(status)
      @state['status']      = status
      @state['finished_at'] = Time.now.to_i
      finish
      save_state
    end

    private

    def save_state
      @state['counts'] = @counts.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
      @logger.write_state(@state)
    end

    def skip(issue, external_ids, ext_map)
      @counts[:skipped] += 1
      text = external_ids.uniq.map do |id|
        ext = ext_map[id]
        ext ? "##{id} (#{ext.project.name})" : "##{id}"
      end.join(', ')
      @logger.info("SKIP     ##{issue.id} [#{issue.tracker.try(:name)}] \"#{issue.subject}\" " \
                   "already has external related task #{text}")
      @logger.result(issue, 'SKIPPED', external_ids.uniq.join(' '), nil, "Already related to #{text}")
    end

    def create_for(issue)
      warnings = []
      ext = build_external(issue, warnings)
      unless ext
        @counts[:failed] += 1
        msg = warnings.join('; ')
        @logger.error("FAIL     ##{issue.id} \"#{issue.subject}\": #{msg}")
        @logger.result(issue, 'FAILED', nil, @external.name, msg)
        return
      end

      warnings.each { |w| @logger.warn("         ##{issue.id}: #{w}") }

      if @options.dry_run
        if ext.valid?
          @counts[:would_create] += 1
          @logger.info("DRY-RUN  ##{issue.id} \"#{issue.subject}\" would create a #{ext.tracker.name} " \
                       "in #{@external.name} and relate it")
          @logger.result(issue, 'WOULD CREATE', nil, @external.name, warnings.join('; '))
        else
          fail_issue(issue, ext.errors.full_messages.join(', '), warnings)
        end
        return
      end

      Issue.transaction do
        ext.save!
        silence_journal(ext)
        silence_journal(issue)
        relation = IssueRelation.new(issue_from: issue, issue_to: ext,
                                     relation_type: IssueRelation::TYPE_RELATES)
        relation.save!
      end

      @counts[:created] += 1
      @logger.info("CREATE   ##{issue.id} \"#{issue.subject}\" -> external ##{ext.id} " \
                   "[#{ext.tracker.name}] in #{@external.name}, related")
      @logger.result(issue, 'CREATED', ext.id, @external.name, warnings.join('; '))
    rescue ActiveRecord::RecordInvalid => e
      fail_issue(issue, "#{e.record.class.name}: #{e.record.errors.full_messages.join(', ')}", warnings)
    rescue StandardError => e
      fail_issue(issue, "#{e.class}: #{e.message}", warnings)
    end

    def fail_issue(issue, message, warnings)
      @counts[:failed] += 1
      @logger.error("FAIL     ##{issue.id} \"#{issue.subject}\": #{message}")
      @logger.result(issue, 'FAILED', nil, @external.name, ([message] + warnings).join('; '))
    end

    # Builds (does not save) the external task. Returns nil when no tracker fits.
    def build_external(issue, warnings)
      tracker = target_tracker(issue.tracker)
      unless tracker
        name = same_tracker? ? issue.tracker.try(:name) : target_tracker_name
        warnings << "tracker \"#{name}\" is not enabled in #{@external.name} " \
                    '(project Settings > Issue tracking > Trackers)'
        return nil
      end

      ext = Issue.new
      ext.project = @external
      ext.tracker = tracker
      ext.author  = (copy?('author') && issue.author.is_a?(User)) ? issue.author : @user
      ext.subject = issue.subject

      ext.description     = issue.description     if copy?('description')
      ext.start_date      = issue.start_date      if copy?('start_date')
      ext.due_date        = issue.due_date        if copy?('due_date')
      ext.estimated_hours = issue.estimated_hours if copy?('estimated_hours')
      ext.is_private      = issue.is_private      if copy?('is_private')
      ext.priority        = issue.priority        if copy?('priority') && issue.priority
      if copy?('done_ratio') && Setting.issue_done_ratio != 'issue_status'
        ext.done_ratio = issue.done_ratio
      end

      copy_status(issue, ext, warnings)        if copy?('status')
      copy_assignee(issue, ext, warnings)      if copy?('assigned_to')
      copy_category(issue, ext, warnings)      if copy?('category')
      copy_version(issue, ext, warnings)       if copy?('fixed_version')
      copy_custom_fields(issue, ext, warnings) if @cf_ids.any?
      copy_watchers(issue, ext)                if copy?('watchers')
      copy_attachments(issue, ext)             if copy?('attachments')

      ext.notify = false if !@options.notify && ext.respond_to?(:notify=)
      ext
    end

    def copy?(key)
      @std.include?(key)
    end

    # 'same' (or nothing, for runs started by older versions) = keep the
    # internal task's tracker; otherwise the selected tracker, e.g.
    # "Customization (External)". nil when it is not enabled in the project.
    def same_tracker?
      @options.target_tracker_id.blank? || @options.target_tracker_id.to_s == 'same'
    end

    def target_tracker(source_tracker)
      trackers = @external.trackers.to_a
      if same_tracker?
        source_tracker && trackers.include?(source_tracker) ? source_tracker : nil
      else
        trackers.detect { |t| t.id == @options.target_tracker_id.to_i }
      end
    end

    def target_tracker_name
      return '(same tracker as the internal task)' if same_tracker?

      Tracker.find_by(id: @options.target_tracker_id.to_i).try(:name) || "##{@options.target_tracker_id}"
    end

    def copy_status(issue, ext, warnings)
      return unless issue.status
      if ext.tracker.issue_statuses.include?(issue.status)
        ext.status = issue.status
      else
        warnings << "status \"#{issue.status.name}\" not used by tracker #{ext.tracker.name}, default status kept"
      end
    end

    def copy_assignee(issue, ext, warnings)
      return unless issue.assigned_to
      if ext.assignable_users.include?(issue.assigned_to)
        ext.assigned_to = issue.assigned_to
      else
        warnings << "assignee \"#{issue.assigned_to.name}\" is not assignable in #{@external.name}, left empty"
      end
    end

    def copy_category(issue, ext, warnings)
      return unless issue.category
      category = @external.issue_categories.detect { |c| c.name.casecmp(issue.category.name).zero? }
      if category
        ext.category = category
      else
        warnings << "category \"#{issue.category.name}\" not found in #{@external.name}, left empty"
      end
    end

    def copy_version(issue, ext, warnings)
      return unless issue.fixed_version
      version = ext.assignable_versions.detect { |v| v.name.casecmp(issue.fixed_version.name).zero? }
      if version
        ext.fixed_version = version
      else
        warnings << "target version \"#{issue.fixed_version.name}\" not open/shared in #{@external.name}, left empty"
      end
    end

    def copy_custom_fields(issue, ext, warnings)
      available = ext.available_custom_fields.map(&:id)
      values = {}
      @cf_ids.each do |cf_id|
        cf = issue.available_custom_fields.detect { |f| f.id == cf_id }
        next unless cf

        value = issue.custom_field_value(cf)
        next if value.blank? || value == ['']

        if available.include?(cf_id)
          values[cf_id.to_s] = value
        else
          warnings << "custom field \"#{cf.name}\" is not enabled for #{ext.tracker.name} in #{@external.name}, value not copied"
        end
      end
      return if values.empty?

      ext.custom_field_values = values

      # A value that is invalid in the external project (e.g. a user that is
      # not a member there) is dropped instead of failing the whole task.
      ext.custom_field_values.each do |cfv|
        next unless values.key?(cfv.custom_field.id.to_s)

        errors = begin
          cfv.custom_field.validate_custom_value(cfv)
        rescue StandardError
          []
        end
        next if errors.blank?

        warnings << "custom field \"#{cfv.custom_field.name}\" value #{cfv.value.inspect} " \
                    "is invalid in #{@external.name} (#{Array(errors).join(', ')}), left empty"
        cfv.value = cfv.custom_field.multiple? ? [] : nil
      end
    end

    def copy_watchers(issue, ext)
      member_ids = @external.users.active.pluck(:id)
      ext.watcher_user_ids = issue.watcher_user_ids & member_ids
    end

    def copy_attachments(issue, ext)
      issue.attachments.each do |attachment|
        ext.attachments << attachment.copy(container: ext)
      end
    end

    # Creates the relation journals up front so their e-mails can be turned off.
    def silence_journal(issue)
      journal = issue.init_journal(@user)
      journal.notify = false if !@options.notify && journal.respond_to?(:notify=)
    end

    def deliveries(enabled, &block)
      if Mailer.respond_to?(:with_deliveries)
        Mailer.with_deliveries(enabled, &block)
      else
        yield
      end
    end

    # Only the external trackers this run can create tasks with.
    def enable_custom_fields_on_external
      ext_trackers = @external.trackers.to_a
      trackers =
        if same_tracker?
          wanted = @options.tracker_ids.present? ? Tracker.where(id: @options.tracker_ids).to_a : ext_trackers
          ext_trackers & wanted
        else
          [target_tracker(nil)].compact
        end
      IssueCustomField.where(id: @cf_ids).each do |cf|
        unless cf.is_for_all? || cf.projects.include?(@external)
          cf.projects << @external
          @logger.info("CONFIG   custom field \"#{cf.name}\" enabled on project #{@external.name}")
        end
        trackers.each do |tracker|
          next if cf.trackers.include?(tracker)

          cf.trackers << tracker
          @logger.info("CONFIG   custom field \"#{cf.name}\" enabled for tracker #{tracker.name}")
        end
      end
      @external.reload
    end

    def log_header
      cf_names = IssueCustomField.where(id: @cf_ids).pluck(:name)
      trackers = @options.tracker_ids.present? ? Tracker.where(id: @options.tracker_ids).pluck(:name) : ['(all)']
      @logger.info("Run started by #{@user.login} (#{@user.name})")
      @logger.info("Internal project : #{@internal.name} (#{@internal.identifier})" \
                   "#{' + sub-projects' if @options.include_subprojects}")
      @logger.info("External project : #{@external.name} (#{@external.identifier})")
      @logger.info("Internal trackers: #{trackers.join(', ')}#{' - open tasks only' if @options.open_only}")
      @logger.info("External tracker : #{target_tracker_name}")
      @logger.info("Standard fields  : #{@std.map { |k| FieldCatalog.label_for(k) }.join(', ')}")
      @logger.info("Custom fields    : #{cf_names.any? ? cf_names.join(', ') : '(none)'}")
      @logger.info("Mode             : #{@options.dry_run ? 'DRY RUN (nothing is saved)' : 'LIVE'}" \
                   ", notifications #{@options.notify ? 'on' : 'off'}" \
                   "#{", limit #{@options.limit}" if @options.limit}")
    end

    def finish
      started = Time.at(@state['started_at'].to_i)
      totals = [
        "Created            : #{@counts[:created]}",
        "Would create (dry) : #{@counts[:would_create]}",
        "Skipped (linked)   : #{@counts[:skipped]}",
        "Failed             : #{@counts[:failed]}",
        "Left (limit)       : #{@counts[:not_processed]}"
      ]
      @logger.info("Run #{@state['status']} after #{(Time.now - started).round(1)}s - " \
                   "created #{@counts[:created]}, would create #{@counts[:would_create]}, " \
                   "skipped #{@counts[:skipped]}, failed #{@counts[:failed]}")
      @logger.summary(<<~TXT)
        External/Internal Tracker Migration
        Run id           : #{@logger.run_id}
        Started          : #{started.strftime('%Y-%m-%d %H:%M:%S')}
        Finished         : #{Time.now.strftime('%Y-%m-%d %H:%M:%S')}
        User             : #{@user.login}
        Mode             : #{@options.dry_run ? 'DRY RUN' : 'LIVE'}
        Status           : #{@state['status'].to_s.upcase}#{' - see error.log' if @state['status'] == 'aborted'}
        Tasks checked    : #{@state['processed']} of #{@state['total']}
        Internal project : #{@internal.try(:name)} (#{@internal.try(:identifier)})
        External project : #{@external.try(:name)} (#{@external.try(:identifier)})
        External tracker : #{target_tracker_name}
        Standard fields  : #{@std.map { |k| FieldCatalog.label_for(k) }.join(', ')}
        Custom fields    : #{IssueCustomField.where(id: @cf_ids).pluck(:name).join(', ').presence || '(none)'}

        #{totals.join("\n")}
      TXT
    end
  end
end
