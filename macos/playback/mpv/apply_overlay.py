#!/usr/bin/env python3
"""Apply the project-owned VT filter to an exported, pinned mpv source tree."""

import argparse
import hashlib
import json
import shutil
from pathlib import Path


def apply(source: Path) -> None:
    overlay = Path(__file__).resolve().parent
    lock = json.loads((overlay / "source.lock.json").read_text())
    originals = {}
    for name, expected in lock["overlayInputs"].items():
        content = (source / name).read_bytes()
        if hashlib.sha256(content).hexdigest() != expected:
            raise ValueError(f"Pinned mpv source differs: {name}")
        originals[name] = content.decode("utf-8")

    def replace_once(content: str, before: str, after: str) -> str:
        if content.count(before) != 1:
            raise ValueError("Unexpected pinned mpv registration layout")
        return content.replace(before, after, 1)

    filters = replace_once(
        originals["filters/user_filters.c"],
        "const struct mp_user_filter_entry *vf_list[] = {\n",
        "extern const struct mp_user_filter_entry vf_bt_animejanai;\n\n"
        "const struct mp_user_filter_entry *vf_list[] = {\n"
        "    &vf_bt_animejanai,\n",
    )
    meson = replace_once(
        originals["meson.build"],
        "    'video/filter/vf_format.c',\n",
        "    'video/filter/vf_format.c',\n"
        "    'video/filter/vf_bt_animejanai.c',\n",
    )
    # mpv 0.36 enables Objective-C too late for current Meson. This is the same
    # small correction carried by media-kit/libmpv-darwin-build v0.6.0.
    meson = replace_once(
        meson,
        "if features['cocoa']\n    dependencies += cocoa\n",
        "if features['cocoa']\n    add_languages('objc')\n"
        "    dependencies += cocoa\n",
    )
    meson = replace_once(
        meson,
        "                pthreads]\n",
        "                pthreads]\n\n"
        "dependencies += dependency('appleframeworks', modules: ['CoreVideo'])\n",
    )
    destination = source / "video/filter"
    for name in ("vf_bt_animejanai.c", "aji_macos.h"):
        if (destination / name).exists():
            raise ValueError(f"Overlay destination already exists: {name}")
    shutil.copyfile(overlay / "vf_bt_animejanai.c", destination / "vf_bt_animejanai.c")
    shutil.copyfile(overlay.parent / "inference/aji_macos.h", destination / "aji_macos.h")
    (source / "filters/user_filters.c").write_text(filters, encoding="utf-8")
    (source / "meson.build").write_text(meson, encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    args = parser.parse_args()
    try:
        apply(args.source.resolve())
    except (OSError, ValueError, KeyError) as error:
        parser.exit(1, f"error: {error}\n")
    print("Applied the pinned VideoToolbox AnimeJaNai filter overlay")
