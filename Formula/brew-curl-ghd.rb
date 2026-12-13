class BrewCurlGhd < Formula
  desc "Route eligible Homebrew file downloads through Ghost Downloader"
  homepage "https://github.com/ercJuL/homebrew-brew-curl-ghd"
  url "https://github.com/ercJuL/homebrew-brew-curl-ghd.git",
      tag:      "v0.3.0",
      revision: "a3949aedd816fad3df0f4defe6377210d49e7fcf"
  version "0.3.0"
  license "MIT"

  head "https://github.com/ercJuL/homebrew-brew-curl-ghd.git", branch: "main"

  def install
    bin.install "bin/brew-curl-ghd"
    libexec.install "libexec/curl-ghd", "libexec/curl-loader.sh", "libexec/homebrew-compat.rb", "libexec/ghost-instance.rb"
    prefix.install "LICENSE", "LICENSE.Homebrew"
  end

  def caveats
    <<~EOS
      brew-curl-ghd is installed but not enabled: nothing was changed yet.

      Ghost Downloader must be installed separately, with its command-line
      tool available as `ghd`. Then:
        brew-curl-ghd status
        brew-curl-ghd enable
        brew-curl-ghd test

      This adds a marked loader to Homebrew's own utils/curl.sh. Downloads that
      cannot be preserved exactly fall back to the curl Homebrew selected.
      Undo with:
        brew-curl-ghd disable
    EOS
  end

  test do
    assert_equal version.to_s, shell_output("#{bin}/brew-curl-ghd --version").strip
    assert_predicate libexec/"curl-ghd", :executable?
    assert_match "BEGIN brew-curl-ghd selection", (libexec/"curl-loader.sh").read
  end
end
