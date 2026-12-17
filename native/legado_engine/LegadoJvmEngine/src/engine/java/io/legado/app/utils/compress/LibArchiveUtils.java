package io.legado.app.utils.compress;

import androidx.annotation.Keep;
import com.github.junrar.Archive;
import com.github.junrar.rarfile.FileHeader;
import kotlin.jvm.functions.Function1;
import org.apache.commons.compress.archivers.sevenz.SevenZArchiveEntry;
import org.apache.commons.compress.archivers.sevenz.SevenZFile;
import org.apache.commons.compress.archivers.tar.TarArchiveEntry;
import org.apache.commons.compress.archivers.tar.TarArchiveInputStream;
import org.apache.commons.compress.compressors.bzip2.BZip2CompressorInputStream;
import org.apache.commons.compress.compressors.xz.XZCompressorInputStream;

import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.Charset;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Enumeration;
import java.util.List;
import java.util.zip.GZIPInputStream;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

/**
 * Streaming, memory-safe archive utility delegating strictly to standard libraries:
 * - ZIP (UTF-8 with GBK fallback via java.util.zip.ZipFile)
 * - 7z (Apache Commons Compress SevenZFile)
 * - TAR / TAR.GZ / TAR.BZ2 / TAR.XZ / GZ / BZ2 / XZ (Apache Commons Compress + JDK GZIP)
 * - RAR4 (junrar)
 *
 * No hand-written RAR5 binary parser; RAR5 and unrecognized formats fail honestly.
 */
@Keep
public final class LibArchiveUtils {
    public static final LibArchiveUtils INSTANCE = new LibArchiveUtils();
    private static final byte[] SEVEN_Z_SIG = {0x37, 0x7A, (byte) 0xBC, (byte) 0xAF, 0x27, 0x1C};
    private static final byte[] RAR4_SIG = {0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00};
    private static final byte[] RAR5_SIG = {0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00};
    private static final byte[] XZ_SIG = {(byte) 0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00};
    private static final byte[] BZ2_SIG = {'B', 'Z', 'h'};
    private static final Charset GBK = Charset.isSupported("GBK") ? Charset.forName("GBK") : StandardCharsets.UTF_8;

    private LibArchiveUtils() {}

    private enum Format { ZIP, SEVEN_Z, RAR4, RAR5, GZIP, BZIP2, XZ, TAR, UNKNOWN }

    private static Format detectFormat(File file) throws IOException {
        byte[] head = new byte[512];
        int n;
        try (FileInputStream fis = new FileInputStream(file)) {
            n = readFully(fis, head, head.length);
        }
        if (n >= 4 && head[0] == 'P' && head[1] == 'K') return Format.ZIP;
        if (n >= SEVEN_Z_SIG.length && startsWith(head, n, SEVEN_Z_SIG)) return Format.SEVEN_Z;
        if (n >= RAR5_SIG.length && startsWith(head, n, RAR5_SIG)) return Format.RAR5;
        if (n >= RAR4_SIG.length && startsWith(head, n, RAR4_SIG)) return Format.RAR4;
        if (n >= 2 && (head[0] & 0xFF) == 0x1F && (head[1] & 0xFF) == 0x8B) return Format.GZIP;
        if (n >= BZ2_SIG.length && startsWith(head, n, BZ2_SIG)) return Format.BZIP2;
        if (n >= XZ_SIG.length && startsWith(head, n, XZ_SIG)) return Format.XZ;
        if (looksLikeTarHeader(head, n)) return Format.TAR;
        return Format.UNKNOWN;
    }

    public static List<File> unArchive(File archiveFile, File destDir) throws IOException {
        return unArchive(archiveFile, destDir, null);
    }

