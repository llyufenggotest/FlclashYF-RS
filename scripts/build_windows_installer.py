"""Compile windows/packaging/exe/inno_setup.iss around a built Windows bundle.

Fills the template flutter_distributor uses, without rebuilding the app:
  python scripts/build_windows_installer.py BUNDLE_DIR OUTPUT.exe [ISCC.exe]
"""

import pathlib
import re
import subprocess
import sys

import jinja2
import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
PACKAGING = ROOT / "windows" / "packaging" / "exe"
DEFAULT_ISCC = r"C:\Program Files (x86)\Inno Setup 6\ISCC.exe"


def packaged(path: str) -> str:
    """make_config.yaml writes its paths relative to a directory below the root."""
    resolved = (ROOT / "dist" / path.replace("\\", "/")).resolve()
    if not resolved.is_file():
        sys.exit(f"missing {resolved}")
    return str(resolved)


def main() -> int:
    bundle = pathlib.Path(sys.argv[1]).resolve()
    output = pathlib.Path(sys.argv[2]).resolve()
    iscc = sys.argv[3] if len(sys.argv) > 3 else DEFAULT_ISCC

    config = yaml.safe_load((PACKAGING / "make_config.yaml").read_text("utf-8"))
    version = re.search(
        r"^version:\s*([^+\s]+)", (ROOT / "pubspec.yaml").read_text("utf-8"), re.M
    ).group(1)
    if not (bundle / config["executable_name"]).is_file():
        sys.exit(f"{bundle} has no {config['executable_name']}")
    # A `config` directory beside the executable switches the app to portable mode.
    if (bundle / "config").exists():
        sys.exit("the bundle carries a portable config directory")

    script = jinja2.Template(
        (PACKAGING / config["script_template"]).read_text("utf-8"),
        undefined=jinja2.StrictUndefined,
    ).render(
        APP_ID=config["app_id"],
        APP_VERSION=version,
        DISPLAY_NAME=config["display_name"],
        PUBLISHER_NAME=config["publisher_name"],
        PUBLISHER_URL=config["publisher_url"],
        EXECUTABLE_NAME=config["executable_name"],
        INSTALL_DIR_NAME="{autopf64}\\" + config["app_name"],
        OUTPUT_BASE_FILENAME=output.stem,
        SETUP_ICON_FILE=packaged(config["setup_icon_file"]),
        PRIVILEGES_REQUIRED=config["privileges_required"],
        ARCH="x64compatible",
        CREATE_DESKTOP_ICON=True,
        SOURCE_DIR=str(bundle),
        LOCALES=[
            {**locale, "file": packaged(locale["file"])} if "file" in locale else locale
            for locale in config["locales"]
        ],
    )
    output.parent.mkdir(parents=True, exist_ok=True)
    rendered = output.with_suffix(".iss")
    rendered.write_text(script, "utf-8-sig")
    try:
        code = subprocess.run([iscc, "/Q", f"/O{output.parent}", str(rendered)]).returncode
    finally:
        rendered.unlink()
    if code == 0:
        print(f"{output} {output.stat().st_size}")
    return code


if __name__ == "__main__":
    sys.exit(main())
