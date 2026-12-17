package android.webkit;

import androidx.annotation.Keep;
import java.util.function.Supplier;

@Keep
public final class WebSettings {
    public static final int LOAD_DEFAULT = -1;
    public static final int LOAD_CACHE_ELSE_NETWORK = 1;
    public static final int LOAD_NO_CACHE = 2;
    public static final int LOAD_CACHE_ONLY = 3;

    private static final String FALLBACK_UA =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

    private static volatile Supplier<String> userAgentSupplier = () -> FALLBACK_UA;

    private WebSettings() {}

    public static void setUserAgentSupplier(Supplier<String> supplier) {
        if (supplier != null) {
            userAgentSupplier = supplier;
        }
    }

    public static String getDefaultUserAgent(Object context) {
        try {
            String ua = userAgentSupplier.get();
            if (ua != null && !ua.isEmpty()) return ua;
        } catch (Throwable ignored) {}
        return FALLBACK_UA;
    }
}
