# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"
require "socket"
require "tempfile"
require "time"
require "tmpdir"
require "uri"
require_relative "ghost-instance"

class BrewCurlGhd
  class Error < StandardError; end

  VERSION = "0.1.0"
  GHD_VERSIONS = %w[4.6.4 4.6.5].freeze
  # These helpers are shared by the request bridge and its curl child. Only
  # public, dictionary-equivalent headers can be replayed by Ghost's CLI.
  module PublicRequest
    HEADER_NAMES = %w[accept accept-language user-agent].freeze

    def self.url?(value)
      return false unless value.is_a?(String) && !value.match?(/[[:space:][:cntrl:]\\]/)

      uri = URI.parse(value)
      return false unless uri.is_a?(URI::HTTPS) && uri.host && !uri.userinfo
      if uri.query
        pairs = URI.decode_www_form(uri.query)
        return false if pairs.empty? || pairs.map(&:first).uniq.size != pairs.size
        return false unless pairs.all? { |key, entry| %w[download raw].include?(key) && %w[1 true].include?(entry) }
      end
      if uri.fragment
        return false unless uri.fragment.match?(/\A[A-Za-z][A-Za-z0-9._-]{0,63}\z/) &&
                            !uri.fragment.match?(/auth|token|secret|pass|sig|key|credential/i)
      end
      true
    rescue URI::Error
      false
    end

    def self.headers(values)
      return unless values.is_a?(Array)

      result = {}
      values.each do |value|
        return unless value.is_a?(String)

        field = value.match(/\A([A-Za-z-]+):[ \t]*([^\r\n\x00]*)\z/)
        return unless field

        name = field[1].downcase
        return unless HEADER_NAMES.include?(name) && !result.key?(name) && !field[2].empty? && !field[2].match?(/[\x00-\x08\x0a-\x1f\x7f]/)

        result[name] = field[2]
      end
      result
    end
  end

  # Prepended only to Cask::Download by the reversible installation block.
  module CaskRequest
    def downloader
      unless instance_variable_defined?(:@brew_curl_ghd_public_request)
        declared = cask.url
        specs = declared&.specs || {}
        safe_specs = specs.keys.all? { |key| %i[user_agent headers header].include?(key) }
        headers = [*specs[:headers], *specs[:header]]
        public_headers = PublicRequest.headers(headers)
        @brew_curl_ghd_public_request = if checksum && declared && PublicRequest.url?(declared.to_s) && safe_specs && public_headers
          { "url" => declared.to_s.dup.freeze, "headers" => public_headers.freeze }.freeze
        end
      end
      strategy = super
      if strategy.instance_of?(::CurlDownloadStrategy) && @brew_curl_ghd_public_request
        strategy.extend(CaskStrategy) unless strategy.is_a?(CaskStrategy)
        strategy.brew_curl_ghd_request = @brew_curl_ghd_public_request
      end
      strategy
    end
  end

  module CaskStrategy
    attr_writer :brew_curl_ghd_request

    private

    def _fetch(url:, resolved_url:, timeout:)
      previous = @brew_curl_ghd_body_request
      @brew_curl_ghd_body_request = nil
      if @brew_curl_ghd_request && url == @brew_curl_ghd_request.fetch("url")
        @brew_curl_ghd_body_request = @brew_curl_ghd_request.merge(
          "version" => 1, "resolved_url" => resolved_url, "output" => File.absolute_path(temporary_path.to_s),
          "size" => @file_size, "mtime" => @last_modified&.httpdate,
        )
      end
      super
    ensure
      @brew_curl_ghd_body_request = previous
    end

    def system_command(executable, args: [], env: {}, **options)
      request = @brew_curl_ghd_body_request
      # Do not mark probes, retries with resume state, custom executables, or
      # commands carrying stdin. All state is local to this strategy instance.
      if request && options.fetch(:input, "").to_s.empty? &&
         executable.to_s == curl_executable.to_s &&
         File.identical?(Utils::Curl.curl_path, File.join(__dir__, "curl-ghd"))
        strings = args.map(&:to_s)
        output = strings.index("--output")
        if output && strings.count("--output") == 1 && strings[output + 1] &&
           File.absolute_path(strings[output + 1]) == request.fetch("output") &&
           strings.last == request.fetch("resolved_url") && strings.include?("--location") &&
           (strings & %w[--head -I --continue-at -C --data --request]).empty? &&
           !File.exist?(request.fetch("output")) && !File.symlink?(request.fetch("output"))
          begin
            physical = File.join(File.realpath(File.dirname(request.fetch("output"))), File.basename(request.fetch("output")))
            env = env.merge("#{PREFIX}CASK_REQUEST" => JSON.generate(request.merge("output" => physical)))
          rescue SystemCallError, IOError
            # Parent lookup failed before add; leave this command unmarked.
          end
        end
      end
      super(executable, args: args, env: env, **options)
    end
  end

  BRIDGE_SIGNATURES = {
    "080326f3e917c91918c03471d187102a6eb51a1debefb6e912d14217117d3469" =>
      "06051f001f6e7303861fa0162ecc54c545f4af3e60298690cfd2bd69233bd254",
    "be10b7dffab180298e4bab2d05a1ae28361e3e2e3e4fb9503776970f589d3e17" =>
      "7a784c8477cbd0f0d37a0915536d4910523fbbf5f33850d80f7aa3a9c39377a8",
  }.freeze
  BRIDGE_DEPENDENCIES = {
    "downloadable.rb" => "b9d03395ecae8ce31244f30ce9e4b16d8c2a4e225264ed248ada8a1e35871480",
    "utils/curl.rb" => "16324848f2a30c5a10e50d0cfb8b7d9d7e8e6db37f084bd8843338f6e8c55795",
  }.freeze
  PREFIX = "HOMEBREW_BREW_CURL_GHD_"
  FUNCTION = /^setup_curl\(\)\n\{\n.*?^\}\n/m
  FUNCTION_SHA256 = "4811d0784bb75dc5162cd57fb2f2e3462b3b5ff8085c342a8accb7358132682d"
  ANCHOR = '  HOMEBREW_CURL="${HOMEBREW_SELECTED_TOOL:-/usr/bin/false}"' + "\n"
  FIXTURE = "brew-curl-ghd self-test\n"
  FIXTURE_TIME = "Wed, 01 Jan 2020 00:00:00 GMT"
  BREW_RUBY_ENV = { "HOMEBREW_DEVELOPER" => "1", "HOMEBREW_NO_AUTO_UPDATE" => "1" }.freeze
  USAGE = <<~TEXT
    brew-curl-ghd #{VERSION} · 使用 Ghost Downloader 下载 Homebrew 文件

    brew-curl-ghd enable [--dry-run]   为当前 Homebrew 安装可逆的 curl loader
    brew-curl-ghd status               查看实际选用的 curl 和 Ghost 能力
    brew-curl-ghd test                 用本地 HTTP 文件验证 Ghost 分流和校验和
    brew-curl-ghd disable [--dry-run]  恢复原 curl 选择
    brew-curl-ghd --version
  TEXT

  def self.run(args)
    command, *options = args
    if command.nil? || %w[--help -h help].include?(command) || options == ["--help"] || options == ["-h"]
      puts USAGE
      return 0
    end
    if %w[--version version].include?(command) && options.empty?
      puts VERSION
      return 0
    end

    dry_run = options == ["--dry-run"] && %w[enable disable].include?(command)
    unless %w[enable status test disable].include?(command) && (options.empty? || dry_run)
      warn "brew-curl-ghd: 参数有误。运行 brew-curl-ghd --help 查看用法。"
      return 2
    end
    control = new
    case command
    when "enable" then control.enable(dry_run)
    when "status" then control.status
    when "test" then control.test
    when "disable" then control.disable(dry_run)
    end
    0
  rescue Error => e
    warn "brew-curl-ghd: #{e.message}"
    1
  rescue GhostInstance::Unavailable
    warn "brew-curl-ghd: 未确认现有 Ghost 实例。请手动启动同一用户的 Ghost，再重试；本工具不会自动启动应用。"
    1
  rescue SystemCallError, IOError, ArgumentError
    warn "brew-curl-ghd: 本地文件或命令无法访问。检查 Homebrew 仓库、配置目录和当前用户的权限。"
    1
  end

  def initialize
    @brew = executable(ENV["#{PREFIX}BREW"] || "brew")
    raise Error, "找不到 brew。请先将 Homebrew 加入 PATH。" unless @brew

    @repository = File.realpath(capture_brew("--repository"))
    @source = File.join(@repository, "Library/Homebrew/utils/curl.sh")
    @cask_source = File.join(@repository, "Library/Homebrew/cask/download.rb")
    @loader = File.binread(File.join(__dir__, "curl-loader.sh"))
    @shim = File.join(__dir__, "curl-ghd")
    installed = File.join(capture_brew("--prefix"), "opt/brew-curl-ghd/libexec/curl-ghd")
    @shim = installed if File.identical?(@shim, installed)
    @bridge = "\n# BEGIN brew-curl-ghd cask request v1\n" \
              "require #{File.join(File.dirname(@shim), "homebrew-compat.rb").dump}\n" \
              "Cask::Download.prepend(BrewCurlGhd::CaskRequest)\n" \
              "# END brew-curl-ghd cask request v1\n"
    xdg = [ENV["XDG_CONFIG_HOME"], ENV["HOMEBREW_XDG_CONFIG_HOME"]].find { |path| path && !path.empty? }
    @config_dir = File.absolute_path(xdg ? File.join(xdg, "homebrew") : File.join(Dir.home, ".homebrew"))
    @config = File.join(@config_dir, "brew-curl-ghd.conf")
  end

  def enable(dry_run)
    if dry_run
      enable_plan
      puts "可以启用。运行 brew-curl-ghd enable 应用变更。"
      return
    end

    locked do
      original, patched, state, cask_original, cask_patched = enable_plan
      # Publish the enable state last so partially completed setup uses curl.
      atomic_write(@source, original, patched, syntax_check: true)
      begin
        atomic_write(@cask_source, cask_original, cask_patched, syntax_check: :ruby) if cask_original
        atomic_write(@config, read_state, state)
      rescue Error, SystemCallError, IOError
        if cask_original && cask_original != cask_patched && File.binread(@cask_source) == cask_patched
          atomic_write(@cask_source, cask_patched, cask_original, syntax_check: :ruby)
        end
        atomic_write(@source, patched, original, syntax_check: true) if original != patched
        raise
      end
    end
    puts "已配置 Ghost Downloader。运行 brew-curl-ghd status 查看实际选择，运行 brew-curl-ghd test 验证。"
  end

  def disable(dry_run)
    if dry_run
      check_repository(read_state)
      source = read_source
      without_loader(source)
      cask_plan(install: false)
      puts "可以禁用。运行 brew-curl-ghd disable 应用变更。"
      return
    end

    locked do
      state = read_state
      check_repository(state)
      cask_original, cask_clean = cask_plan(install: false)
      source = read_source
      clean = without_loader(source)
      # Remove the opt-in first. Even a locally modified loader stops selecting
      # this shim once the state is gone.
      File.unlink(@config) if state
      begin
        atomic_write(@source, source, clean, syntax_check: true)
        atomic_write(@cask_source, cask_original, cask_clean, syntax_check: :ruby) if cask_original
      rescue Error, SystemCallError, IOError
        atomic_write(@source, clean, source, syntax_check: true) if source != clean
        atomic_write(@config, nil, state) if state
        raise
      end
    end
    puts "已禁用 Ghost 下载适配器。"
  end

  def status
    state = read_state
    source = read_source
    patch_status = if without_loader(source) != source
      "已安装"
    elsif compatible?(source)
      "未安装"
    else
      "当前版本或选择代码未知"
    end
    selected, force, custom = selection
    cli = ghost_cli(state)
    puts "brew-curl-ghd #{VERSION}"
    puts "启用配置 #{active_state?(state) ? '已登记' : '未登记'}"
    puts "Homebrew loader #{patch_status}"
    cask_original, cask_clean = cask_plan(install: false)
    puts "Cask 原地址桥 #{cask_original && cask_original != cask_clean ? '已安装' : '未安装'}"
    puts "当前选择 #{selected ? 'Ghost 适配器' : 'Homebrew 原有 curl 选择'}"
    puts "Homebrew curl 优先项 #{force ? '强制 brewed curl' : (custom ? '已有用户 curl 配置' : '默认')}"
    begin
      ghost_instance.environment
      version = ghost_version(cli)
      puts "ghd #{GHD_VERSIONS.include?(version) ? version : '缺失或版本未验证'}"
      puts "Ghost 实例 已确认本用户系统临时目录中的现有 socket；仅连接现有应用。"
    rescue GhostInstance::Unavailable
      puts "Ghost 实例 未确认或不可达；不执行 ghd、不启动应用，下载回退 curl。"
    end
    disk = ghost_disk_config
    puts "Ghost 磁盘配置 下载时验证 SSL 证书（需重启）#{capability(disk, 'shouldVerifySsl')}"
    puts "Ghost 磁盘配置 保留文件修改时间#{capability(disk, 'PreserveLastModified')}"
    puts "磁盘值不能证明运行中配置。公开 cask 原地址由 Ghost 处理 TLS/跳转；中继由 curl 验证上游 TLS。"
  end

  def test
    ghost_instance.environment
    raise Error, "Homebrew 当前未选择 Ghost 适配器。运行 status 检查并用 enable 修复。" unless selection.first

    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.ip_port
    @fixture_gets = 0
    @fixture_ranges = 0
    worker = Thread.new { serve_fixture(server) }
    Dir.mktmpdir("brew-curl-ghd-test-") do |dir|
      log = File.join(dir, "backend.log")
      env = BREW_RUBY_ENV.merge("HOMEBREW_CACHE" => File.join(dir, "cache"), "#{PREFIX}LOG" => log)
      env["#{PREFIX}TEST_URL"] = "http://127.0.0.1:#{port}/sample-1.0.bin"
      env["#{PREFIX}TEST_SHA"] = Digest::SHA256.hexdigest(FIXTURE)
      env["#{PREFIX}TEST_MTIME"] = Time.httpdate(FIXTURE_TIME).to_i.to_s
      code = <<~RUBY
        require "resource"
        require "digest"
        resource = Resource.new("brew-curl-ghd-selftest")
        resource.url ENV.fetch("#{PREFIX}TEST_URL")
        resource.version "1.0"
        resource.sha256 ENV.fetch("#{PREFIX}TEST_SHA")
        resource.fetch
        path = resource.cached_download
        abort unless Digest::SHA256.file(path).hexdigest == ENV.fetch("#{PREFIX}TEST_SHA")
        abort unless path.mtime.to_i == ENV.fetch("#{PREFIX}TEST_MTIME").to_i
      RUBY
      passed = system(env, @brew, "ruby", "-e", code, in: File::NULL, out: File::NULL, err: File::NULL)
      lines = File.file?(log) ? File.readlines(log) : []
      unless passed && @fixture_ranges >= 2 && @fixture_gets == @fixture_ranges &&
             lines.include?("curl-ghd: backend=ghd outcome=published\n") && lines.include?("curl-ghd: relay=upstream-range\n")
        reasons = File.file?(log) ? File.read(log).scan(/reason=([a-z-]+)/).flatten.uniq : []
        raise Error, "自检未通过。检查 Ghost 是否可用、回环 HTTP 是否直连及 status。#{reasons.empty? ? '' : " 分流结果 #{reasons.join(', ')}。"}"
      end
      puts "自检通过。Homebrew Resource 使用 Ghost，上游 Range 响应已验证，SHA-256 #{env.fetch("#{PREFIX}TEST_SHA")}，文件修改时间一致。"
    end
  ensure
    if worker
      worker.kill
      worker.join
    end
    server&.close
  end

  private

  def capture_brew(*args, env: {})
    output, status = Open3.capture2(env, @brew, *args, stdin_data: "", err: File::NULL)
    raise Error, "Homebrew 查询失败。运行 brew --version 和 brew config 检查当前安装。" unless status.success?

    output.chomp
  end

  def executable(path)
    candidates = path.include?("/") ? [path] : ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, path) }
    path = candidates.find { |candidate| File.file?(candidate) && File.executable?(candidate) }
    File.absolute_path(path) if path
  end

  def ghost_cli(state)
    if state
      executable(state.lines[2].chomp)
    else
      executable(ENV["#{PREFIX}GHD"] || "ghd") || executable("/usr/local/bin/ghd")
    end
  end

  def ghost_instance
    @ghost_instance ||= GhostInstance.new
  end

  def ghost_version(cli)
    return unless cli

    output, result = Open3.capture2(ghost_instance.environment, cli, "--version", stdin_data: "", err: File::NULL)
    output[/\Aghd \(Ghost Downloader\) ([0-9.]+)\s*\z/, 1] if result.success?
  end

  def ghost_disk_config
    path = ENV["#{PREFIX}USER_CONFIG"] || File.join(Dir.home, "Library/Application Support/GhostDownloader/UserConfig.json")
    File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
      return {} unless file.stat.file? && file.stat.uid == Process.uid && file.stat.size <= 1_048_576

      config = JSON.parse(file.read(1_048_577))
      section = config["GeneralDownload"] if config.is_a?(Hash)
      section.is_a?(Hash) ? section : {}
    end
  rescue SystemCallError, IOError, JSON::ParserError
    {}
  end

  def capability(config, key)
    { true => "已开启", false => "已关闭" }.fetch(config[key], "未知")
  end

  def selection
    code = <<~RUBY
      require "utils/curl"
      puts JSON.generate([Utils::Curl.curl_path, !ENV["HOMEBREW_FORCE_BREWED_CURL"].to_s.empty?,
                         !ENV["HOMEBREW_CURL_PATH"].to_s.empty?])
    RUBY
    selected, force, custom = JSON.parse(capture_brew("ruby", "-rjson", "-e", code, env: BREW_RUBY_ENV))
    [File.identical?(selected, @shim), force, custom]
  rescue JSON::ParserError
    raise Error, "Homebrew 返回了未知的 curl 状态。运行 brew config 核对当前安装。"
  end

  def read_state
    return unless File.exist?(@config) || File.symlink?(@config)

    fail_state = "启用配置格式或归属未知。请检查 brew-curl-ghd.conf 后重试。"
    raise Error, fail_state if File.symlink?(@config) || !File.file?(@config) || !File.owned?(@config)

    data = File.binread(@config, 16385)
    lines = data.lines
    unless data.bytesize <= 16384 && lines.size == 3 && lines.all? { |line| line.start_with?("/") && line.end_with?("\n") && !line.include?("\0") }
      raise Error, fail_state
    end
    data
  end

  def active_state?(state)
    state && state.lines.first.chomp == @repository
  end

  def check_repository(state)
    return unless state && !active_state?(state)

    raise Error, "启用配置属于另一套 Homebrew。请使用该 Homebrew 禁用，或为当前安装指定独立的 XDG_CONFIG_HOME。"
  end

  def read_source
    raise Error, "Homebrew 的 curl.sh 不是普通文件。请检查当前 Homebrew 检出。" if File.symlink?(@source) || !File.file?(@source)

    File.binread(@source)
  end

  def without_loader(source)
    return source unless source.include?("# BEGIN brew-curl-ghd selection") || source.include?("# END brew-curl-ghd selection")

    if source.scan("# BEGIN brew-curl-ghd selection").size == 1 &&
       source.scan("# END brew-curl-ghd selection").size == 1 && source.include?(@loader + ANCHOR)
      return source.sub(@loader + ANCHOR, ANCHOR)
    end
    raise Error, "curl loader 已被改动。请检查 curl.sh 中的 brew-curl-ghd 标记。"
  end

  def compatible?(source)
    function = source[FUNCTION]
    function && source.scan(FUNCTION).size == 1 && source.scan(ANCHOR).size == 1 &&
      Digest::SHA256.hexdigest(function) == FUNCTION_SHA256
  end

  def cask_plan(install:)
    # Minimal Homebrew fixtures or installations without cask keep the loader
    # alone. An existing but unknown cask/strategy is never patched.
    return [nil, nil] unless File.exist?(@cask_source) || File.symlink?(@cask_source)
    raise Error, "Cask 下载源文件类型异常。请检查 Homebrew 检出。" if File.symlink?(@cask_source) || !File.file?(@cask_source)

    original = File.binread(@cask_source)
    clean = original
    if original.include?("# BEGIN brew-curl-ghd cask request") || original.include?("# END brew-curl-ghd cask request")
      unless original.scan("# BEGIN brew-curl-ghd cask request").size == 1 &&
             original.scan("# END brew-curl-ghd cask request").size == 1 && original.end_with?(@bridge)
        raise Error, "Cask 原地址桥已被改动。请检查 cask/download.rb 中的 brew-curl-ghd 标记。"
      end
      clean = original.delete_suffix(@bridge)
    end
    return [original, clean] unless install

    strategy_sha = BRIDGE_SIGNATURES[Digest::SHA256.hexdigest(clean)]
    dependencies = BRIDGE_DEPENDENCIES.merge("download_strategy/curl_download_strategy.rb" => strategy_sha)
    compatible = strategy_sha && dependencies.all? do |relative, sha|
      path = File.join(@repository, "Library/Homebrew", relative)
      !File.symlink?(path) && File.file?(path) && Digest::SHA256.file(path).hexdigest == sha
    end
    raise Error, "当前 Homebrew 的 cask 下载结构未经验证。请使用兼容的 Homebrew 检出。" unless compatible

    [original, clean + @bridge]
  end

  def enable_plan
    state = read_state
    check_repository(state)
    cli = ghost_cli(nil) || ghost_cli(state)
    unless GHD_VERSIONS.include?(ghost_version(cli))
      raise Error, "需要 Ghost Downloader 4.6.4 或 4.6.5 和可执行的 ghd。请在 Ghost 中安装命令行工具，再运行 enable。"
    end
    raise Error, "找不到下载适配器。请重新安装 brew-curl-ghd。" unless File.executable?(@shim)

    original = read_source
    clean = without_loader(original)
    raise Error, "当前 Homebrew 的 curl 选择代码未经验证。请使用兼容的 Homebrew 检出。" unless compatible?(clean)

    paths = [@repository, @shim, cli]
    raise Error, "安装或配置路径包含无法使用的控制字符。请选择普通路径。" if paths.any? { |path| path.match?(/[[:cntrl:]]/) }

    cask_original, cask_patched = cask_plan(install: true)
    [original, clean.sub(ANCHOR, @loader + ANCHOR), paths.join("\n") + "\n", cask_original, cask_patched]
  end

  def locked
    FileUtils.mkdir_p(@config_dir, mode: 0o700)
    flags = File::RDWR | File::CREAT | File::NOFOLLOW | File::NONBLOCK
    File.open(File.join(@config_dir, ".brew-curl-ghd.lock"), flags, 0o600) do |lock|
      raise Error, "锁文件归属异常。请检查 Homebrew 用户配置目录。" unless lock.stat.file? && lock.stat.uid == Process.uid

      lock.flock(File::LOCK_EX)
      yield
    end
  end

  def atomic_write(path, original, data, syntax_check: false)
    return if original == data

    mode = original ? File.stat(path).mode & 0o777 : 0o600
    Tempfile.create(".brew-curl-ghd-", File.dirname(path)) do |temporary|
      temporary.binmode
      temporary.write(data)
      temporary.chmod(mode)
      temporary.flush
      temporary.fsync
      checked = if syntax_check == :ruby
        system(BREW_RUBY_ENV, @brew, "ruby", "--", "-c", temporary.path, out: File::NULL, err: File::NULL)
      elsif syntax_check
        system("/bin/bash", "-n", temporary.path, out: File::NULL, err: File::NULL)
      else
        true
      end
      raise Error, "Homebrew 接入文件语法检查失败。请查看源文件后重试。" unless checked
      if File.symlink?(path) || (File.exist?(path) ? File.binread(path) : nil) != original
        raise Error, "文件在操作期间已变更。等待 Homebrew 更新结束后重试。"
      end
      File.rename(temporary.path, path)
    end
  end

  def serve_fixture(server)
    loop do
      socket = server.accept
      begin
        method = socket.gets.to_s.split.first
        @fixture_gets += 1 if method == "GET"
        range = nil
        while (line = socket.gets) && !line.strip.empty?
          range = line[/\ARange:\s*bytes=([0-9]+-[0-9]*)\s*\r?\n\z/i, 1] || range
        end
        body = FIXTURE
        fields = ["Content-Type: application/octet-stream", "Last-Modified: #{FIXTURE_TIME}",
                  "ETag: \"#{Digest::SHA256.hexdigest(FIXTURE)}\"", "Accept-Ranges: bytes"]
        status = "200 OK"
        if range
          first, last = range.split("-", 2)
          first = first.to_i
          last = last.empty? ? FIXTURE.bytesize - 1 : [last.to_i, FIXTURE.bytesize - 1].min
          if first > last
            socket.write("HTTP/1.1 416 Range Not Satisfiable\r\nConnection: close\r\nContent-Range: bytes */#{FIXTURE.bytesize}\r\nContent-Length: 0\r\n\r\n")
            next
          end
          body = FIXTURE.byteslice(first..last)
          fields << "Content-Range: bytes #{first}-#{last}/#{FIXTURE.bytesize}"
          status = "206 Partial Content"
          @fixture_ranges += 1 if method == "GET"
        end
        fields << "Content-Length: #{body.bytesize}"
        socket.write("HTTP/1.1 #{status}\r\nConnection: close\r\n#{fields.join("\r\n")}\r\n\r\n")
        socket.write(body) if method == "GET"
      rescue SystemCallError, IOError
        # The caller can disconnect when a transfer has failed.
      ensure
        socket.close
      end
    end
  end
end