    public static List<File> unArchive(File archiveFile, File destDir, Function1<? super String, Boolean> filter) throws IOException {
        List<File> out = new ArrayList<>();
        if (archiveFile == null || !archiveFile.exists() || destDir == null) return out;
        if (!destDir.exists()) destDir.mkdirs();
        String canonicalDest = destDir.getCanonicalPath() + File.separator;

        Format fmt = detectFormat(archiveFile);
        switch (fmt) {
            case ZIP:
                unArchiveZip(archiveFile, destDir, canonicalDest, filter, out);
                break;
            case SEVEN_Z:
                unArchiveSevenZ(archiveFile, destDir, canonicalDest, filter, out);
                break;
            case RAR4:
                unArchiveRar4(archiveFile, destDir, canonicalDest, filter, out);
                break;
            case RAR5:
                throw new UnsupportedOperationException("RAR5 archives are not supported");
            case GZIP:
            case BZIP2:
            case XZ:
                unArchiveCompressedOrTar(archiveFile, fmt, destDir, canonicalDest, filter, out);
                break;
            case TAR:
                try (InputStream fis = new BufferedInputStream(new FileInputStream(archiveFile))) {
                    unArchiveTarStream(fis, destDir, canonicalDest, filter, out);
                }
                break;
            default:
                throw new IOException("Unrecognized or corrupt archive format: " + archiveFile.getName());
        }
        return out;
    }

    public static List<String> getFilesName(File archiveFile) throws IOException {
        return getFilesName(archiveFile, null);
    }

    public static List<String> getFilesName(File archiveFile, Function1<? super String, Boolean> filter) throws IOException {
        List<String> names = new ArrayList<>();
        if (archiveFile == null || !archiveFile.exists()) return names;
        Format fmt = detectFormat(archiveFile);
        switch (fmt) {
            case ZIP:
                listZipNames(archiveFile, names);
                break;
            case SEVEN_Z:
                try (SevenZFile sevenZ = SevenZFile.builder().setFile(archiveFile).get()) {
                    SevenZArchiveEntry entry;
                    while ((entry = sevenZ.getNextEntry()) != null) {
                        if (!entry.isDirectory()) names.add(entry.getName());
                    }
                }
                break;
            case RAR4:
                try (Archive archive = new Archive(archiveFile)) {
                    FileHeader fh;
                    while ((fh = archive.nextFileHeader()) != null) {
                        if (!fh.isDirectory() && fh.getFileName() != null) {
                            names.add(fh.getFileName().replace('\\', '/'));
                        }
                    }
                } catch (Exception e) {
                    throw new IOException("RAR4 listing failed: " + e.getMessage(), e);
                }
                break;
            case RAR5:
                throw new UnsupportedOperationException("RAR5 archives are not supported");
            case GZIP:
            case BZIP2:
            case XZ:
                listCompressedOrTarNames(archiveFile, fmt, names);
                break;
            case TAR:
                try (InputStream fis = new BufferedInputStream(new FileInputStream(archiveFile))) {
                    listTarStreamNames(fis, names);
                }
                break;
            default:
                throw new IOException("Unrecognized or corrupt archive format: " + archiveFile.getName());
        }
        return filterNames(names, filter);
    }

    public static byte[] getByteArrayContent(InputStream is, String entryPath) throws IOException {
        if (is == null) return new byte[0];
        File tmp = copyToTempFile(is);
        try {
            return getArchiveByteArrayContent(tmp, entryPath);
        } finally {
            tmp.delete();
        }
    }

