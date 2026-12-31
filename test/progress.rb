# frozen_string_literal: true

# Loaded by shim.bash's bridge harness. Exercise the real adapter child while
# the fake Ghost already has a full-length output and wait is still blocked.
class CurlDownloadStrategy
  attr_writer :simulate

  def fetched_size
    File.size?(@path)
  end

  def total_size
    nil
  end
end

module Context
  def self.current
    self
  end

  def self.quiet?
    Thread.current[:quiet]
  end
end

def $stdout.tty?
  !Thread.current[:redirected]
end

def progress_case(root, mode, expected, wait: "progress")
  path = File.join(root, "#{mode}.incomplete")
  url = "https://download.example.test/#{mode}.dmg"
  strategy = CurlDownloadStrategy.new(path).extend(BrewCurlGhd::CaskStrategy)
  strategy.brew_curl_ghd_request = { "url" => url, "headers" => {} }
  directory = nil
  samples = []
  success = nil
  strategy.simulate = lambda do |env, args|
    directory = JSON.parse(env.fetch("HOMEBREW_BREW_CURL_GHD_CASK_REQUEST"))["progress_dir"]
    if %w[redirected quiet].include?(mode)
      emit("progress #{mode}: no tracking", directory.nil?)
      next
    end
    if mode == "cancel"
      raise Interrupt
    elsif mode == "native"
      File.write(path, "abc")
      emit("progress: native fallback uses file size", strategy.fetched_size == 3)
      next
    end

    env.merge!("TEST_GHD_ADD_MODE" => "direct", "TEST_GHD_TASK_MODE" => mode, "TEST_GHD_WAIT_MODE" => wait)
    pid = Process.spawn(env, ENV.fetch("TEST_CASK_SELECTED_SHIM"), *args, err: File::NULL)
    loop do
      finished = Process.waitpid2(pid, Process::WNOHANG)
      if finished
        success = finished.last.success?
        break
      end
      if File.size?(path) == 12
        samples << [strategy.fetched_size, strategy.total_size]
        bytes = File.read(File.join(directory, "bytes"))
        raise "unexpected task details" unless bytes.match?(/\A\[\d+,(?:null|\d+)\]\z/)
      end
      sleep 0.03
    end
  end
  Thread.current[:quiet] = mode == "quiet"
  Thread.current[:redirected] = mode == "redirected"
  begin
    strategy.send(:_fetch, url: url, resolved_url: url, timeout: nil)
  rescue Interrupt
    raise unless mode == "cancel"
  ensure
    Thread.current[:quiet] = Thread.current[:redirected] = nil
  end
  return if %w[redirected quiet].include?(mode)

  emit("progress #{mode}: private directory cleaned", directory && !File.exist?(directory))
  return if %w[native cancel].include?(mode)

  emit("progress #{mode}: preallocation never implies completion",
       samples.include?(expected) && samples.none? { |received, total| received == 12 && (mode != "stream" || total) })
  emit("progress #{mode}: wait authoritative and native size restored",
       success == (wait == "progress") && strategy.fetched_size == 12)
end

Dir.mktmpdir("progress-test-", ENV.fetch("TEST_PRIVATE_HOME")) do |dir|
  %w[quiet redirected cancel native].each { |mode| progress_case(dir, mode, nil) }
  [["quarter", [3, 12]], ["three-quarters", [9, 12]], ["rounded", [11, 12]],
   ["wrong-id", [0, nil]], ["invalid", [0, nil]], ["unknown", [0, nil]],
   ["invalid-percent", [0, nil]], ["error", [0, nil]], ["hang", [0, nil]]].each_slice(3) do |cases|
    cases.map { |mode, expected| Thread.new { progress_case(dir, mode, expected) } }.each(&:value)
  end
  progress_case(dir, "stream", [12, nil])
  progress_case(dir, "failed", [9, 12], wait: "progress-fail")
end

calls = File.readlines(ENV.fetch("TEST_GHD_CALLS")).map { |line| JSON.parse(line) }
ids = calls.select { |call| call.first == "wait" }.map(&:last).uniq.sort
queries = calls.select { |call| call.first == "task" }
emit("progress: only this transfer's task IDs are polled", ids.size == 11 && queries.map(&:last).uniq.sort == ids)
