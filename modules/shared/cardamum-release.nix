{ callPackage }:

callPackage ./pimalaya-release.nix {
  pname = "cardamum";
  version = "1.0.0";
  hashes = {
    aarch64-darwin = "sha256-u3HM0d7GOE83wJu0q/xBEqnaxsqla8RMIH3MMHlSUkw=";
    aarch64-linux = "sha256-0CK0e8hUbaVGqk7Evzyi0YOOYoQmjOnpGb9FxxJgWmo=";
    x86_64-darwin = "sha256-CR+YJU+DgGeQ3RuuSYSRsgwG3no460elNOJ0OqoB8DY=";
    x86_64-linux = "sha256-qFJdy7PNLho0xRLMTnPz/3L9jb01GBQgXm8AqZuP4SQ=";
  };
}