    public static byte[] getArchiveByteArrayContent(File archiveFile, String entryPath) throws IOException {
        if (archiveFile == null || !archiveFile.exists()) return new byte[0];
        String norm = normalizeEntryPath(entryPath);
        Format fmt = detectFormat(archiveFile);
        switch (fmt) {
            case ZIP:
                return readZipEntry(archiveFile, norm);
            case SEVEN_Z:
                try (SevenZFile sevenZ = SevenZFile.builder().setFile(archiveFile).get()) {
                    SevenZArchiveEntry entry;
                    while ((entry = sevenZ.getNextEntry()) != null) {
                        if (entry.isDirectory()) continue;
                        if (matchesEntry(entry.getName(), norm)) {
                            return readSevenZEntry(sevenZ);
                        }
                    }
                }
                return new byte[0];
            case RAR4:
                try (Archive archive = new Archive(archiveFile)) {
                    FileHeader fh;
                    while ((fh = archive.nextFileHeader()) != null) {
                        if (fh.isDirectory() || fh.getFileName() == null) continue;
                        if (matchesEntry(fh.getFileName(), norm)) {
                            ByteArrayOutputStream baos = new ByteArrayOutputStream();
                            archive.extractFile(fh, baos);
                            return baos.toByteArray();
                        }
                    }
                } catch (Exception e) {
                    throw new IOException("RAR4 read failed: " + e.getMessage(), e);
                }
                return new byte[0];
            case RAR5:
                throw new UnsupportedOperationException("RAR5 archives are not supported");
            case GZIP:
            case BZIP2:
            case XZ:
                try (InputStream cis = openDecompressedStream(archiveFile, fmt)) {
                    BufferedInputStream bis = new BufferedInputStream(cis);
                    bis.mark(600);
                    byte[] probe = new byte[512];
                    int pn = readFully(bis, probe, probe.length);
                    bis.reset();
                    if (looksLikeTarHeader(probe, pn)) {
                        return readTarStreamEntry(bis, norm);
                    }
                    return readAllBytes(bis);
                }
            case TAR:
                try (InputStream fis = new BufferedInputStream(new FileInputStream(archiveFile))) {
                    return readTarStreamEntry(fis, norm);
                }
            default:
                throw new IOException("Unrecognized or corrupt archive format: " + archiveFile.getName());
        }
    }

    private static ZipFile openZipWithFallback(File file) throws IOException {
        ZipFile zf = null;
        try {
            zf = new ZipFile(file, StandardCharsets.UTF_8);
            Enumeration<? extends ZipEntry> en = zf.entries();
            while (en.hasMoreElements()) {
                en.nextElement().getName();
            }
            return zf;
        } catch (IllegalArgumentException | IOException malformed) {
            if (zf != null) {
                try { zf.close(); } catch (IOException ignored) {}
            }
            return new ZipFile(file, GBK);
        }
    }

    private static void listZipNames(File file, List<String> out) throws IOException {
        try (ZipFile zf = openZipWithFallback(file)) {
            Enumeration<? extends ZipEntry> en = zf.entries();
            while (en.hasMoreElements()) {
                ZipEntry ze = en.nextElement();
                if (!ze.isDirectory()) out.add(ze.getName());
            }
        }
    }

    private static byte[] readZipEntry(File file, String norm) throws IOException {
        try (ZipFile zf = openZipWithFallback(file)) {
            Enumeration<? extends ZipEntry> en = zf.entries();
            while (en.hasMoreElements()) {
                ZipEntry ze = en.nextElement();
                if (ze.isDirectory()) continue;
                if (matchesEntry(ze.getName(), norm)) {
                    try (InputStream is = zf.getInputStream(ze)) {
                        return readAllBytes(is);
                    }
                }
            }
        }
        return new byte[0];
    }

    private static void unArchiveZip(File file, File destDir, String canonicalDest, Function1<? super String, Boolean> filter, List<File> out) throws IOException {
        try (ZipFile zf = openZipWithFallback(file)) {
            Enumeration<? extends ZipEntry> en = zf.entries();
            while (en.hasMoreElements()) {
                ZipEntry ze = en.nextElement();
                if (ze.isDirectory()) continue;
                File target = resolveOutputTarget(ze.getName(), destDir, canonicalDest, filter);
                if (target == null) continue;
                try (InputStream is = zf.getInputStream(ze); FileOutputStream fos = new FileOutputStream(target)) {
                    copyStream(is, fos);
                }
                out.add(target);
            }
        }
    }

