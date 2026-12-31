class BrewCurlGhd < Formula
  desc "Route eligible Homebrew file downloads through Ghost Downloader"
  homepage "https://github.com/ercJuL/homebrew-brew-curl-ghd"
  url "https://github.com/ercJuL/homebrew-brew-curl-ghd.git",
      tag:      "v0.4.2",
      revision: "165821ae5cc9cc30cc0e42429515e966a107f3a6"
  version "0.4.2"
  license "MIT"

  head "https://github.com/ercJuL/homebrew-brew-curl-ghd.git", branch: "main"

  def install
    bin.install "bin/brew-curl-ghd"
    libexec.install "libexec/curl-ghd", "libexec/curl-loader.sh", "libexec/homebrew-compat.rb", "libexec/ghost-instance.rb"
    prefix.install "LICENSE", "LICENSE.Homebrew"
  end

  def caveats
    <<~EOS
      Installing or upgrading brew-curl-ghd does not change your settings.
      Check which downloader Homebrew is using with:
        brew-curl-ghd status

      If Ghost is already selected, no further setup is needed.
      To enable it for the first time, install and start Ghost Downloader,
      make its `ghd` command available on PATH, then run:
        brew-curl-ghd enable
        brew-curl-ghd test

      To remove the integration from Homebrew, run:
        brew-curl-ghd disable
    EOS
  end

  test do
    assert_equal version.to_s, shell_output("#{bin}/brew-curl-ghd --version").strip
    assert_predicate libexec/"curl-ghd", :executable?
    assert_match "BEGIN brew-curl-ghd selection", (libexec/"curl-loader.sh").read
  end
end
