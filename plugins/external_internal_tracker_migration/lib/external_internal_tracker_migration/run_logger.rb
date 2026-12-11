require 'csv'
require 'json'
require 'fileutils'

# One log folder per tool execution:
#
#   <log_root>/<YYYYMMDD_HHMMSS>_<internal-identifier>_to_<external-identifier>/
#     info.log     every event (INFO / WARN / ERROR), incl. skipped tasks
#     error.log    errors only
#     results.csv  one row per internal task: action, external task, message
#     summary.txt  run settings and totals (written when the run ends)
#     state.json   progress of the run (status, last task, counts)
#
# A run is processed in small steps (one per web request); every step reopens
# the folder with RunLogger.open and appends to the same files.
module ExternalInternalTrackerMigration
  class RunLogger
    RUN_ID_FORMAT = /\A\d{8}_\d{6}[A-Za-z0-9_\-]*\z/.freeze
    FILES         = %w[summary.txt info.log error.log results.csv].freeze
    STATE_FILE    = 'state.json'.freeze
    LOCK_FILE     = '.lock'.freeze
    CSV_HEADER    = ['Internal task', 'Internal subject', 'Internal tracker', 'Action',
                     'External task', 'External project', 'Message'].freeze

    attr_reader :run_id, :dir

    def self.valid_run_id?(run_id)
      run_id.to_s =~ RUN_ID_FORMAT ? true : false
    end

    # Newest first: [{ run_id:, dir:, time:, state: }]
    def self.runs(root = Access.log_root)
      return [] unless File.directory?(root)

      (Dir.entries(root) - %w[. ..]).select { |d| valid_run_id?(d) && File.directory?(File.join(root, d)) }
         .sort.reverse
         .map do |d|
           dir = File.join(root, d)
           { run_id: d, dir: dir, time: File.mtime(dir), state: read_state_file(dir) }
         end
    end

    def self.path_for(run_id, file = nil, root = Access.log_root)
      return nil unless valid_run_id?(run_id)
      return nil if file && !FILES.include?(file)

      path = file ? File.join(root, run_id, file) : File.join(root, run_id)
      File.exist?(path) ? path : nil
    end

    def self.read_state_file(dir)
      path = File.join(dir, STATE_FILE)
      File.exist?(path) ? JSON.parse(File.read(path, encoding: 'UTF-8')) : nil
    rescue StandardError
      nil
    end

    # Last +n+ lines of a text file (log files stay small enough to read).
    def self.tail(path, n)
      return [] unless path && File.exist?(path)

      File.readlines(path, encoding: 'UTF-8').last(n).map(&:chomp)
    rescue StandardError
      []
    end

    # New run folder. Raises if it cannot be created.
    def self.create(internal_project, external_project, root = Access.log_root)
      stamp  = Time.now.strftime('%Y%m%d_%H%M%S')
      base   = "#{stamp}_#{safe(internal_project.identifier)}_to_#{safe(external_project.identifier)}"
      run_id = base
      n = 1
      while File.exist?(File.join(root, run_id))
        n += 1
        run_id = "#{base}_#{n}"
      end
      dir = File.join(root, run_id)
      FileUtils.mkdir_p(dir)
      new(run_id, dir)
    end

    # Existing run folder, or nil.
    def self.open(run_id, root = Access.log_root)
      dir = path_for(run_id, nil, root)
      dir && File.directory?(dir) ? new(run_id, dir) : nil
    end

    def self.safe(text)
      text.to_s.gsub(/[^A-Za-z0-9_\-]/, '_')[0, 40]
    end

    def initialize(run_id, dir)
      @run_id = run_id
      @dir    = dir
    end

    def info(message)
      write(info_io, 'INFO', message)
    end

    def warn(message)
      write(info_io, 'WARN', message)
    end

    def error(message)
      write(info_io, 'ERROR', message)
      write(error_io, 'ERROR', message)
    end

    def result(issue, action, external_issue_id, external_project_name, message)
      csv << [issue.id, issue.subject, issue.tracker.try(:name), action,
              external_issue_id, external_project_name, message]
      csv.flush
    end

    def summary(text)
      File.write(File.join(@dir, 'summary.txt'), text)
    end

    def read_state
      self.class.read_state_file(@dir)
    end

    # Written to a temp file first so a crash never leaves half a state file.
    def write_state(state)
      path = File.join(@dir, STATE_FILE)
      tmp  = "#{path}.tmp"
      File.write(tmp, JSON.generate(state))
      File.rename(tmp, path)
    end

    # Runs the block while holding this run's lock. Returns :busy (without
    # running the block) when another request holds it.
    def with_lock
      File.open(File.join(@dir, LOCK_FILE), File::RDWR | File::CREAT, 0o644) do |f|
        return :busy unless f.flock(File::LOCK_EX | File::LOCK_NB)

        begin
          yield
        ensure
          f.flock(File::LOCK_UN)
        end
      end
    end

    def close
      [@info, @error, @csv].each { |f| f.close unless f.nil? || f.closed? }
    end

    private

    def info_io
      @info ||= open_file('info.log')
    end

    def error_io
      @error ||= open_file('error.log')
    end

    def csv
      @csv ||= begin
        path  = File.join(@dir, 'results.csv')
        fresh = !File.exist?(path) || File.size(path).zero?
        c = CSV.open(path, 'a')
        c << CSV_HEADER if fresh
        c
      end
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
