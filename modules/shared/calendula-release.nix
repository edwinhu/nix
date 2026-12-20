{ callPackage }:

callPackage ./pimalaya-release.nix {
  pname = "calendula";
  version = "1.0.0";
  hashes = {
    aarch64-darwin = "sha256-DX6i7lQy+BHV0qNdQePwLfNgcBPsxpwqrr9MDfovCGc=";
    aarch64-linux = "sha256-UGbljmz7VXoUSbxo9lG+2eIlmVQjtwxnLWcMvbj8iew=";
    x86_64-darwin = "sha256-enIaw174jehHJIstTrwEbUJeU7C98vAf3jutDJoi6bM=";
    x86_64-linux = "sha256-5U0bkJ5RANirB0yE8wqSUsIuac4Gr4Xe+e+PXAduBHI=";
  };
}
