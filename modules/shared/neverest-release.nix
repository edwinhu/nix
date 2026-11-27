{ callPackage }:

callPackage ./pimalaya-release.nix {
  pname = "neverest";
  version = "1.0.0";
  hashes = {
    aarch64-darwin = "sha256-d5sHPg+wOglFO0Z5IbLkd81IxQJnnl36YI70OKIOoS8=";
    aarch64-linux = "sha256-AgttxcBbGPQRAt/GQjm0pNLLA1zgozzlDiElDuTDc0w=";
    x86_64-darwin = "sha256-uLnrLhsz7rVlsjdwbyRtbLxGVzaJsqEeyxbtIuxtTPM=";
    x86_64-linux = "sha256-Sw1Om53bzVft6EgvlPS7qNDBF0WTY6nA6DH+hZlEAWM=";
  };
}
