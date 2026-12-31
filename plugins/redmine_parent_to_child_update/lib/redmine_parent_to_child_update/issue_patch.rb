# Redmine Parent to Child Update - Issue Patch
# This module patches the Issue model to support parent-to-child field replication

module RedmineParentToChildUpdate
  # Used until the admin saves the matching setting; matched by name, case-insensitive.
  DEFAULT_AUTO_POPUP_TRACKERS = ['Change Request', 'User Story', 'Customer Feedback',
                                 'Internal Improvement', 'Bug'].freeze
  DEFAULT_DEV_TEST_TRACKERS   = ['User Story', 'Bug', 'Internal Improvement', 'Customer Feedback'].freeze

  # Tracker IDs (strings) whose newly created top-level issues auto-open the child popup.
  def self.auto_popup_tracker_ids
    tracker_ids_setting('auto_popup_tracker_ids', DEFAULT_AUTO_POPUP_TRACKERS)
  end

  # Tracker IDs (strings) whose issues show the "Auto create Dev & Test tasks" button.
  def self.dev_test_tracker_ids
    tracker_ids_setting('dev_test_tracker_ids', DEFAULT_DEV_TEST_TRACKERS)
  end

  def self.tracker_ids_setting(key, default_names)
    stored = (Setting.plugin_redmine_parent_to_child_update || {})[key] rescue nil
    return Array(stored).map(&:to_s).reject(&:blank?) unless stored.nil?

    defaults = default_names.map(&:downcase)
    Tracker.all.select { |t| defaults.include?(t.name.to_s.downcase) }.map { |t| t.id.to_s }
  end

  # Parent issue name in the Create Child popup ("Create a child tracker under <name>"), styled from
  # Settings → General. Only these sizes and fonts are ever written into the page.
  PARENT_NAME_DEFAULT_COLOR = '#15803d'.freeze
  PARENT_NAME_SIZES = [10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24].freeze
  PARENT_NAME_FONTS = {
    'Arial'           => 'Arial, Helvetica, sans-serif',
    'Calibri'         => 'Calibri, Carlito, sans-serif',
    'Courier New'     => "'Courier New', Courier, monospace",
    'Georgia'         => 'Georgia, serif',
    'Segoe UI'        => "'Segoe UI', Tahoma, sans-serif",
    'Tahoma'          => 'Tahoma, Geneva, sans-serif',
    'Times New Roman' => "'Times New Roman', Times, serif",
    'Trebuchet MS'    => "'Trebuchet MS', Helvetica, sans-serif",
    'Verdana'         => 'Verdana, Geneva, sans-serif'
  }.freeze

  # CSS declarations for that name. Missing or invalid settings fall back to the defaults: green,
  # not bold, not italic, and the popup's own size and font.
  def self.parent_name_css(cfg)
    cfg ||= {}
    color = cfg['popup_parent_name_color'].to_s
    color = PARENT_NAME_DEFAULT_COLOR unless color.match?(/\A#[0-9a-fA-F]{6}\z/)
    css = +"color:#{color};"
    css << "font-weight:#{cfg['popup_parent_name_bold'].to_s == '1' ? 700 : 400};"
    css << "font-style:#{cfg['popup_parent_name_italic'].to_s == '1' ? 'italic' : 'normal'};"
    size = cfg['popup_parent_name_size'].to_s
    css << "font-size:#{size}px;" if PARENT_NAME_SIZES.map(&:to_s).include?(size)
    font = PARENT_NAME_FONTS[cfg['popup_parent_name_font'].to_s]
    css << "font-family:#{font};" if font
    css
  end

  # "Auto create Dev & Test tasks": the user ticks which Tasks to create under the parent, one per
  # Task Category value. Shared by the issue page (checkbox popup, button state) and
  # ChildIssuesController (creation).
  module DevTest
    TRACKER_NAME   = 'Task'
    CATEGORY_FIELD = 'Task Category'
    # [Task Category, name in the popup and messages, Task Category option names that count as it,
    #  subject prefix of the created Task: "Dev - <parent subject>"]
    TASKS = [
      ['A&D',         'A&D Task',         ['A&D', 'Analysis & Design', 'Analysis and Design'], 'A&D'],
      ['Development', 'Development Task', ['Development'],                                     'Dev'],
      ['Testing',     'Testing Task',     ['Testing'],                                         'Testing']
    ].freeze

    def self.categories
      TASKS.map(&:first)
    end

    def self.task_tracker(project)
      project.trackers.detect { |t| t.name.to_s.strip.casecmp?(TRACKER_NAME) }
    end

    def self.category_field(task_tracker, project)
      task_tracker.custom_fields.where(type: 'IssueCustomField').detect do |cf|
        cf.name.to_s.strip.casecmp?(CATEGORY_FIELD) && (cf.is_for_all? || cf.project_ids.include?(project.id))
      end
    end

    # { 'A&D' => stored value, 'Development' => ..., 'Testing' => ... }; a value is nil when the
    # field has no option for that category.
    def self.category_values(cf)
      TASKS.map { |category, _, names| [category, category_value(cf, category, names)] }.to_h
    end

    # The value stored for a category: the matching list option, the enumeration id, or the
    # category itself for a text field. Matching ignores case and spaces ("A & D" = "A&D").
    def self.category_value(cf, category, names)
      wanted = names.map { |n| squash(n) }
      case cf.field_format
      when 'list'
        Array(cf.possible_values).map(&:to_s).detect { |v| wanted.include?(squash(v)) }
      when 'enumeration'
        cf.enumerations.active.detect { |e| wanted.include?(squash(e.name)) }&.id&.to_s
      else
        category
      end
    end

    def self.squash(name)
      name.to_s.downcase.gsub(/\s+/, '')
    end

    # Ids of the Tasks already under parent, per category, e.g. { 'Development' => 97678 }.
    # Any Task with that Task Category counts, whatever its status and however it was created.
    # The oldest one is reported.
    def self.existing_task_ids(parent, task_tracker, cf, category_values)
      task_ids = Issue.where(parent_id: parent.id, tracker_id: task_tracker.id).order(:id).pluck(:id)
      return {} if task_ids.empty?

      rows = CustomValue.where(customized_type: 'Issue', customized_id: task_ids, custom_field_id: cf.id)
                        .order(:customized_id).pluck(:customized_id, :value)
      found = {}
      category_values.each do |category, value|
        next if value.blank?
        row = rows.detect { |_, stored| stored.to_s.strip.casecmp?(value.to_s.strip) }
        found[category] = row.first if row
      end
      found
    end

    # For the issue page: every task, with ok: false when the Task Category field has no option
    # for it, and (when with_existing) the tasks parent already has. When the Task tracker or the
    # field can't be found, every task shows as ok and the server says what is missing on use.
    def self.page_state(parent, with_existing)
      tracker = task_tracker(parent.project)
      cf      = tracker && category_field(tracker, parent.project)
      values  = cf ? category_values(cf) : {}
      {
        tasks:    TASKS.map { |category, label, _| { c: category, n: label, ok: cf.nil? || !values[category].nil? } },
        existing: cf && with_existing ? existing_task_ids(parent, tracker, cf, values) : {}
      }
    end

    def self.default_page_state
      { tasks: TASKS.map { |category, label, _| { c: category, n: label, ok: true } }, existing: {} }
    end
  end

  module IssuePatch
    def self.included(base)
      base.send(:include, InstanceMethods)
      base.class_eval do
        # Store whether this is a child creation and parent reference
        attr_accessor :parent_to_replicate
        attr_accessor :replicate_parent_fields
      end
    end

    module InstanceMethods
      # Check if plugin is enabled.
      # Defaults to enabled — only disabled when the admin explicitly sets 'enabled' to '0'.
      # This handles fresh installs where the settings row may not exist in the DB yet.
      def parent_child_update_enabled?
        s = Setting.plugin_redmine_parent_to_child_update
        s.nil? || s['enabled'] != '0'
      end

      # Get enabled parent issue types
      def parent_issue_types
        types = Setting.plugin_redmine_parent_to_child_update['parent_issue_types']
        types ||= 'Change Request,CR,Bug,Feature,Task,Support'
        types.split(',').map(&:strip)
      end

      # Replicate parent fields to child using configured fields and required-field append
      def replicate_fields_from_parent(parent_issue)
        return unless parent_child_update_enabled?
        return unless parent_issue

        debug_logging = Setting.plugin_redmine_parent_to_child_update['enable_logging'] == '1'
        fields = replicated_field_keys

        Rails.logger.info("Parent to Child: Replicating fields from parent issue ##{parent_issue.id} to child") if debug_logging

        fields.each do |field|
          begin
            case field
            when 'priority'
              self.priority_id = parent_issue.priority_id
            when 'assigned_to'
              self.assigned_to_id = parent_issue.assigned_to_id
            when 'category'
              self.category_id = parent_issue.category_id
            when 'fixed_version'
              self.fixed_version_id = parent_issue.fixed_version_id
            when 'description'
              next
            when 'due_date'
              self.due_date = parent_issue.due_date
            when 'start_date'
              self.start_date = parent_issue.start_date
            when 'estimated_hours'
              self.estimated_hours = parent_issue.estimated_hours
            when 'custom_fields'
              copy_custom_values_from_parent(parent_issue, debug_logging)
            when 'author'
              self.author_id = parent_issue.author_id
            when 'subject'
              self.subject = parent_issue.subject
            end
            Rails.logger.info("  Replicated field #{field}") if debug_logging
          rescue => e
            Rails.logger.warn("Error replicating field #{field}: #{e.message}") if debug_logging
          end
        end

        append_required_custom_fields(parent_issue, debug_logging) if append_required_fields?

        Rails.logger.info("Parent to Child: Field replication completed for child issue") if debug_logging
      end

      def replicated_field_keys
        default_fields = %w[priority assigned_to category fixed_version description due_date start_date estimated_hours custom_fields author]
        raw = Setting.plugin_redmine_parent_to_child_update['replicated_fields']
        keys = raw.to_s.split(',').map(&:strip).reject(&:blank?).map(&:downcase)
        keys.empty? ? default_fields : keys
      end

      def append_required_fields?
        Setting.plugin_redmine_parent_to_child_update['append_required_fields'] == '1'
      end

      def copy_custom_values_from_parent(parent_issue, debug_logging)
        return unless parent_issue.respond_to?(:custom_values) && parent_issue.custom_values.present?

        # Only copy fields that are applicable to the child's tracker+project,
        # and skip list/enumeration fields whose value is not in the allowed set.
        child_cf_ids = self.available_custom_fields.map(&:id).to_set rescue Set.new

        parent_issue.custom_values.each do |parent_cv|
          custom_field_id = parent_cv.custom_field_id
          value = parent_cv.value
          next unless custom_field_id.present?
          next if value.blank?
          # Skip if this field is not applicable to the child tracker
          next unless child_cf_ids.include?(custom_field_id)

          begin
            cf = IssueCustomField.find_by(id: custom_field_id)
            next unless cf
            # Skip fields whose allowed values are context-dependent (list, enumeration, user,
            # version). These are shown in the popup for the user to fill in explicitly.
            # Copying them risks "not included in the list" validation errors on save.
            next if %w[list enumeration user version].include?(cf.field_format)

            if self.new_record?
              child_cv = self.custom_values.build
              child_cv.custom_field_id = custom_field_id
              child_cv.value = value
            else
              self.custom_field_value(custom_field_id, value) if self.respond_to?('custom_field_value')
            end
            Rails.logger.info("  Copied custom field ID #{custom_field_id}: #{value}") if debug_logging
          rescue => e
            Rails.logger.warn("Error copying custom field #{custom_field_id}: #{e.message}") if debug_logging
          end
        end
      end

      def append_required_custom_fields(parent_issue, debug_logging)
        return unless respond_to?(:custom_fields) && self.custom_fields.present?

        # Iterate over the child's custom fields and append required ones from parent
        self.custom_fields.each do |cf|
          next unless cf.respond_to?(:is_required) ? cf.is_required : cf.required?
          # Skip context-dependent field types — their valid values depend on project/tracker
          # membership and can't be safely guessed here. The popup shows them for user input.
          next if %w[list enumeration user version].include?(cf.field_format)
          value = parent_issue.custom_field_value(cf.id)
          value = cf.default_value if value.nil?
          value = '' if value.nil?

          begin
            if self.new_record?
              # For new records, build custom_values association directly
              child_cv = self.custom_values.find { |cv| cv.custom_field_id == cf.id }
              if child_cv.nil?
                child_cv = self.custom_values.build
                child_cv.custom_field_id = cf.id
              end
              child_cv.value = value
            else
              # For existing records, use the setter
              self.custom_field_value(cf.id, value) if self.respond_to?('custom_field_value')
            end
            Rails.logger.info("  Appended required custom field #{cf.name}: #{value}") if debug_logging
          rescue => e
            Rails.logger.warn("Error appending required custom field #{cf.name}: #{e.message}") if debug_logging
          end
        end
      end

      # Tracker names that trigger the primary child-creation popup.
      # Reads from plugin settings; falls back to the hard-coded default list.
      def popup_parent_tracker_names
        ['Change Request', 'User Story']
      end

      # Check if this issue should trigger the primary child creation popup
      def should_show_child_popup?
        return false unless parent_child_update_enabled?
        return false if parent_id.present? # This is already a child
        return false unless new_record?    # Only on creation
        return false unless tracker

        popup_parent_tracker_names.any? { |name| name.casecmp?(tracker.name) }
      end

      # Check if this issue should trigger the additional-task-only popup
      # (fires for any non-primary-popup tracker that has dev/test tasks or additional children configured)
      def should_show_additional_child_popup?
        return false unless parent_child_update_enabled?
        return false if parent_id.present?
        return false unless new_record?
        return false unless tracker
        # Don't show for trackers that already get the primary popup
        return false if popup_parent_tracker_names.any? { |name| name.casecmp?(tracker.name) }

        create_dev_test_tasks? || additional_child_trackers.any?
      end

      # Get available issue types for child creation
      def available_child_trackers
        return [] unless project

        # If the admin has explicitly configured the same tracker as a child option,
        # allow it. Otherwise exclude the parent's own tracker (default behaviour).
        cfg = Setting.plugin_redmine_parent_to_child_update rescue {}
        child_filter = (cfg['popup_child_trackers_by_parent'] || {})[tracker&.id.to_s].to_s
                         .split(',').map(&:strip).map(&:downcase).reject(&:empty?)
        same_tracker_allowed = child_filter.any? { |n| n == tracker&.name.to_s.downcase }

        project.trackers.select { |t|
          t.id != tracker&.id || same_tracker_allowed
        }
      end

      def create_additional_children_enabled?
        Setting.plugin_redmine_parent_to_child_update['create_additional_children'] == '1'
      end

      def create_dev_test_tasks?
        Setting.plugin_redmine_parent_to_child_update['create_dev_test_tasks'] == '1'
      end

      def additional_child_tracker_names
        raw = Setting.plugin_redmine_parent_to_child_update['additional_child_trackers']
        raw.to_s.split(',').map(&:strip).reject(&:blank?)
      end

      def additional_child_trackers
        return [] unless project && create_additional_children_enabled?

        allowed_names = additional_child_tracker_names
        return [] if allowed_names.empty?

        project.trackers.select { |t| allowed_names.include?(t.name) }
      end
    end
  end
end