    private static void unArchiveSevenZ(File file, File destDir, String canonicalDest, Function1<? super String, Boolean> filter, List<File> out) throws IOException {
        byte[] buf = new byte[8192];
        try (SevenZFile sevenZ = SevenZFile.builder().setFile(file).get()) {
            SevenZArchiveEntry entry;
            while ((entry = sevenZ.getNextEntry()) != null) {
                if (entry.isDirectory()) continue;
                File target = resolveOutputTarget(entry.getName(), destDir, canonicalDest, filter);
                if (target == null) continue;
                try (FileOutputStream fos = new FileOutputStream(target)) {
                    int n;
                    while ((n = sevenZ.read(buf)) != -1) fos.write(buf, 0, n);
                }
                out.add(target);
            }
        }
    }

    private static byte[] readSevenZEntry(SevenZFile sevenZ) throws IOException {
        ByteArrayOutputStream baos = new ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while ((n = sevenZ.read(buf)) != -1) baos.write(buf, 0, n);
        return baos.toByteArray();
    }

    private static void unArchiveRar4(File file, File destDir, String canonicalDest, Function1<? super String, Boolean> filter, List<File> out) throws IOException {
        try (Archive archive = new Archive(file)) {
            FileHeader fh;
            while ((fh = archive.nextFileHeader()) != null) {
                if (fh.isDirectory() || fh.getFileName() == null) continue;
                File target = resolveOutputTarget(fh.getFileName(), destDir, canonicalDest, filter);
                if (target == null) continue;
                try (FileOutputStream fos = new FileOutputStream(target)) {
                    archive.extractFile(fh, fos);
                }
                out.add(target);
            }
        } catch (Exception e) {
            throw new IOException("RAR4 extraction failed: " + e.getMessage(), e);
        }
    }

    private static InputStream openDecompressedStream(File file, Format fmt) throws IOException {
        BufferedInputStream bis = new BufferedInputStream(new FileInputStream(file));
        try {
            switch (fmt) {
                case GZIP: return new GZIPInputStream(bis);
                case BZIP2: return new BZip2CompressorInputStream(bis);
                case XZ: return new XZCompressorInputStream(bis);
                default: return bis;
            }
        } catch (IOException e) {
            bis.close();
            throw e;
        }
    }

    private static boolean looksLikeTarHeader(byte[] header, int len) {
        return TarArchiveInputStream.matches(header, len);
    }

    private static String strippedSingleName(String archiveName) {
        String lower = archiveName.toLowerCase();
        if (lower.endsWith(".gz")) return archiveName.substring(0, archiveName.length() - 3);
        if (lower.endsWith(".bz2")) return archiveName.substring(0, archiveName.length() - 4);
        if (lower.endsWith(".xz")) return archiveName.substring(0, archiveName.length() - 3);
        return archiveName.isEmpty() ? "output" : archiveName;
    }

    private static void listCompressedOrTarNames(File file, Format fmt, List<String> out) throws IOException {
        try (InputStream cis = openDecompressedStream(file, fmt)) {
            BufferedInputStream bis = new BufferedInputStream(cis);
            bis.mark(600);
            byte[] probe = new byte[512];
            int pn = bis.readNBytes(probe, 0, probe.length);
            bis.reset();
            if (looksLikeTarHeader(probe, pn)) {
                listTarStreamNames(bis, out);
            } else {
                out.add(strippedSingleName(file.getName()));
            }
        }
    }

    private static void unArchiveCompressedOrTar(File file, Format fmt, File destDir, String canonicalDest, Function1<? super String, Boolean> filter, List<File> out) throws IOException {
        try (InputStream cis = openDecompressedStream(file, fmt)) {
            BufferedInputStream bis = new BufferedInputStream(cis);
            bis.mark(600);
            byte[] probe = new byte[512];
            int pn = bis.readNBytes(probe, 0, probe.length);
            bis.reset();
            if (looksLikeTarHeader(probe, pn)) {
                unArchiveTarStream(bis, destDir, canonicalDest, filter, out);
                return;
            }
            String name = strippedSingleName(file.getName());
            File target = resolveOutputTarget(name, destDir, canonicalDest, filter);
            if (target != null) {
                try (FileOutputStream fos = new FileOutputStream(target)) {
                    bis.transferTo(fos);
                }
                out.add(target);
            }
        }
    }

