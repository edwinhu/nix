{ callPackage }:

callPackage ./pimalaya-release.nix {
  pname = "himalaya";
  version = "3.0.0";
  hashes = {
    aarch64-darwin = "sha256-lmjoJMfVGM4NtPAaEKovao1sYxsDpK0gxKuljxnYXMs=";
    aarch64-linux = "sha256-IEW7YQ+MaCmGal+J9eDpFgbDYSxmUz/5PH7rvzbBgV8=";
    x86_64-darwin = "sha256-HiVUK1c9IwcrA88khp7PRNqtM+1YE/j9TW+MqQXjyII=";
    x86_64-linux = "sha256-UIUUQIRl8DV4s20sV+etW7z9AjGTkx11JKOjZmSiEos=";
  };
}
