# External / Internal Tracker Migration (plugin folder and id: external_internal_tracker_migration)
#
# Goal: every task in an INTERNAL project must have a "Related to" task in the
# matching EXTERNAL project. The tool walks the tasks of one internal project,
# skips every task that is already related to an external task, and for the
# rest creates the external task (copying the fields the user ticked) and adds
# the "Related to" relation between the two.
#
# Restrictions:
#   * Only Surventis and BASF projects are offered (customer keywords are
#     configurable). Every other project is rejected, also server-side.
#   * One internal -> external project pair per run, both of the same customer.
#   * Only Redmine administrators and the users ticked in the plugin
#     configuration can open the tool.
#
# Every run writes its own time-stamped log folder (see README.md).
#
# Configure in: Administration -> Plugins -> External/Internal Tracker Migration -> Configure
# Open the tool from the top menu: "Tracker Migration"

require_relative 'lib/external_internal_tracker_migration/access'
require_relative 'lib/external_internal_tracker_migration/field_catalog'
require_relative 'lib/external_internal_tracker_migration/run_logger'
require_relative 'lib/external_internal_tracker_migration/migrator'

Redmine::Plugin.register :external_internal_tracker_migration do
  name        'External/Internal Tracker Migration'
  author      'Vegam'
  description 'Creates the missing external task for every internal task of Surventis / BASF projects and links them with "Related to".'
  version     '1.0.0'
  url         'https://vegam.co'
  author_url  'https://vegam.co'

  requires_redmine version_or_higher: '4.0.0'

  settings default: {
    'enabled'          => '1',
    # Comma or new-line separated. A project belongs to a customer when its
    # name, or the name of one of its parents, contains the keyword.
    'customers'        => "Surventis\nBASF",
    # Tracker given to every external task the tool creates (by name).
    'external_tracker_name' => 'Customization (External)',
    # Projects picked in "Configure projects" (left / right side of the tool).
    # When any are picked, only these are used and the markers are ignored.
    'internal_project_ids' => [],
    'external_project_ids' => [],
    # Fallback when no projects are picked: word that marks the internal /
    # external side (project name or a parent's name, nearest one wins).
    'internal_marker'  => 'Internal',
    'external_marker'  => 'External',
    # Redmine user IDs (strings) allowed to use the tool besides admins.
    'allowed_user_ids' => [],
    'allow_admins'     => '1',
    # Blank = <redmine>/log/external_internal_tracker_migration
    'log_dir'          => ''
  }, partial: 'settings/external_internal_tracker_migration_settings'

  menu :top_menu,
       :external_internal_tracker_migration,
       { controller: 'external_internal_tracker_migration', action: 'index' },
       caption: 'Tracker Migration',
       last: true,
       if: Proc.new { ExternalInternalTrackerMigration::Access.available?(User.current) }
end
