# Central access rule for the Global Dashboard plugin.
# Used by the project menu condition (init.rb) and by the controller.
module GlobalDashboard
  DEFAULT_ROOT_PROJECT_NAME = 'Surventis (External)'.freeze

  module Access
    module_function

    def settings
      Setting.plugin_global_dashboard || {}
    rescue StandardError
      {}
    end

    def enabled?
      settings['enabled'].to_s == '1'
    end

    # Configured root project, falling back to the project named
    # "Surventis (External)".
    def root_project
      id = settings['root_project_id'].to_s.strip
      (id.present? && Project.find_by(id: id)) ||
        Project.find_by(name: DEFAULT_ROOT_PROJECT_NAME)
    end

    # True for the root project itself and every project below it.
    def in_scope?(project, root = root_project)
      return false unless project.is_a?(Project) && root
      return true if project.id == root.id
      return false if project.lft.nil? || root.lft.nil?

      project.lft > root.lft && project.rgt < root.rgt
    end

    def allowed_user_ids
      Array(settings['allowed_user_ids']).map(&:to_s).reject(&:blank?).map(&:to_i)
    end

    def user_allowed?(user)
      return false unless user && user.logged?
      return true if user.admin? && settings['allow_admins'].to_s == '1'

      allowed_user_ids.include?(user.id)
    end

    # Cheapest checks first so non-allowed users never trigger the project lookup.
    def available?(project, user = User.current)
      enabled? && user_allowed?(user) && in_scope?(project)
    end
  end
end
