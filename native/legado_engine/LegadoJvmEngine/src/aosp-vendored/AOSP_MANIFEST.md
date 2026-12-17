# AOSP Vendored Sources Manifest

- **Upstream Tag**: `android-14.0.0_r67`
- **License**: Apache License 2.0 (The Android Open Source Project)
- **Sync Tool**: `LegadoJvmEngine/scripts/sync_aosp_vendored.py`
- **Policy**: Zero hand-written Android framework algorithms. Only mechanical stripping of Android-OS-only symbols (`Parcelable`, `StrictMode`, `Environment`, `Intent`, `Flags`, `@UnsupportedAppUsage`, `@SystemApi`).

| Local Path (`src/aosp-vendored/`) | Upstream AOSP Path | Upstream SHA-256 | Mechanical Stripping |
|---|---|---|---|
| `java/android/net/Uri.java` | `frameworks/base/core/java/android/net/Uri.java` | `502053af8ed30b6c372a057266ad9e24a564aade65ae044953d198b67b5ffdb3` | Stripped Parcelable/StrictMode/Environment/Intent/Flags/@UnsupportedAppUsage |
| `java/android/net/UriCodec.java` | `frameworks/base/core/java/android/net/UriCodec.java` | `19ed9a4c5fc0c1ab322cc91c09e80c8b99e1637b00ae0a2b648afd76d2c50f78` | Verbatim AOSP (annotation imports mapped to androidx.annotation) |
| `java/android/util/Base64.java` | `frameworks/base/core/java/android/util/Base64.java` | `5dc2984d75cc83d3ab1ea64f59e1ab75ff5c18f7f66e8518f0a3620c2faadad2` | Verbatim AOSP (annotation imports mapped to androidx.annotation) |
| `java/android/util/Pair.java` | `frameworks/base/core/java/android/util/Pair.java` | `c7505735c75907eac3b4818e3aef82829b3f4a4cb4c45e4dc21e5f149704ce4c` | Verbatim AOSP (annotation imports mapped to androidx.annotation) |
| `java/android/webkit/URLUtil.java` | `frameworks/base/core/java/android/webkit/URLUtil.java` | `87381d1df8fd2f8cf67cd7ff365a809b0862998b9db3d0ef8f7e01abe0bf7838` | Enabled RFC 6266 unconditionally; stripped WebAddress/Compatibility/@UnsupportedAppUsage |
| `java/android/webkit/MimeTypeMap.java` | `frameworks/base/core/java/android/webkit/MimeTypeMap.java` | `00654292d5bdf7ed461c5b99ff9406bfd41557c2137914b008d3a693d6559c29` | Verbatim AOSP (annotation imports mapped to androidx.annotation) |
| `java/libcore/content/type/MimeMap.java` | `libcore/luni/src/main/java/libcore/content/type/MimeMap.java` | `e37f66f254cb52869a8e0ab3e70ea84b2de5008bb56217fd9db6ad419210807c` | Wired default supplier to DefaultMimeMapFactory::create; stripped @SystemApi |
| `java/libcore/content/type/DefaultMimeMapFactory.java` | `frameworks/base/mime/java/android/content/type/DefaultMimeMapFactory.java` | `f8a6b3fda9f1b58142b54d887031391162dcf330d7ae518e152b1b2ebd901eea` | Moved to package libcore.content.type (Rhino-sandboxed); optional vendor.mime.types |
| `resources/res/debian.mime.types` | `external/mime-support/mime.types` | `0a764dac9e452844750e9f3551e4e78c152116133de4e6e4e5e8f50eba4e17f3` | AOSP build-time minimized format (comments/blanks/extension-less lines stripped) |
| `resources/res/android.mime.types` | `frameworks/base/mime/java-res/android.mime.types` | `a5c578c9cbea257ed12de225719859d40b5332f67f0a32774996aa6d3d6b99e3` | AOSP build-time minimized format (comments/blanks/extension-less lines stripped) |
