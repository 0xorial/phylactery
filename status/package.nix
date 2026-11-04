# The Python half of the status slice: probe, console renderer, stick console.
# Entry points: phylactery-status (the probe), phylactery (the console).
# Tests run as the flake check `status-tests`, which also needs test/fixtures.
{ lib, python3Packages }:

python3Packages.buildPythonApplication {
  pname = "phylactery-status";
  version = "0.1.0";
  pyproject = true;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [ ./pyproject.toml ./phylactery_status ./schema ./texts.json ];
  };

  build-system = [ python3Packages.setuptools ];
  dependencies = [ python3Packages.jsonschema ];

  # The schema and the texts travel inside the package; document.py looks next
  # to the module first and one level up in a checkout.
  postPatch = ''
    cp schema/status.schema.json texts.json phylactery_status/
  '';

  doCheck = false;

  meta = {
    description = "Phylactery status document: probe, console renderer, stick operator console";
    mainProgram = "phylactery";
  };
}
