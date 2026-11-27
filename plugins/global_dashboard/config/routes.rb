# Plugin routes (evaluated inside Redmine's routes block)
get 'projects/:project_id/global_dashboard',
    to: 'global_dashboard#index',
    as: 'global_dashboard'
