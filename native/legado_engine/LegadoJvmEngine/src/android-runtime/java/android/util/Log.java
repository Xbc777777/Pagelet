package android.util;

import java.util.function.Consumer;

public final class Log {
    public static final int VERBOSE = 2;
    public static final int DEBUG = 3;
    public static final int INFO = 4;
    public static final int WARN = 5;
    public static final int ERROR = 6;
    public static final int ASSERT = 7;

    private static volatile Consumer<String> logSink = null;

    private Log() {}

    public static void setLogSink(Consumer<String> sink) {
        logSink = sink;
    }

    public static int v(String tag, String msg) { return 0; }
    public static int v(String tag, String msg, Throwable tr) { return 0; }
    public static int d(String tag, String msg) { return 0; }
    public static int d(String tag, String msg, Throwable tr) { return 0; }
    public static int i(String tag, String msg) { return 0; }
    public static int i(String tag, String msg, Throwable tr) { return 0; }

    public static int w(String tag, String msg) {
        return emit("W", tag, msg, null);
    }

    public static int w(String tag, Throwable tr) {
        return emit("W", tag, tr != null ? tr.toString() : "", tr);
    }

    public static int w(String tag, String msg, Throwable tr) {
        return emit("W", tag, msg, tr);
    }

    public static int e(String tag, String msg) {
        return emit("E", tag, msg, null);
    }

    public static int e(String tag, String msg, Throwable tr) {
        return emit("E", tag, msg, tr);
    }

    private static int emit(String level, String tag, String msg, Throwable tr) {
        StringBuilder sb = new StringBuilder();
        sb.append('[').append(level).append('/').append(tag != null ? tag : "Legado").append("] ");
        if (msg != null) sb.append(msg);
        if (tr != null) {
            if (msg != null && !msg.isEmpty()) sb.append(": ");
            sb.append(tr.getClass().getSimpleName());
            if (tr.getMessage() != null && !tr.getMessage().isEmpty()) {
                sb.append('(').append(tr.getMessage()).append(')');
            }
        }
        String line = sb.toString();
        Consumer<String> sink = logSink;
        if (sink != null) {
            try {
                sink.accept(line);
            } catch (Throwable ignored) {}
        }
        return line.length();
    }
}
