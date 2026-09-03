# SPDX-License-Identifier: MIT
# xe-fan: user fan curves for Intel Arc DG2 (A770) under the xe driver, via
# the PCODE FAN_SPEED_CONTROL mailbox in BAR0. Single C file, libc only.
#
# Builds ../../xe-fan.c.
{stdenv}:
stdenv.mkDerivation {
  pname = "xe-fan";
  version = "2026-09-02";
  src = ../../xe-fan.c;
  dontUnpack = true;
  buildPhase = ''
    runHook preBuild
    $CC -O2 -Wall -o xe-fan $src
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    install -Dm755 xe-fan $out/bin/xe-fan
    runHook postInstall
  '';
  meta.description = "Fan curve control for Intel Arc A770 (DG2) on the xe driver";
}
