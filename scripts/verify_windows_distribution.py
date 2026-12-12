#!/usr/bin/env python3
"""Verify the ZIP and source binding before native Windows signature verification."""

import argparse
from pathlib import Path
import subprocess
import sys
import zipfile

sys.dont_write_bytecode = True
import package
import verify_distribution


def verify_windows_distribution(directory, output):
    directory, output = Path(directory).absolute(), Path(output).absolute()
    package.no_symlink_path(directory)
    package.no_symlink_path(output)
    package.require(not output.exists() and directory not in output.parents,
                    "Extraction output must be fresh and outside distribution")
    settings, binding = package.config(), package.snapshot()
    stem = f'{settings["product"]}-{binding["version"]}'
    verify_distribution.verify_checksums(directory, {
        f"{stem}.zip", f"{stem}.dmg", "PROVENANCE.json",
        "zip-notarization.json", "dmg-notarization.json",
    })
    inventory = package.read_json(directory / "PROVENANCE.json")
    package.validate_metadata(inventory, binding)
    verify_distribution.extract_zip(directory / f"{stem}.zip", output, inventory.get("files"))
    package.require((output / "PROVENANCE.json").read_bytes()
                    == (directory / "PROVENANCE.json").read_bytes(), "Archived inventory differs")
    package.verify(output, output / "PROVENANCE.json")
    package.require("windows_signing" in package.build_provenance(output),
                    "Windows signature binding is required")
    return output / package.layout()["win"]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        print(verify_windows_distribution(args.directory, args.output))
    except (ValueError, OSError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        parser.exit(1, f"verify-windows-distribution: {error}\n")


if __name__ == "__main__":
    main()
