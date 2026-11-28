{
  stdenv,
  lib,
  kernel,
  kernelModuleMakeFlags,
}:
stdenv.mkDerivation {
  pname = "a14-pdc-wake-fix";
  version = "0.1";

  src = ../../modules/a14-pdc-wake-fix;

  hardeningDisable = [
    "pic"
    "format"
  ];
  nativeBuildInputs = kernel.moduleBuildDependencies;

  makeFlags =
    kernelModuleMakeFlags
    ++ [
      "-C"
      "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
      "M=$(PWD)"
      "INSTALL_MOD_PATH=${placeholder "out"}"
    ];
  buildFlags = ["modules"];
  installTargets = ["modules_install"];

  meta = {
    description = "Places PDC GPIO wake-enable bits where the X1P42100 PDC reads them";
    license = lib.licenses.gpl2Only;
    platforms = ["aarch64-linux"];
  };
}
