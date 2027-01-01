{
  description = "Manage drives, partitions and encryption on Fluff Linux";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      cargoToml = (builtins.fromTOML (builtins.readFile ./Cargo.toml)).package;
      mkQtEnv =
        pkgs:
        pkgs.qt6.env "qt6-flufflinux-drives" [
          pkgs.qt6.qtbase
          pkgs.qt6.qtdeclarative
          pkgs.qt6.qtsvg
          pkgs.qt6.qtwayland
          pkgs.qt6.qttools
        ];
    in
    {
      packages = forAllSystems (
        pkgs:
        let
          qtEnv = mkQtEnv pkgs;
          flufflinux-drives = pkgs.rustPlatform.buildRustPackage {
            pname = cargoToml.name;
            version = cargoToml.version;
            src = pkgs.lib.cleanSource ./.;

            cargoLock.lockFile = ./Cargo.lock;

            nativeBuildInputs = [
              pkgs.pkg-config
              pkgs.qt6.wrapQtAppsHook
              qtEnv
            ];

            buildInputs = [
              pkgs.qt6.qtbase
              pkgs.qt6.qtdeclarative
              pkgs.qt6.qtsvg
              pkgs.qt6.qtwayland
              pkgs.qt6.qttranslations
              pkgs.kdePackages.kcoreaddons
              pkgs.kdePackages.kirigami
              pkgs.kdePackages.qqc2-desktop-style
              pkgs.kdePackages.breeze-icons
              pkgs.kdePackages.plasma-integration
            ];

            doCheck = false;

            preConfigure = ''
              export QMAKE="${qtEnv}/bin/qmake"
            '';

            postInstall = ''
              mkdir -p "$out/lib/flufflinux-drives" "$out/share/flufflinux-drives/translations"
              mv "$out/bin/drives-encrypt" "$out/lib/flufflinux-drives/drives-encrypt"
              mv "$out/bin/drives-ntfs-check" "$out/lib/flufflinux-drives/drives-ntfs-check"
              mv "$out/bin/drives-session" "$out/lib/flufflinux-drives/drives-session"

              for ts in data/i18n/drives_*.ts; do
                lang="''${ts#data/i18n/drives_}"
                lang="''${lang%.ts}"
                lrelease "$ts" "data/i18n/storage_''${lang}.ts" \
                  -qm "$out/share/flufflinux-drives/translations/drives_''${lang}.qm"
              done

              install -Dm644 data/com.flufflinux.drives.policy \
                "$out/share/polkit-1/actions/com.flufflinux.drives.policy"
              install -Dm644 data/99-flufflinux-drives.rules \
                "$out/share/polkit-1/rules.d/99-flufflinux-drives.rules"
              install -Dm644 data/80-flufflinux-drives-btrfs.rules \
                "$out/lib/udev/rules.d/80-flufflinux-drives-btrfs.rules"
              install -Dm644 data/com.flufflinux.drives.desktop \
                "$out/share/applications/com.flufflinux.drives.desktop"
              install -Dm644 LICENSE.fluffinstall \
                "$out/share/licenses/flufflinux-drives/LICENSE.fluffinstall"
            '';

            meta = {
              description = cargoToml.description;
              homepage = "https://github.com/FluffNet/flufflinux-drives";
              platforms = pkgs.lib.platforms.linux;
              mainProgram = "flufflinux-drives";
            };
          };
        in
        {
          inherit flufflinux-drives;
          default = flufflinux-drives;
        }
      );

      devShells = forAllSystems (
        pkgs:
        let
          qtEnv = mkQtEnv pkgs;
        in
        {
          default = pkgs.mkShell {
            inputsFrom = [ self.packages.${pkgs.stdenv.hostPlatform.system}.default ];
            packages = [
              pkgs.cargo
              pkgs.rustc
              pkgs.clippy
              pkgs.rustfmt
              pkgs.gnumake
            ];
            shellHook = ''
              export QMAKE="${qtEnv}/bin/qmake"
              export LRELEASE="${qtEnv}/bin/lrelease"
              export QMLTEST="${qtEnv}/bin/qmltestrunner"
            '';
          };
        }
      );
    };
}
