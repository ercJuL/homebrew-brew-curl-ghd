# frozen_string_literal: true

require "open3"
require "socket"

# ghd can start the GUI when its short-name Qt socket cannot be found. Resolve
# macOS's system user temp directory independently of HOME/TMPDIR and only call
# ghd after a bounded, empty connection to the existing owned socket succeeds.
class GhostInstance
  class Unavailable < StandardError; end

  CONNECT_TIMEOUT = 0.25

  # Explicit constructor inputs are for offline tests. Production callers use
  # system defaults; there is deliberately no environment override for the root.
  def initialize(platform: RUBY_PLATFORM, temp_root: nil)
    raise Unavailable, "existing-instance-platform" unless platform.include?("darwin")

    root = temp_root || system_temp_root
    raise Unavailable, "existing-instance-directory" unless root.start_with?("/") && !root.include?("\0")

    @root = File.realpath(root)
    stat = File.stat(@root)
    raise Unavailable, "existing-instance-directory" unless stat.directory? && stat.uid == Process.uid

    @root_identity = [stat.dev, stat.ino]
    @path = File.join(@root, "GhostDownloader-#{Process.uid}")
    @identity = nil
  rescue SystemCallError, IOError, ArgumentError
    raise Unavailable, "existing-instance-directory"
  end

  def environment
    root_stat = File.stat(@root)
    unless root_stat.directory? && root_stat.uid == Process.uid && [root_stat.dev, root_stat.ino] == @root_identity
      raise Unavailable, "existing-instance-directory-changed"
    end

    before = socket_identity
    raise Unavailable, "existing-instance-changed" if @identity && before != @identity

    socket = Socket.new(Socket::AF_UNIX, Socket::SOCK_STREAM, 0)
    address = Socket.sockaddr_un(@path)
    result = socket.connect_nonblock(address, exception: false)
    if result == :wait_writable
      unless IO.select(nil, [socket], nil, CONNECT_TIMEOUT) && socket.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR).int.zero?
        raise Unavailable, "existing-instance-unreachable"
      end
    end
    raise Unavailable, "existing-instance-changed" unless socket_identity == before

    @identity ||= before
    { "TMPDIR" => @root + File::SEPARATOR }
  rescue SystemCallError, IOError, ArgumentError
    raise Unavailable, "existing-instance-unreachable"
  ensure
    socket&.close
  end

  private

  def system_temp_root
    output, result = Open3.capture2("/usr/bin/getconf", "DARWIN_USER_TEMP_DIR", stdin_data: "", err: File::NULL)
    raise Unavailable, "existing-instance-directory" unless result.success?

    output.chomp
  end

  def socket_identity
    stat = File.lstat(@path)
    raise Unavailable, "existing-instance-unavailable" unless stat.socket? && stat.uid == Process.uid

    [stat.dev, stat.ino, stat.ctime]
  end
end
