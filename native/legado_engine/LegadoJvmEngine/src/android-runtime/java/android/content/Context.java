package android.content;

import java.io.File;
import java.util.function.IntFunction;
import java.util.function.Supplier;

public class Context {
    public static final int MODE_PRIVATE = 0;

    private static volatile Supplier<File> dataDirSupplier = () -> {
        String tmp = System.getProperty("java.io.tmpdir", "/tmp");
        File dir = new File(tmp, "legado-jvm-data");
        dir.mkdirs();
        return dir;
    };

    private static volatile IntFunction<String> stringResolver = resId -> "Error(" + resId + ")";

    public static void setDataDirSupplier(Supplier<File> supplier) {
        if (supplier != null) {
            dataDirSupplier = supplier;
        }
    }

    public static void setStringResolver(IntFunction<String> resolver) {
        if (resolver != null) {
            stringResolver = resolver;
        }
    }

    private File baseDir() {
        File dir = dataDirSupplier.get();
        if (dir != null) {
            if (!dir.exists()) {
                dir.mkdirs();
            }
            try {
                return dir.getCanonicalFile();
            } catch (Throwable ignored) {
                return dir;
            }
        }
        return dir;
    }

    public File getCacheDir() {
        File d = new File(baseDir(), "cache");
        d.mkdirs();
        return d;
    }

    public File getExternalCacheDir() {
        File d = new File(baseDir(), "ext_cache");
        d.mkdirs();
        return d;
    }

    public File getFilesDir() {
        File d = new File(baseDir(), "files");
        d.mkdirs();
        return d;
    }

    public File getExternalFilesDir(String type) {
        File base = getFilesDir();
        if (type == null || type.isEmpty()) {
            return base;
        }
        File d = new File(base, type);
        d.mkdirs();
        return d;
    }

    public String getPackageName() {
        return "io.legado.app";
    }

    public Context getApplicationContext() {
        return this;
    }

    public String getString(int resId) {
        return stringResolver.apply(resId);
    }

    public String getString(int resId, Object... formatArgs) {
        String template = getString(resId);
        if (formatArgs == null || formatArgs.length == 0) {
            return template;
        }
        try {
            return String.format(template, formatArgs);
        } catch (Throwable ignored) {
            return template;
        }
    }
}
