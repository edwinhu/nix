{ callPackage }:

callPackage ./pimalaya-release.nix {
  pname = "ortie";
  version = "3.0.0";
  hashes = {
    aarch64-darwin = "sha256-ZjPbdfYlxIj/NFiz6cFq4SZ+06nn3rjjlh1rXisCzv8=";
    aarch64-linux = "sha256-NM74gQpLNadM4QylqulHljraXQ9bIwNjwJpXOR7mm0k=";
    x86_64-darwin = "sha256-cCmo0Lfrxi4Q4M9qVmHVvRe+9CYiKzdiOkKUBFfcO24=";
    x86_64-linux = "sha256-ub0xaVJPwEYFWp9KrzkugO+mQVluFpbkgfFxXOty/oc=";
  };
}
