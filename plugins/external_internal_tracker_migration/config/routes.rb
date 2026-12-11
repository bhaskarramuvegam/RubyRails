# Plugin routes (evaluated inside Redmine's routes block)
get  'tracker_migration',
     to: 'external_internal_tracker_migration#index',
     as: 'tracker_migration'
get  'tracker_migration/preview',
     to: 'external_internal_tracker_migration#preview',
     as: 'tracker_migration_preview'
post 'tracker_migration/run',
     to: 'external_internal_tracker_migration#run',
     as: 'tracker_migration_run'
get  'tracker_migration/logs',
     to: 'external_internal_tracker_migration#logs',
     as: 'tracker_migration_logs'
get  'tracker_migration/logs/:run_id',
     to: 'external_internal_tracker_migration#show_log',
     as: 'tracker_migration_log',
     constraints: { run_id: /[A-Za-z0-9_\-]+/ }
post 'tracker_migration/logs/:run_id/step',
     to: 'external_internal_tracker_migration#step',
     as: 'tracker_migration_step',
     constraints: { run_id: /[A-Za-z0-9_\-]+/ }
post 'tracker_migration/logs/:run_id/stop',
     to: 'external_internal_tracker_migration#stop',
     as: 'tracker_migration_stop',
     constraints: { run_id: /[A-Za-z0-9_\-]+/ }
get  'tracker_migration/logs/:run_id/text/:file',
     to: 'external_internal_tracker_migration#log_text',
     as: 'tracker_migration_log_text',
     constraints: { run_id: /[A-Za-z0-9_\-]+/, file: /(info|error)\.log|summary\.txt/ }
get  'tracker_migration/logs/:run_id/:file',
     to: 'external_internal_tracker_migration#download_log',
     as: 'tracker_migration_log_file',
     constraints: { run_id: /[A-Za-z0-9_\-]+/, file: /[a-z_]+\.(log|csv|txt)/ }
