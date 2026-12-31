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

  VERSION = "0.4.0"
  # These helpers are shared by the request bridge and its curl child. Only
  # public, dictionary-equivalent headers can be replayed by Ghost's CLI.
  module PublicRequest
    HEADER_NAMES = %w[accept accept-language user-agent].freeze

    # This endpoint identifies a public release. Keep arbitrary query strings
    # (including additional or repeated parameters) out of this exception.
    def self.warp_dmg?(value)
      value.is_a?(String) && value.match?(%r{\Ahttps://app\.warp\.dev/download/brew\?version=v0\.\d{4}(?:\.\d{2}){4}\.stable_\d{2}&package=dmg\z})
    end

    def self.url?(value)
      return true if warp_dmg?(value)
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

  # This describes representable requests, not an assertion that a URL is public
  # or reusable. Never decode/re-encode a signed URL when passing it to Ghost.
  module DirectRequest
    LIMIT = 65_536
    FIELD = /\A([!#$%&'*+.^_`|~0-9A-Za-z-]+):[ \t]*([^\r\n\x00]*)\z/

    def self.url?(value)
      return false unless value.is_a?(String) && !value.match?(/[[:space:][:cntrl:]\\]/)

      uri = URI.parse(value)
      uri.is_a?(URI::HTTPS) && uri.host && !uri.userinfo && !uri.fragment && !uri.path.match?(/\.torrent\z/i)
    rescue URI::Error
      false
    end

    def self.signed?(value)
      query = URI.parse(value).query
      query && URI.decode_www_form(query).any? do |key, _|
        key.match?(/(?:sig|token|credential|expires|policy|key-pair-id|auth|secret|password)|\A(?:se|sp|sv|sas|jwt)\z/i)
      end
    rescue URI::Error, ArgumentError
      true # An ambiguous query must not silently enter the replaying relay.
    end

    def self.one_use?(value)
      query = URI.parse(value).query
      query && URI.decode_www_form(query).any? { |key, entry| key.match?(/\A(?:one[-_]?time|single[-_]?use|once)\z/i) && !%w[0 false].include?(entry.downcase) }
    rescue URI::Error, ArgumentError
      true
    end

    def self.headers(values)
      return unless values.is_a?(Array) && values.all? { |value| value.is_a?(String) } && values.sum(&:bytesize) <= LIMIT

      result = {}
      values.each do |value|
        field = FIELD.match(value)
        return unless field && !field[2].empty? && !field[2].match?(/[\x00-\x08\x0a-\x1f\x7f]/)

        name = field[1].downcase
        return if result.key?(name)

        result[name] = field[2]
      end
      result
    end

    def self.protected_headers?(values)
      values.any? do |value|
        name = value.b[/\A[ \t]*([!#$%&'*+.^_`|~0-9A-Za-z-]+)[ \t]*[:;]/, 1]
        name && (name.match?(/\Aproxy-/i) ||
          name.match?(/(?:\A|[-_])(?:auth(?:entication|orization)?|credentials?|api[-_]?key|access[-_]?key|(?:api|auth|access)[-_]?token|token|secret|password|signature|cookie)(?:\z|[-_])/i))
      end
    end
  end

  def self.shim_selected?
    File.identical?(Utils::Curl.curl_path, File.join(__dir__, "curl-ghd"))
  rescue SystemCallError, IOError
    false
  end
  # Prepended only to Cask::Download by the reversible installation block.
  module CaskRequest
    def downloader
      return super unless BrewCurlGhd.shim_selected?
      unless instance_variable_defined?(:@brew_curl_ghd_public_request)
        declared = cask.url
        if declared && DirectRequest.one_use?(declared.to_s)
          raise Error, "direct-one-use: Ghost probes and retries cannot preserve a one-use Cask request. Use a reusable download URL."
        end
        specs = declared&.specs || {}
        safe_specs = specs.keys.all? { |key| %i[user_agent headers header].include?(key) }
        headers = [*specs[:headers], *specs[:header]]
        declared_headers = DirectRequest.headers(headers)
        @brew_curl_ghd_public_request = if checksum && declared && (PublicRequest.url?(declared.to_s) || DirectRequest.url?(declared.to_s)) && safe_specs && declared_headers
          { "url" => declared.to_s.dup.freeze, "headers" => declared_headers.freeze }.freeze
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

  # Only a pair of byte counts crosses the process boundary. An absent file
  # means native curl still owns the transfer, even if a bridge was offered.
  class Progress
    def initialize(directory)
      @path = File.join(directory, "bytes")
    end

    def self.start(directory)
      return unless directory.is_a?(String) && directory.start_with?("/") &&
                    File.basename(directory).start_with?("brew-curl-ghd-progress-")

      stat = File.lstat(directory)
      return unless stat.directory? && stat.uid == Process.uid && (stat.mode & 0o077).zero?
      return unless Dir.empty?(directory)

      progress = new(directory)
      progress.publish(0, nil)
      progress
    rescue SystemCallError, IOError, ArgumentError
      nil
    end

    def publish(received, total)
      Tempfile.create("update", File.dirname(@path)) do |file|
        file.write(JSON.generate([received, total]))
        file.close
        File.rename(file.path, @path)
      end
    rescue SystemCallError, IOError
      # Display failures never change the transfer result.
      nil
    end

    def read
      data = File.open(@path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        return [0, nil] unless file.stat.file?
        file.read(128)
      end
      counts = JSON.parse(data.to_s)
      return [0, nil] unless counts.is_a?(Array) && counts.size == 2 &&
                             counts[0].is_a?(Integer) && counts[0] >= 0 &&
                             (counts[1].nil? || (counts[1].is_a?(Integer) && counts[1] > 0 && counts[0] <= counts[1]))

      counts
    rescue Errno::ENOENT
      nil
    rescue SystemCallError, IOError, JSON::ParserError
      [0, nil]
    end
  end

  module CaskStrategy
    attr_writer :brew_curl_ghd_request

    # The queue reads these methods on its display thread. Never run a CLI
    # there or use the length of a file that Ghost may have preallocated.
    def fetched_size
      counts = @brew_curl_ghd_progress&.read
      counts ? counts.first : super
    end

    def total_size
      @brew_curl_ghd_progress&.read&.last || super
    end

    # Resolve the filename before the body for direct downloads. Ghost cannot
    # supply curl's GET response headers. Explicit --dump-header stays intact.
    def use_download_headers?
      if @brew_curl_ghd_request && BrewCurlGhd.shim_selected?
        url = @brew_curl_ghd_request.fetch("url")
        return false if DirectRequest.signed?(url) || PublicRequest.warp_dmg?(url)
      end

      super
    end

    private

    def with_ghd_progress
      return yield(nil) unless $stdout.tty? && !(defined?(::Context) && ::Context.current.quiet?)

      directory = begin
        Dir.mktmpdir("brew-curl-ghd-progress-")
      rescue SystemCallError, IOError, ArgumentError
        return yield(nil)
      end
      begin
        @brew_curl_ghd_progress = Progress.new(directory)
        yield directory
      ensure
        @brew_curl_ghd_progress = nil
        FileUtils.remove_entry_secure(directory, true)
      end
    end

    def _fetch(url:, resolved_url:, timeout:)
      previous = @brew_curl_ghd_body_request
      @brew_curl_ghd_body_request = nil
      if @brew_curl_ghd_request && url == @brew_curl_ghd_request.fetch("url")
        @brew_curl_ghd_body_request = @brew_curl_ghd_request.merge(
          "version" => 2, "resolved_url" => resolved_url, "output" => File.absolute_path(temporary_path.to_s),
          "size" => @file_size, "mtime" => @last_modified&.httpdate,
        )
      end
      super
    ensure
      @brew_curl_ghd_body_request = previous
    end

    def system_command(executable, args: [], env: {}, **options)
      request = @brew_curl_ghd_body_request
      # Do not mark probes, retries with resume state or custom executables.
      # Header stdin remains request-local and is read only by the body shim.
      if request && executable.to_s == curl_executable.to_s &&
         BrewCurlGhd.shim_selected?
        strings = args.map(&:to_s)
        output = strings.index("--output")
        if output && strings.count("--output") == 1 && strings[output + 1] &&
           File.absolute_path(strings[output + 1]) == request.fetch("output") &&
           strings.last == request.fetch("resolved_url") && strings.include?("--location") &&
           (strings & %w[--head -I --continue-at -C --data --request]).empty? &&
           !File.exist?(request.fetch("output")) && !File.symlink?(request.fetch("output"))
          begin
            physical = File.join(File.realpath(File.dirname(request.fetch("output"))), File.basename(request.fetch("output")))
            request = request.merge("output" => physical)
          rescue SystemCallError, IOError
            return super(executable, args: args, env: env, **options)
          end
          return with_ghd_progress do |directory|
            request = request.merge("progress_dir" => directory) if directory
            marked = env.merge("#{PREFIX}CASK_REQUEST" => JSON.generate(request))
            super(executable, args: args, env: marked, **options)
          end
        end
      end
      super(executable, args: args, env: env, **options)
    end
  end

  # Each audited Homebrew checkout is one exact tuple: the cask bridge file and
  # every download dependency it relies on are verified together, so hashes from
  # different groups can never be cross-accepted. Older groups stay valid.
  BRIDGE_GROUPS = [
    {
      "cask/download.rb" => "080326f3e917c91918c03471d187102a6eb51a1debefb6e912d14217117d3469",
      "download_strategy/curl_download_strategy.rb" => "06051f001f6e7303861fa0162ecc54c545f4af3e60298690cfd2bd69233bd254",
      "downloadable.rb" => "b9d03395ecae8ce31244f30ce9e4b16d8c2a4e225264ed248ada8a1e35871480",
      "utils/curl.rb" => "16324848f2a30c5a10e50d0cfb8b7d9d7e8e6db37f084bd8843338f6e8c55795",
    },
    {
      "cask/download.rb" => "be10b7dffab180298e4bab2d05a1ae28361e3e2e3e4fb9503776970f589d3e17",
      "download_strategy/curl_download_strategy.rb" => "7a784c8477cbd0f0d37a0915536d4910523fbbf5f33850d80f7aa3a9c39377a8",
      "downloadable.rb" => "b9d03395ecae8ce31244f30ce9e4b16d8c2a4e225264ed248ada8a1e35871480",
      "utils/curl.rb" => "16324848f2a30c5a10e50d0cfb8b7d9d7e8e6db37f084bd8843338f6e8c55795",
    },
    {
      "cask/download.rb" => "be10b7dffab180298e4bab2d05a1ae28361e3e2e3e4fb9503776970f589d3e17",
      "download_strategy/curl_download_strategy.rb" => "c5dc55e5f4589ee55bab067bed1abc275a99cf9dd7a6a437134192c1e1342d79",
      "downloadable.rb" => "bb35106568dbe43617df8042b3c3cc5e6eaab3153f1be6144f0de06095659dbb",
      "utils/curl.rb" => "16324848f2a30c5a10e50d0cfb8b7d9d7e8e6db37f084bd8843338f6e8c55795",
    },
    { # Homebrew 4a3ca20c splits strategy and curl helpers into separate files.
      "cask/download.rb" => "ef8f3e93314f625141f5958e8c1984bf8319c3615d03d6444ea334739ed562a5",
      "download_strategy/curl_download_strategy.rb" => "8187623aba748694c35513178f8a7f27ddd775e4fab83f0de052acdfa92f0a36",
      "download_strategy/curl_download_strategy/fetch.rb" => "4dc126d968f361b0e00ae665ed3bf597d226abedf8b862ce371637300e3c1fa0",
      "download_strategy/curl_download_strategy/metadata.rb" => "7c4fa0a9ad3024c2bc89ec89b1205575cf0a53b4decee25d8df47adb927265ad",
      "download_strategy/curl_download_strategy/request.rb" => "a102c5cebf2a062cd4595bbcdf7200eb1f6b1e6b1b12d4d8e6d9a3876cd2df34",
      "downloadable.rb" => "8f044fd9524b3d07f9df537a789b435b31bc3f036b51a69bfd1f95e84359bf93",
      "utils/curl.rb" => "15d1b5a2f0c6fb613820b4883a9f4470f28b4b947cfd62cc6e2b5270e01279e0",
      "utils/curl/args.rb" => "1980aee9bbce8b8d6047c4d0c0243fbcd3372783b9478d9b187533a09ca10bda",
      "utils/curl/download.rb" => "af32456e999fa8f1be00386da6459dd9be115566a84418943d7f4a22d9c1a663",
      "utils/curl/headers.rb" => "70f889ff57d212ca8433bdc3e91ed3dc04c88a8d47caafb660930842dd910c27",
      "utils/curl/responses.rb" => "95f77e7788e97bdd09c055b6e3309d1189900e07a1becfa2d08903c423dfad92",
    },
  ].freeze
  PREFIX = "HOMEBREW_BREW_CURL_GHD_"
  FUNCTION = /^setup_curl\(\)\n\{\n.*?^\}\n/m
  # Previously audited curl selection functions stay valid alongside the current
  # Homebrew checkout's function, so enable/disable keeps working after upgrades.
  FUNCTION_SHA256S = [
    "4811d0784bb75dc5162cd57fb2f2e3462b3b5ff8085c342a8accb7358132682d",
    "41e5bc538e72b121f1c3940c05707920710a460593cb15d783c2514996b5ff5a",
  ].freeze
  ANCHOR = '  HOMEBREW_CURL="${HOMEBREW_SELECTED_TOOL:-/usr/bin/false}"' + "\n"
  FIXTURE = "brew-curl-ghd self-test\n"
  FIXTURE_TIME = "Wed, 01 Jan 2020 00:00:00 GMT"
  REDIRECT_FINAL_NAME = "different-final-name.bin"
  BREW_RUBY_ENV = { "HOMEBREW_DEVELOPER" => "1", "HOMEBREW_NO_AUTO_UPDATE" => "1", "HOMEBREW_NO_INSTALL_FROM_API" => "1" }.freeze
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
    if cli && File.file?(cli) && File.executable?(cli)
      puts "ghd 已确认可执行；不检查版本"
    else
      puts "ghd 缺失或不可执行；请安装并启用 ghd，或运行 brew-curl-ghd disable 恢复 Homebrew curl。"
    end
    begin
      ghost_instance.environment
      puts "Ghost 实例 已确认本用户系统临时目录中的现有 socket；仅连接现有应用。"
    rescue GhostInstance::Unavailable => error
      puts "Ghost 实例 现有 socket 未确认或不可达（#{error.message}）。请确认 Ghost Downloader 已在当前用户下运行。"
    end
    disk = ghost_disk_config
    puts "Ghost 磁盘配置 下载时验证 SSL 证书（需重启）#{capability(disk, 'shouldVerifySsl')}"
    puts "Ghost 磁盘配置 保留文件修改时间#{capability(disk, 'PreserveLastModified')}"
    puts "磁盘值不能证明运行中配置。公开 cask 原地址由 Ghost 处理 TLS/跳转；中继由 curl 验证上游 TLS。"
  end

  def test
    ghost_instance.environment
    raise Error, "Homebrew 当前未选择 Ghost 适配器。运行 status 检查并用 enable 修复。" unless selection.first

    has_defer = capture_brew("ruby", "-r", "download_strategy/curl_download_strategy", "-e",
                             "puts(CurlDownloadStrategy.method_defined?(:use_download_headers?) ? 1 : 0)",
                             env: BREW_RUBY_ENV) == "1"

    range_server = TCPServer.new("127.0.0.1", 0)
    @fixture_events = []
    range_worker = Thread.new { serve_fixture(range_server) }

    redirect_server = TCPServer.new("127.0.0.1", 0)
    @redirect_events = []
    redirect_worker = Thread.new { serve_redirect_fixture(redirect_server) }

    Dir.mktmpdir("brew-curl-ghd-test-") do |dir|
      sha = Digest::SHA256.hexdigest(FIXTURE)
      mtime = Time.httpdate(FIXTURE_TIME).to_i.to_s

      # Range phase: an explicit header disables the deferred-filename path on
      # Homebrew versions that have it, so the relay still negotiates Range.
      range_log = File.join(dir, "range-backend.log")
      env = BREW_RUBY_ENV.merge("HOMEBREW_CACHE" => File.join(dir, "cache"), "#{PREFIX}LOG" => range_log)
      env["#{PREFIX}TEST_URL"] = "http://127.0.0.1:#{range_server.local_address.ip_port}/sample-1.0.bin"
      env["#{PREFIX}TEST_SHA"] = sha
      env["#{PREFIX}TEST_MTIME"] = mtime
      range_code = <<~RUBY
        require "resource"
        require "digest"
        resource = Resource.new("brew-curl-ghd-range-selftest")
        resource.url ENV.fetch("#{PREFIX}TEST_URL"), headers: ["Accept: application/octet-stream"]
        resource.version "1.0"
        resource.sha256 ENV.fetch("#{PREFIX}TEST_SHA")
        resource.fetch
        path = resource.cached_download
        abort unless Digest::SHA256.file(path).hexdigest == ENV.fetch("#{PREFIX}TEST_SHA")
        abort unless path.mtime.to_i == ENV.fetch("#{PREFIX}TEST_MTIME").to_i
      RUBY
      range_passed = system(env, @brew, "ruby", "-e", range_code, in: File::NULL, out: File::NULL, err: File::NULL)
      range_lines = File.file?(range_log) ? File.readlines(range_log) : []
      ranged_gets = @fixture_events.grep(/\AGET \/sample-1\.0\.bin bytes=/)
      heads = @fixture_events.grep(/\AHEAD \/sample-1\.0\.bin\z/)
      range_ok = range_passed &&
                 @fixture_events.all? { |event| event == "HEAD /sample-1.0.bin" || event.match?(/\AGET \/sample-1\.0\.bin bytes=/) } &&
                 ranged_gets.size >= 2 && ranged_gets.include?("GET /sample-1.0.bin bytes=0-0") && !heads.empty? &&
                 range_lines.include?("curl-ghd: backend=ghd outcome=published\n") &&
                 range_lines.include?("curl-ghd: relay=upstream-range\n")
      unless range_ok
        reasons = File.file?(range_log) ? File.read(range_log).scan(/reason=([a-z-]+)/).flatten.uniq : []
        raise Error, "Range 自检未通过。检查 Ghost 是否可用、回环 HTTP 是否直连及 status。#{reasons.empty? ? '' : " 分流结果 #{reasons.join(', ')}。"}"
      end

      # Deferred-filename phase: only supported Homebrew resolves the final name
      # from the body response's Content-Disposition. The metadata HEAD still
      # falls back to native curl, which is expected and allowed.
      if has_defer
        redirect_log = File.join(dir, "redirect-backend.log")
        renv = BREW_RUBY_ENV.merge("HOMEBREW_CACHE" => File.join(dir, "redirect-cache"), "#{PREFIX}LOG" => redirect_log)
        renv["#{PREFIX}TEST_URL"] = "http://127.0.0.1:#{redirect_server.local_address.ip_port}/redirect"
        renv["#{PREFIX}TEST_SHA"] = sha
        renv["#{PREFIX}TEST_MTIME"] = mtime
        redirect_code = <<~RUBY
          require "resource"
          require "digest"
          resource = Resource.new("brew-curl-ghd-redirect-selftest")
          resource.url ENV.fetch("#{PREFIX}TEST_URL")
          resource.version "1.0"
          resource.sha256 ENV.fetch("#{PREFIX}TEST_SHA")
          resource.fetch
          path = resource.cached_download
          abort "wrong-name" unless path.basename.to_s.end_with?("--#{REDIRECT_FINAL_NAME}")
          abort unless Digest::SHA256.file(path).hexdigest == ENV.fetch("#{PREFIX}TEST_SHA")
          abort unless path.mtime.to_i == ENV.fetch("#{PREFIX}TEST_MTIME").to_i
        RUBY
        redirect_passed = system(renv, @brew, "ruby", "-e", redirect_code, in: File::NULL, out: File::NULL, err: File::NULL)
        redirect_lines = File.file?(redirect_log) ? File.readlines(redirect_log) : []
        expected_events = ["GET /final/url-name.bin", "GET /redirect", "HEAD /final/url-name.bin", "HEAD /redirect"].sort
        redirect_ok = redirect_passed &&
                      @redirect_events.sort == expected_events &&
                      @redirect_events.none? { |event| event.include?(" bytes=") } &&
                      redirect_lines.include?("curl-ghd: backend=ghd outcome=published\n") &&
                      redirect_lines.include?("curl-ghd: relay-mode=stream\n")
        unless redirect_ok
          reasons = File.file?(redirect_log) ? File.read(redirect_log).scan(/reason=([a-z-]+)/).flatten.uniq : []
          raise Error, "响应头自检未通过。检查 Ghost、回环 HTTP 与 Content-Disposition 夹具。#{reasons.empty? ? '' : " 分流结果 #{reasons.join(', ')}。"}"
        end
      end

      suffix = has_defer ? "旧 Range 路径与新版响应头/最终文件名路径均使用 Ghost" : "旧 Range 路径使用 Ghost，当前 Homebrew 无响应头阶段"
      puts "自检通过。Homebrew Resource #{suffix}，SHA-256 #{sha}，文件修改时间一致。"
    end
  ensure
    [range_worker, redirect_worker].compact.each do |worker|
      worker.kill
      worker.join
    end
    range_server&.close
    redirect_server&.close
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
    # An explicit override must never fall through to the installed host CLI.
    return executable(ENV["#{PREFIX}GHD"]) if ENV.key?("#{PREFIX}GHD")
    return executable(state.lines[2].chomp) if state

    executable("ghd") || executable("/usr/local/bin/ghd")
  end

  def ghost_instance
    @ghost_instance ||= GhostInstance.new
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
      FUNCTION_SHA256S.include?(Digest::SHA256.hexdigest(function))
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

    clean_sha = Digest::SHA256.hexdigest(clean)
    compatible = BRIDGE_GROUPS.any? do |group|
      next false unless group.fetch("cask/download.rb") == clean_sha

      group.all? do |relative, expected|
        next true if relative == "cask/download.rb" # Checked above without the installed bridge.
        path = File.join(@repository, "Library/Homebrew", relative)
        !File.symlink?(path) && File.file?(path) && Digest::SHA256.file(path).hexdigest == expected
      end
    end
    raise Error, "当前 Homebrew 的 cask 下载结构未经验证。请使用兼容的 Homebrew 检出。" unless compatible

    [original, clean + @bridge]
  end

  def enable_plan
    state = read_state
    check_repository(state)
    cli = ENV.key?("#{PREFIX}GHD") ? ghost_cli(nil) : (ghost_cli(nil) || ghost_cli(state))
    unless cli && File.file?(cli) && File.executable?(cli)
      raise Error, "需要可执行的 ghd。请在 Ghost 中安装命令行工具，再运行 enable。"
    end
    ghost_instance.environment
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
        method, path = socket.gets.to_s.split
        range = nil
        while (line = socket.gets) && !line.strip.empty?
          range = line[/\ARange:\s*bytes=([0-9]+-[0-9]*)\s*\r?\n\z/i, 1] || range
        end
        @fixture_events << "#{method} #{path}#{range ? " bytes=#{range}" : ''}"
        body = FIXTURE
        fields = ["Content-Type: application/octet-stream", "Last-Modified: #{FIXTURE_TIME}",
                  "ETag: \"#{Digest::SHA256.hexdigest(FIXTURE)}\"", "Accept-Ranges: bytes",
                  "Content-Disposition: attachment; filename=\"sample-1.0.bin\""]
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
  REDIRECT_FINAL_PATH = "/final/url-name.bin"

  def serve_redirect_fixture(server)
    loop do
      socket = server.accept
      begin
        method, path = socket.gets.to_s.split
        @redirect_events << "#{method} #{path}"
        while (line = socket.gets) && !line.strip.empty?
        end
        if path == "/redirect"
          socket.write("HTTP/1.1 302 Found\r\nLocation: #{REDIRECT_FINAL_PATH}\r\nContent-Length: 0\r\n\r\n")
          next
        end
        unless path == REDIRECT_FINAL_PATH
          socket.write("HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
          next
        end
        fields = ["Content-Type: application/octet-stream", "Last-Modified: #{FIXTURE_TIME}",
                  "ETag: \"#{Digest::SHA256.hexdigest(FIXTURE)}\"", "Accept-Ranges: bytes"]
        # The deferred path exists for origins that only disclose the final name
        # on the body request; the metadata HEAD must not carry it.
        fields << "Content-Disposition: attachment; filename=\"#{REDIRECT_FINAL_NAME}\"" if method == "GET"
        fields << "Content-Length: #{FIXTURE.bytesize}"
        socket.write("HTTP/1.1 200 OK\r\nConnection: close\r\n#{fields.join("\r\n")}\r\n\r\n")
        socket.write(FIXTURE) if method == "GET"
      rescue SystemCallError, IOError
        # The caller can disconnect when a transfer has failed.
      ensure
        socket.close
      end
    end
  end
end
