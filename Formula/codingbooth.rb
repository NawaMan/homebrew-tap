# This installs the `booth` wrapper only, and `version` is the wrapper's own
# (the VERSION= line inside it), not CodingBooth's. The wrapper downloads the
# CodingBooth binary each project pins in .booth/tools/codingbooth.lock, so one
# host runs many CodingBooth versions and brew has no say in which.
#
# The url is only the release this copy of the wrapper is fetched from. Most
# CodingBooth releases ship the same wrapper again; bin/bump-formula.sh moves the
# url, version and sha256 only when the file itself changed.
class Codingbooth < Formula
  desc "Reproducible, containerized dev environments for any project"
  homepage "https://codingbooth.io"
  url "https://github.com/NawaMan/CodingBooth/releases/download/0.83.0/booth"
  version "0.17.0"
  sha256 "4f94764bce137f890b78a2b03079280d652edf49caf0d6a2bac67dee201e4ae8"
  license "Apache-2.0"
  # The version used to be CodingBooth's (0.83.0); the wrapper's (0.17.0) is lower.
  version_scheme 1

  livecheck do
    skip "The version is inside the wrapper, not in the release tag"
  end

  def install
    bin.install "booth"
    # `booth completion bash|zsh|fish` arrived after 0.80.0; older wrappers would
    # hand the unknown command to the binary, so ask only one that has it.
    return unless (bin/"booth").read.include?("booth completion bash")

    chmod 0755, bin/"booth" # the download is not executable until the install ends
    generate_completions_from_executable(bin/"booth", "completion")
  end

  def caveats
    <<~EOS
      CodingBooth needs Docker (Docker Desktop on macOS; rootful Docker Engine on Linux).
      Start a project with:  cd my-project && booth install
      This is the booth wrapper (`booth version` shows its version). Each project
      pins its own CodingBooth version, which the wrapper downloads; change it
      with `booth update [VERSION]` in the project, not with brew.
      Downloaded binaries live in the user cache; before `brew uninstall`, run
        booth uninstall --all-shared-binary   to remove them too.
    EOS
  end

  test do
    assert_match "CodingBooth Wrapper: #{version}", shell_output("#{bin}/booth version")
    return unless (bin/"booth").read.include?("booth completion bash")

    assert_match "complete -F _booth_completion booth", (bash_completion/"booth").read
    assert_match "#compdef booth", (zsh_completion/"_booth").read
    assert_match "complete -c booth", (fish_completion/"booth.fish").read
    assert_match "shell-config", shell_output("#{bin}/booth __complete sh")
  end
end
