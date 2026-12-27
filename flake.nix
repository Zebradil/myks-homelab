{
  description = "required tools";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs, ... }:
    let
      supportedSystems = [
        "aarch64-darwin"
        "x86_64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;
      pkgsFor = system: import nixpkgs { inherit system; };
    in
    {
      formatter = forAllSystems (system: (pkgsFor system).nixfmt-tree);
      devShells = forAllSystems (system: {
        # Only what rendering needs, to keep the CI download small.
        render = (pkgsFor system).mkShellNoCC {
          packages = with (pkgsFor system); [
            kubernetes-helm
            myks
          ];
        };
        default = (pkgsFor system).mkShell {
          inputsFrom = [ self.devShells.${system}.render ];
          packages = with (pkgsFor system); [
            argocd
            backblaze-b2
            jq
            kubeconform
            restic
            sops
            starpls
            go-task
          ];
          shellHook = ''
            git config core.hooksPath hooks
          '';
        };
      });
    };
}
