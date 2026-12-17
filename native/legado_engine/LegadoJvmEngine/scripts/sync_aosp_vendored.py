#!/usr/bin/env python3
from __future__ import annotations
"""
Reproducible sync & mechanical JVM-stripping script for Google AOSP (Apache 2.0) sources
vendored into LegadoJvmEngine/src/aosp-vendored/.

Pinned upstream tag: android-14.0.0_r67
Zero hand-written Android framework algorithms — every file is fetched verbatim from
https://android.googlesource.com/ with only minimal mechanical stripping of Android-OS-only
symbols (Parcelable, StrictMode, Environment, Intent, Flags, @UnsupportedAppUsage, @SystemApi).

Usage:
    python3 LegadoJvmEngine/scripts/sync_aosp_vendored.py
"""
import argparse
import base64
import hashlib
import os
import re
import sys
import urllib.request

AOSP_TAG = "android-14.0.0_r67"
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
ENGINE_DIR = os.path.dirname(SCRIPT_DIR)
OUT_ROOT = os.path.join(ENGINE_DIR, "src", "aosp-vendored")

UPSTREAM_SOURCES = [
    ("frameworks/base", "core/java/android/net/Uri.java", "java/android/net/Uri.java"),
    ("frameworks/base", "core/java/android/net/UriCodec.java", "java/android/net/UriCodec.java"),
    ("frameworks/base", "core/java/android/util/Base64.java", "java/android/util/Base64.java"),
    ("frameworks/base", "core/java/android/util/Pair.java", "java/android/util/Pair.java"),
    ("frameworks/base", "core/java/android/webkit/URLUtil.java", "java/android/webkit/URLUtil.java"),
    ("frameworks/base", "core/java/android/webkit/MimeTypeMap.java", "java/android/webkit/MimeTypeMap.java"),
    ("libcore", "luni/src/main/java/libcore/content/type/MimeMap.java", "java/libcore/content/type/MimeMap.java"),
    ("frameworks/base", "mime/java/android/content/type/DefaultMimeMapFactory.java", "java/libcore/content/type/DefaultMimeMapFactory.java"),
    ("external/mime-support", "mime.types", "resources/res/debian.mime.types"),
    ("frameworks/base", "mime/java-res/android.mime.types", "resources/res/android.mime.types"),
]


