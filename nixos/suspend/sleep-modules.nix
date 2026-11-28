{
  stdenv,
  lib,
  fetchFromGitHub,
  kernel,
  kernelModuleMakeFlags,
}: let
  kdir = "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build";
  makeFlagArgs = lib.escapeShellArgs kernelModuleMakeFlags;
in
  stdenv.mkDerivation {
    pname = "x1e-sleep-modules";
    version = "0-unstable-2026-10-10";

    src = fetchFromGitHub {
      owner = "justririll";
      repo = "x1e-sleep";
      rev = "4e84b60eb073e76f8f7190a168c90c0d869b1326";
      hash = "sha256-lCqI2chXKOtX3RlMzlihP/XhvZodbk8hT2GnbesnMGM=";
    };

    hardeningDisable = [
      "pic"
      "format"
    ];
    nativeBuildInputs = kernel.moduleBuildDependencies;

    buildPhase = ''
      runHook preBuild
      for dir in modules/aoss-cxsd-only modules/adsp-pwr-lmts; do
        make ${makeFlagArgs} -C ${kdir} M="$PWD/$dir" modules
      done
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      for dir in modules/aoss-cxsd-only modules/adsp-pwr-lmts; do
        make ${makeFlagArgs} -C ${kdir} M="$PWD/$dir" INSTALL_MOD_PATH="$out" INSTALL_MOD_DIR=extra modules_install
      done
      runHook postInstall
    '';

    meta = {
      description = "Out-of-tree sleep helper kernel modules (aoss_cxsd_only, qcom_adsp_pwr_lmts) from x1e-sleep";
      homepage = "https://github.com/justririll/x1e-sleep";
      license = lib.licenses.gpl2Only;
      platforms = ["aarch64-linux"];
    };
  }