    private static void listTarStreamNames(InputStream is, List<String> out) throws IOException {
        try (TarArchiveInputStream tis = new TarArchiveInputStream(is)) {
            TarArchiveEntry entry;
            while ((entry = tis.getNextEntry()) != null) {
                if (!entry.isDirectory()) out.add(entry.getName());
            }
        }
    }

    private static void unArchiveTarStream(InputStream is, File destDir, String canonicalDest, Function1<? super String, Boolean> filter, List<File> out) throws IOException {
        try (TarArchiveInputStream tis = new TarArchiveInputStream(is)) {
            TarArchiveEntry entry;
            while ((entry = tis.getNextEntry()) != null) {
                if (entry.isDirectory()) continue;
                File target = resolveOutputTarget(entry.getName(), destDir, canonicalDest, filter);
                if (target == null) continue;
                try (FileOutputStream fos = new FileOutputStream(target)) {
                    copyStream(tis, fos);
                }
                out.add(target);
            }
        }
    }

    private static byte[] readTarStreamEntry(InputStream is, String norm) throws IOException {
        try (TarArchiveInputStream tis = new TarArchiveInputStream(is)) {
            TarArchiveEntry entry;
            while ((entry = tis.getNextEntry()) != null) {
                if (entry.isDirectory()) continue;
                if (matchesEntry(entry.getName(), norm)) {
                    return readAllBytes(tis);
                }
            }
        }
        return new byte[0];
    }

    private static File resolveOutputTarget(String rawName, File destDir, String canonicalDest, Function1<? super String, Boolean> filter) throws IOException {
        String name = normalizeEntryPath(rawName);
        if (name.isEmpty()) return null;
        if (filter != null && !Boolean.TRUE.equals(filter.invoke(name))) return null;
        File target = new File(destDir, name);
        if (!target.getCanonicalPath().startsWith(canonicalDest)) return null;
        File parent = target.getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        return target;
    }

    private static boolean matchesEntry(String candidate, String normTarget) {
        String name = normalizeEntryPath(candidate);
        return normTarget.isEmpty() || name.equals(normTarget) || name.endsWith("/" + normTarget);
    }

    private static List<String> filterNames(List<String> names, Function1<? super String, Boolean> filter) {
        if (filter == null) return names;
        List<String> out = new ArrayList<>();
        for (String n : names) {
            if (Boolean.TRUE.equals(filter.invoke(n))) out.add(n);
        }
        return out;
    }

    private static String normalizeEntryPath(String path) {
        if (path == null) return "";
        String p = path.replace('\\', '/').trim();
        while (p.startsWith("/")) p = p.substring(1);
        return p;
    }

    private static boolean startsWith(byte[] data, int len, byte[] prefix) {
        if (len < prefix.length) return false;
        for (int i = 0; i < prefix.length; i++) {
            if (data[i] != prefix[i]) return false;
        }
        return true;
    }

    private static int readFully(InputStream is, byte[] buf, int maxLen) throws IOException {
        return is.readNBytes(buf, 0, maxLen);
    }

    private static File copyToTempFile(InputStream is) throws IOException {
        File tmp = File.createTempFile("legado_arc_", ".tmp");
        try (InputStream in = is; FileOutputStream fos = new FileOutputStream(tmp)) {
            in.transferTo(fos);
        } catch (IOException e) {
            tmp.delete();
            throw e;
        }
        return tmp;
    }

    private static void copyStream(InputStream is, OutputStream os) throws IOException {
        is.transferTo(os);
    }

    private static byte[] readAllBytes(InputStream is) throws IOException {
        return is.readAllBytes();
    }
}