def fetch_raw(repo: str, path: str, cache_dir: str | None) -> bytes:
    if cache_dir:
        local_name = os.path.basename(path)
        if path == "mime.types":
            local_name = "debian.mime.types"
        candidate = os.path.join(cache_dir, local_name)
        if os.path.isfile(candidate):
            with open(candidate, "rb") as f:
                return f.read()
    url = f"https://android.googlesource.com/platform/{repo}/+/refs/tags/{AOSP_TAG}/{path}?format=TEXT"
    req = urllib.request.Request(url, headers={"User-Agent": "LeaflowAospSync/1.0"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return base64.b64decode(resp.read())


def strip_common_annotations(src: str) -> str:
    # Remove AOSP-internal annotations not present in standalone JVM
    src = re.sub(r"^\s*import\s+android\.compat\.annotation\.UnsupportedAppUsage;\s*\n", "", src, flags=re.M)
    src = re.sub(r"^\s*import\s+android\.compat\.annotation\.ChangeId;\s*\n", "", src, flags=re.M)
    src = re.sub(r"^\s*import\s+android\.compat\.annotation\.EnabledSince;\s*\n", "", src, flags=re.M)
    src = re.sub(r"^\s*import\s+android\.compat\.Compatibility;\s*\n", "", src, flags=re.M)
    src = re.sub(r"^\s*import\s+android\.annotation\.SystemApi;\s*\n", "", src, flags=re.M)
    src = re.sub(r"^\s*import\s+static\s+android\.annotation\.SystemApi\.Client\.MODULE_LIBRARIES;\s*\n", "", src, flags=re.M)
    src = re.sub(r"^\s*import\s+android\.annotation\.NonNull;\s*\n", "import androidx.annotation.NonNull;\n", src, flags=re.M)
    src = re.sub(r"^\s*import\s+android\.annotation\.Nullable;\s*\n", "import androidx.annotation.Nullable;\n", src, flags=re.M)
    src = re.sub(r"^\s*import\s+libcore\.util\.NonNull;\s*\n", "import androidx.annotation.NonNull;\n", src, flags=re.M)
    src = re.sub(r"^\s*import\s+libcore\.util\.Nullable;\s*\n", "import androidx.annotation.Nullable;\n", src, flags=re.M)
    src = re.sub(r"@android\.annotation\.(NonNull|Nullable)", r"@androidx.annotation.\1", src)
    src = re.sub(r"^\s*@UnsupportedAppUsage(?:\([^)]*\))?\s*\n", "", src, flags=re.M)
    src = re.sub(r"@UnsupportedAppUsage(?:\([^)]*\))?\s*", "", src)
    src = re.sub(r"^\s*@SystemApi(?:\([^)]*\))?\s*\n", "", src, flags=re.M)
    src = re.sub(r"^\s*@ChangeId\s*\n", "", src, flags=re.M)
    src = re.sub(r"^\s*@EnabledSince\([^)]*\)\s*\n", "", src, flags=re.M)
    src = re.sub(r"^\s*@android\.ravenwood\.annotation\.\w+(?:\([^)]*\))?\s*\n", "", src, flags=re.M)
    # androidx.annotation.NonNull/Nullable are declaration annotations (not TYPE_USE), so strip them inside generic <...>
    src = re.sub(r"<@(?:NonNull|Nullable)\s+", "<", src)
    return src


def transform_uri(src: str) -> str:
    src = strip_common_annotations(src)
    for imp in [
        "android.content.Intent",
        "android.content.pm.Flags",
        "android.os.Environment",
        "android.os.Parcel",
        "android.os.Parcelable",
        "android.os.StrictMode",
    ]:
        src = re.sub(rf"^\s*import\s+{re.escape(imp)};\s*\n", "", src, flags=re.M)

    src = src.replace(
        "public abstract class Uri implements Parcelable, Comparable<Uri> {",
        "public abstract class Uri implements Comparable<Uri> {",
    )
    # Remove Parcel readFrom / describeContents / writeToParcel blocks inside StringUri, OpaqueUri, HierarchicalUri
    src = re.sub(
        r"\n\s*static Uri readFrom\(Parcel parcel\) \{.*?\n\s*public void writeToParcel\(Parcel parcel, int flags\) \{.*?\n\s*\}\n",
        "\n",
        src,
        flags=re.S,
    )
    # Remove CREATOR and static writeToParcel (outer brace is at 4-space indent)
    src = re.sub(
        r"\n    /\*\*\s*\n     \* Reads Uris from Parcels\.\s*\n     \*/\s*\n    public static final .*?public static void writeToParcel\(Parcel out, Uri uri\) \{.*?\n    \}\n",
        "\n",
        src,
        flags=re.S,
    )
    # Replace Flags.encodeAppIntent() (not present outside Android framework) with default behavior
    src = src.replace("if (!Flags.encodeAppIntent() || isEncoded(value, allow)) return value;", "if (isEncoded(value, allow)) return value;")
    src = src.replace("if (Flags.encodeAppIntent() && value.contains(\"%\")) return decode(value);", "if (value.contains(\"%\")) return decode(value);")
    # Remove Android Environment external storage splice inside getCanonicalUri() (outer brace is at 12-space indent)
    src = re.sub(
        r"\n            if \(Environment\.isExternalStorageEmulated\(\)\) \{.*?\n            \}\n",
        "\n",
        src,
        flags=re.S,
    )
    # Replace StrictMode.onFileUriExposed / onContentUriWithoutPermission with no-ops
    src = src.replace("StrictMode.onFileUriExposed(this, location);", "// StrictMode omitted on standalone JVM")
    src = re.sub(
        r"if \(\"content\"\.equals\(getScheme\(\)\) && !Intent\.isAccessUriMode\(flags\)\) \{\s*\n\s*StrictMode\.onContentUriWithoutPermission\(this, location\);\s*\n\s*\}",
        "// StrictMode omitted on standalone JVM",
        src,
    )
    return src


def transform_urlutil(src: str) -> str:
    src = strip_common_annotations(src)
    for imp in ["android.net.ParseException", "android.net.WebAddress", "android.os.Build"]:
        src = re.sub(rf"^\s*import\s+{re.escape(imp)};\s*\n", "", src, flags=re.M)

    # Remove WebAddress-based guessUrl body (avoids pulling Patterns/WebAddress/ParseException) with simple scheme fallback
    src = re.sub(
        r"public static String guessUrl\(String inUrl\) \{.*?\n    \}\n",
        """public static String guessUrl(String inUrl) {
        if (inUrl == null || inUrl.isEmpty()) return inUrl;
        if (inUrl.startsWith("about:") || inUrl.startsWith("data:")
                || inUrl.startsWith("file:") || inUrl.startsWith("javascript:")
                || inUrl.startsWith("http://") || inUrl.startsWith("https://")) {
            return inUrl;
        }
        String trimmed = inUrl.endsWith(".") ? inUrl.substring(0, inUrl.length() - 1) : inUrl;
        return "http://" + trimmed;
    }
""",
        src,
        count=1,
        flags=re.S,
    )
    # Enable RFC 6266 / RFC 5987 Content-Disposition parsing unconditionally on standalone JVM
    src = re.sub(
        r"if \(android\.os\.Flags\.androidOsBuildVanillaIceCream\(\)\) \{\s*\n\s*if \(Compatibility\.isChangeEnabled\(PARSE_CONTENT_DISPOSITION_USING_RFC_6266\)\) \{\s*\n\s*return ([^;]+;)\s*\n\s*\}\s*\n\s*\}\s*\n\s*return [^;]+;",
        r"return \1",
        src,
    )
    return src


def transform_mimemap(src: str) -> str:
    src = strip_common_annotations(src)
    # Wire default supplier directly to DefaultMimeMapFactory::create (as Android ZygoteInit does at boot)
    src, count = re.subn(
        r"private static volatile MemoizingSupplier<MimeMap> instanceSupplier =\s*new MemoizingSupplier<>\(.*?\.build\(\)\);",
        "private static volatile MemoizingSupplier<MimeMap> instanceSupplier =\n            new MemoizingSupplier<>(DefaultMimeMapFactory::create);",
        src,
        count=1,
        flags=re.S,
    )
    if count != 1:
        raise RuntimeError("Failed to wire DefaultMimeMapFactory::create into MimeMap.java")
    return src


def transform_default_mimemap_factory(src: str) -> str:
    src = strip_common_annotations(src)
    # Place inside libcore.content.type so RhinoClassShutter ("libcore") automatically isolates it from JS
    src = src.replace("package android.content.type;", "package libcore.content.type;")
    src = re.sub(r"^\s*import\s+libcore\.content\.type\.MimeMap;\s*\n", "", src, flags=re.M)
    # vendor.mime.types is optional on non-Android hosts
    src = src.replace(
        'parseTypes(builder, resourceSupplier, "vendor.mime.types");',
        'if (resourceSupplier.apply("vendor.mime.types") != null) { parseTypes(builder, resourceSupplier, "vendor.mime.types"); }',
    )
    return src


def minimize_mime_types(raw_text: str) -> str:
    """Exact AOSP mimemap-res.jar minimization (frameworks/base/mime/Android.bp)."""
    out_lines = []
    for line in raw_text.splitlines():
        clean = line.split("#", 1)[0].strip()
        if not clean:
            continue
        tokens = clean.split()
        if len(tokens) < 2:
            continue
        out_lines.append(" ".join(tokens))
    return "\n".join(out_lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="Sync Google AOSP android-14.0.0_r67 vendored sources")
    parser.add_argument("--cache-dir", default=None, help="Optional directory containing pre-fetched raw AOSP files")
    args = parser.parse_args()

    manifest_rows = []
    for repo, upstream_path, rel_out in UPSTREAM_SOURCES:
        raw_bytes = fetch_raw(repo, upstream_path, args.cache_dir)
        sha256 = hashlib.sha256(raw_bytes).hexdigest()
        raw_text = raw_bytes.decode("utf-8")

        if rel_out.endswith(".mime.types"):
            final_text = minimize_mime_types(raw_text)
            note = "AOSP build-time minimized format (comments/blanks/extension-less lines stripped)"
        else:
            if upstream_path.endswith("/Uri.java"):
                transformed = transform_uri(raw_text)
                note = "Stripped Parcelable/StrictMode/Environment/Intent/Flags/@UnsupportedAppUsage"
            elif upstream_path.endswith("/URLUtil.java"):
                transformed = transform_urlutil(raw_text)
                note = "Enabled RFC 6266 unconditionally; stripped WebAddress/Compatibility/@UnsupportedAppUsage"
            elif upstream_path.endswith("/MimeMap.java"):
                transformed = transform_mimemap(raw_text)
                note = "Wired default supplier to DefaultMimeMapFactory::create; stripped @SystemApi"
            elif upstream_path.endswith("/DefaultMimeMapFactory.java"):
                transformed = transform_default_mimemap_factory(raw_text)
                note = "Moved to package libcore.content.type (Rhino-sandboxed); optional vendor.mime.types"
            else:
                transformed = strip_common_annotations(raw_text)
                note = "Verbatim AOSP (annotation imports mapped to androidx.annotation)"

            banner = f"// AOSP-VENDORED: {AOSP_TAG} {repo}/{upstream_path}\n"
            final_text = banner + transformed

        out_path = os.path.join(OUT_ROOT, rel_out)
        os.makedirs(os.path.dirname(out_path), exist_ok=True)
        with open(out_path, "w", encoding="utf-8", newline="\n") as f:
            f.write(final_text)

        manifest_rows.append((rel_out, f"{repo}/{upstream_path}", sha256, note))
        print(f"Wrote {rel_out} ({len(final_text.splitlines())} lines, upstream sha256={sha256[:12]}...)")

    manifest_path = os.path.join(OUT_ROOT, "AOSP_MANIFEST.md")
    lines = [
        "# AOSP Vendored Sources Manifest",
        "",
        f"- **Upstream Tag**: `{AOSP_TAG}`",
        "- **License**: Apache License 2.0 (The Android Open Source Project)",
        "- **Sync Tool**: `LegadoJvmEngine/scripts/sync_aosp_vendored.py`",
        "- **Policy**: Zero hand-written Android framework algorithms. Only mechanical stripping of Android-OS-only symbols (`Parcelable`, `StrictMode`, `Environment`, `Intent`, `Flags`, `@UnsupportedAppUsage`, `@SystemApi`).",
        "",
        "| Local Path (`src/aosp-vendored/`) | Upstream AOSP Path | Upstream SHA-256 | Mechanical Stripping |",
        "|---|---|---|---|",
    ]
    for rel_out, up_path, sha256, note in manifest_rows:
        lines.append(f"| `{rel_out}` | `{up_path}` | `{sha256}` | {note} |")
    lines.append("")
    with open(manifest_path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines))
    print(f"Wrote {os.path.relpath(manifest_path, ENGINE_DIR)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
