require 'csv'
require 'fileutils'

# One log folder per tool execution:
#
#   <log_root>/<YYYYMMDD_HHMMSS>_<internal-identifier>_to_<external-identifier>/
#     info.log     every event (INFO / WARN / ERROR), incl. skipped tasks
#     error.log    errors only
#     results.csv  one row per internal task: action, external task, message
#     summary.txt  run settings and totals
module ExternalInternalTrackerMigration
  class RunLogger
    RUN_ID_FORMAT = /\A\d{8}_\d{6}[A-Za-z0-9_\-]*\z/.freeze
    FILES         = %w[summary.txt info.log error.log results.csv].freeze
    CSV_HEADER    = ['Internal task', 'Internal subject', 'Internal tracker', 'Action',
                     'External task', 'External project', 'Message'].freeze

    attr_reader :run_id, :dir

    def self.valid_run_id?(run_id)
      run_id.to_s =~ RUN_ID_FORMAT ? true : false
    end

    # Newest first: [{ run_id:, dir:, time: }]
    def self.runs(root = Access.log_root)
      return [] unless File.directory?(root)

      (Dir.entries(root) - %w[. ..]).select { |d| valid_run_id?(d) && File.directory?(File.join(root, d)) }
         .sort.reverse
         .map { |d| { run_id: d, dir: File.join(root, d), time: File.mtime(File.join(root, d)) } }
    end

    def self.path_for(run_id, file = nil, root = Access.log_root)
      return nil unless valid_run_id?(run_id)
      return nil if file && !FILES.include?(file)

      path = file ? File.join(root, run_id, file) : File.join(root, run_id)
      File.exist?(path) ? path : nil
    end

    def initialize(internal_project, external_project, root = Access.log_root)
      stamp   = Time.now.strftime('%Y%m%d_%H%M%S')
      base    = "#{stamp}_#{safe(internal_project.identifier)}_to_#{safe(external_project.identifier)}"
      @run_id = base
      n = 1
      while File.exist?(File.join(root, @run_id))
        n += 1
        @run_id = "#{base}_#{n}"
      end
      @dir = File.join(root, @run_id)
      FileUtils.mkdir_p(@dir)

      @info  = open_file('info.log')
      @error = open_file('error.log')
      @csv   = CSV.open(File.join(@dir, 'results.csv'), 'w')
      @csv << CSV_HEADER
    end

    def info(message)
      write(@info, 'INFO', message)
    end

    def warn(message)
      write(@info, 'WARN', message)
    end

    def error(message)
      write(@info, 'ERROR', message)
      write(@error, 'ERROR', message)
    end

    def result(issue, action, external_issue_id, external_project_name, message)
      @csv << [issue.id, issue.subject, issue.tracker.try(:name), action,
               external_issue_id, external_project_name, message]
      @csv.flush
    end

    def summary(text)
      File.write(File.join(@dir, 'summary.txt'), text)
    end

    def close
      [@info, @error, @csv].each { |f| f.close unless f.nil? || f.closed? }
    end

    private

    def safe(text)
      text.to_s.gsub(/[^A-Za-z0-9_\-]/, '_')[0, 40]
    end

    def open_file(name)
      f = File.open(File.join(@dir, name), 'a')
      f.sync = true
      f
    end

    def write(io, level, message)
      io.puts("#{Time.now.strftime('%Y-%m-%d %H:%M:%S')} [#{level}] #{message}")
    end
  end
end
