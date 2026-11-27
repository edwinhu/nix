{ callPackage }:

callPackage ./pimalaya-release.nix {
  pname = "carillon";
  version = "1.0.0";
  hashes = {
    aarch64-darwin = "sha256-NOHQRsKOA85jV3C2Ej5oMDOG0z0nzA/kAE/KgN6SxPc=";
    aarch64-linux = "sha256-LZg5T1fPmVnJigQfOqOkmSigrEksER7v+Bmbk/fSZu0=";
    x86_64-darwin = "sha256-NplOSgS1KRgCF2xpI2hDGfVzXis60SKntAFkpwTCsT4=";
    x86_64-linux = "sha256-mHj09Y8PGjAKnrKEW8jU6F5btLHwq8hCynCDFl3g1Z8=";
  };
}
