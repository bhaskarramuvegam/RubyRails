# Global Dashboard (plugin folder and id: global_dashboard)
#
# Adds a "Global Dashboard" tab at the end of the project menu, but only for:
#   * the "Surventis (External)" project and all of its sub-projects
#     (the root project can be changed in the plugin configuration),
#   * when the plugin is enabled in the plugin configuration,
#   * for the Redmine users selected in the plugin configuration
#     (administrators optionally always allowed).
#
# Configure in: Administration -> Plugins -> Global Dashboard -> Configure

require_relative 'lib/global_dashboard/access'

Redmine::Plugin.register :global_dashboard do
  name        'Global Dashboard'
  author      'Vegam'
  description 'Project "Global Dashboard" tab for Surventis (External) projects, restricted to configured users'
  version     '1.0.0'
  url         'https://vegam.co'
  author_url  'https://vegam.co'

  requires_redmine version_or_higher: '4.0.0'

  settings default: {
    'enabled'          => '1',
    # Blank = look up the project named "Surventis (External)"
    'root_project_id'  => '',
    # Redmine user IDs (strings) that can see and open the Dashboard tab
    'allowed_user_ids' => [],
    # When '1', Redmine administrators always see the Dashboard tab
    'allow_admins'     => '1'
  }, partial: 'settings/global_dashboard_settings'

  # Not tied to a project module and public, so Redmine's role check always
  # passes; the real access rule (enabled + project scope + allowed users) is
  # enforced by the menu :if condition and by the controller.
  permission :view_global_dashboard,
             { global_dashboard: [:index] },
             public: true

  menu :project_menu,
       :global_dashboard,
       { controller: 'global_dashboard', action: 'index' },
       caption: 'Global Dashboard',
       param: :project_id,
       last: true,
       if: Proc.new { |project| GlobalDashboard::Access.available?(project) }
end
