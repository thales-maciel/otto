# Dev shell: Odin compiler + LLVM/clang for linking, plus the contest's
# benchmarking tools (k6, jq). Enter with `nix-shell`.
{ pkgs ? import <nixpkgs> { } }:

pkgs.mkShell {
  packages = [
    pkgs.odin # the Odin compiler (dev_2026_05+)
    pkgs.llvm # backend / linker dependency for odin
    pkgs.clang
    pkgs.k6 # load testing (rinha-de-backend-2026/run.sh)
    pkgs.jq # JSON wrangling in the harness scripts
    pkgs.git-lfs
  ];
}
