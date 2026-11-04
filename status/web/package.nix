# The Svelte status page and the state gallery, built with npm. The build
# generates the TypeScript types from ../schema/status.schema.json, type-checks
# the texts against them, builds the page, and renders every fixture under
# test/fixtures/status into dist/gallery.html, which ships with the page.
# `npmDepsHash` changes with package-lock.json: nix run nixpkgs#prefetch-npm-deps -- package-lock.json
{ lib, buildNpmPackage }:

buildNpmPackage {
  pname = "phylactery-status-page";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ../..;
    fileset = lib.fileset.unions [
      (lib.fileset.difference ./. (lib.fileset.unions [
        (lib.fileset.maybeMissing ./node_modules)
        (lib.fileset.maybeMissing ./dist)
        (lib.fileset.maybeMissing ./dist-ssr)
        (lib.fileset.maybeMissing ./src/lib/schema.d.ts)
      ]))
      ../schema
      ../texts.json
      ../../test/fixtures/status
    ];
  };
  sourceRoot = "source/status/web";

  npmDepsHash = "sha256-u7GhveM4aD/7Xaw5jxg3dyuKUlWRKgMFeFtK3P/B5zU=";

  npmBuildScript = "build";

  installPhase = ''
    runHook preInstall
    mkdir -p $out
    cp -r dist/. $out/
    runHook postInstall
  '';

  meta.description = "Phylactery status page (read-only) and its state gallery";
}
