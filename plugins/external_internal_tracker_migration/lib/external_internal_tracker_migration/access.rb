# Central access + project-scope rules for the External/Internal Tracker
# Migration plugin. Used by the top menu condition (init.rb), the controller,
# the settings page and the migrator.
module ExternalInternalTrackerMigration
  module Access
    module_function

    SIDES = %w[internal external].freeze

    def settings
      Setting.plugin_external_internal_tracker_migration || {}
    rescue StandardError
      {}
    end

    def enabled?
      settings['enabled'].to_s == '1'
    end

    def split_list(value)
      value.to_s.split(/[\n,;]+/).map(&:strip).reject(&:blank?).uniq
    end

    # ["Surventis", "BASF"] by default.
    def customer_keywords
      list = split_list(settings['customers'])
      list.empty? ? %w[Surventis BASF] : list
    end

    def internal_marker
      settings['internal_marker'].to_s.strip.presence || 'Internal'
    end

    def external_marker
      settings['external_marker'].to_s.strip.presence || 'External'
    end

    def allowed_user_ids
      Array(settings['allowed_user_ids']).map(&:to_s).reject(&:blank?).map(&:to_i)
    end

    def user_allowed?(user)
      return false unless user && user.logged?
      return true if user.admin? && settings['allow_admins'].to_s == '1'

      allowed_user_ids.include?(user.id)
    end

    def available?(user = User.current)
      enabled? && user_allowed?(user)
    end

    # ── Project classification ────────────────────────────────────────────

    def marker_regexp(word)
      /(?<![[:alnum:]])#{Regexp.escape(word)}(?![[:alnum:]])/i
    end

    # Returns { internal: [entry, ...], external: [entry, ...] } where entry is
    #   { id:, name:, identifier:, customer:, side:, path:, level: }
    # Only active projects belonging to a configured customer and having an
    # internal/external marker (on themselves or a parent) are returned.
    def catalog
      all      = Project.where(status: Project::STATUS_ACTIVE).order(:lft).to_a
      by_id    = Project.all.select(:id, :name, :parent_id).index_by(&:id)
      keywords = customer_keywords
      int_re   = marker_regexp(internal_marker)
      ext_re   = marker_regexp(external_marker)

      result = { internal: [], external: [] }
      all.each do |project|
        chain = []
        node  = project
        while node
          chain << node
          node = node.parent_id && by_id[node.parent_id]
        end

        customer = nil
        chain.each do |p|
          customer = keywords.find { |k| p.name.to_s.downcase.include?(k.downcase) }
          break if customer
        end
        next unless customer

        side = nil
        chain.each do |p|
          if p.name.to_s =~ int_re
            side = :internal
            break
          elsif p.name.to_s =~ ext_re
            side = :external
            break
          end
        end
        next unless side

        result[side] << {
          id:         project.id,
          name:       project.name,
          identifier: project.identifier,
          customer:   customer,
          side:       side.to_s,
          path:       chain.reverse.map(&:name).join(' » '),
          level:      chain.size - 1
        }
      end
      result
    end

    def entry_for(project_id, side, cat = catalog)
      cat[side.to_sym].detect { |e| e[:id] == project_id.to_i }
    end

    # IDs of every project on the external side (any customer); a relation to a
    # task in one of these counts as "already has an external task".
    def external_project_ids(cat = catalog)
      cat[:external].map { |e| e[:id] }
    end

    # nil when the pair is allowed, otherwise an error message.
    def pair_error(internal_id, external_id, user = User.current, cat = catalog)
      int_entry = entry_for(internal_id, :internal, cat)
      ext_entry = entry_for(external_id, :external, cat)
      return 'Select an internal project (Surventis / BASF only).' unless int_entry
      return 'Select an external project (Surventis / BASF only).' unless ext_entry
      if int_entry[:customer] != ext_entry[:customer]
        return "Internal project is #{int_entry[:customer]} but external project is #{ext_entry[:customer]}; " \
               'both projects of a pair must belong to the same customer.'
      end

      unless user.admin?
        internal = Project.find(int_entry[:id])
        external = Project.find(ext_entry[:id])
        return "You are not allowed to add tasks in #{external.name}." unless user.allowed_to?(:add_issues, external)
        unless user.allowed_to?(:manage_issue_relations, internal)
          return "You are not allowed to manage related tasks in #{internal.name}."
        end
      end
      nil
    end

    # ── Log folder ────────────────────────────────────────────────────────

    def log_root
      dir = settings['log_dir'].to_s.strip
      dir.present? ? dir : Rails.root.join('log', 'external_internal_tracker_migration').to_s
    end
  end
end
