# The fields the user can tick in the tool. Standard fields are fixed;
# custom fields are read live from Redmine (IssueCustomField).
module ExternalInternalTrackerMigration
  module FieldCatalog
    module_function

    # key => [label, hint, checked by default]
    STANDARD_FIELDS = [
      ['subject',         'Subject',        'Always copied (required)',                          true],
      ['description',     'Description',    nil,                                                 true],
      ['status',          'Status',         'Kept only if the status exists for the external tracker', false],
      ['priority',        'Priority',       nil,                                                 true],
      ['assigned_to',     'Assignee',       'Kept only if assignable in the external project',   false],
      ['category',        'Category',       'Matched by name in the external project',           false],
      ['fixed_version',   'Target version', 'Matched by name in the external project',           false],
      ['start_date',      'Start date',     nil,                                                 true],
      ['due_date',        'Due date',       nil,                                                 true],
      ['estimated_hours', 'Estimated time', nil,                                                 true],
      ['done_ratio',      '% Done',         nil,                                                 false],
      ['is_private',      'Private',        nil,                                                 false],
      ['author',          'Author',         'Unticked = the user running the tool',              false],
      ['watchers',        'Watchers',       'Only members of the external project',              false],
      ['attachments',     'Attachments',    'Files are shared, not duplicated on disk',          false]
    ].freeze

    def standard_keys
      STANDARD_FIELDS.map(&:first)
    end

    def standard_fields
      STANDARD_FIELDS.map do |key, label, hint, default|
        { key: key, label: label, hint: hint, default: default, locked: key == 'subject' }
      end
    end

    def label_for(key)
      (STANDARD_FIELDS.detect { |f| f.first == key } || [key, key]).second
    end

    # All issue custom fields, flagged with where they are available.
    def custom_fields(internal_project, external_project)
      int_ids = internal_project.all_issue_custom_fields.map(&:id)
      ext_ids = external_project.all_issue_custom_fields.map(&:id)

      IssueCustomField.sorted.to_a.map do |cf|
        {
          id:          cf.id,
          name:        cf.name,
          format:      cf.field_format,
          in_internal: int_ids.include?(cf.id),
          in_external: ext_ids.include?(cf.id),
          for_all:     cf.is_for_all?,
          required:    cf.is_required?,
          trackers:    cf.trackers.map(&:name),
          default:     int_ids.include?(cf.id) && ext_ids.include?(cf.id)
        }
      end.sort_by { |f| [f[:in_internal] ? 0 : 1, f[:name].to_s.downcase] }
    end
  end
end
