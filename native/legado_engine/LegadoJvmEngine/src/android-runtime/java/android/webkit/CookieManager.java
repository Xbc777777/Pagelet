package android.webkit;

import androidx.annotation.Keep;
import okhttp3.Cookie;
import okhttp3.HttpUrl;

import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Locale;
import java.util.Set;

/**
 * Pure Android WebView CookieManager adapter (ZERO io.legado.* and ZERO com.leaflow.* imports).
 *
 * Delegates RFC 6265 Set-Cookie parsing (Max-Age, Expires, HTTP dates, persistent/expired detection)
 * directly to official OkHttp {@link okhttp3.Cookie#parse(HttpUrl, String)} and forwards all storage
 * and platform WKHTTPCookieStore mirroring through {@link Bridge}.
 */
@Keep
public final class CookieManager {
    public interface Bridge {
        String getCookie(String url);
        boolean hasCookies();
        void setCookie(String url, String kvCookie, boolean isPersistent);
        void removeCookieKey(String url, String cookieName);
        void removeAllCookies();
        void removeSessionCookies();
    }

    private static final CookieManager INSTANCE = new CookieManager();
    private static final Set<String> RFC6265_ATTRS = Set.of(
            "max-age", "expires", "path", "domain", "samesite", "priority", "httponly", "secure", "partitioned"
    );

    private volatile boolean acceptCookie = true;
    private static volatile Bridge bridge = null;

    private CookieManager() {}

    public static CookieManager getInstance() { return INSTANCE; }
    public static void installBridge(Bridge b) { bridge = b; }

    public void setAcceptCookie(boolean accept) { this.acceptCookie = accept; }
    public boolean acceptCookie() { return acceptCookie; }

    public boolean hasCookies() {
        Bridge b = bridge;
        return b != null && b.hasCookies();
    }

    public String getCookie(String url) {
        if (url == null || url.isEmpty()) return "";
        Bridge b = bridge;
        return b != null ? b.getCookie(url) : "";
    }

    public void setCookie(String url, String value) { setCookie(url, value, (Object) null); }
    public void setCookie(String url, String value, ValueCallback<Boolean> callback) { setCookie(url, value, (Object) callback); }

    public void setCookie(String url, String value, Object callback) {
        if (!acceptCookie || url == null || url.isEmpty() || value == null || value.isEmpty()) {
            invokeBooleanCallback(callback, false);
            return;
        }
        String raw = value.trim();
        HttpUrl httpUrl = normalizeHttpUrl(url);
        Cookie okCookie = httpUrl != null ? Cookie.parse(httpUrl, raw) : null;

        final List<String> names;
        final String kvString;
        final boolean isExpired;
        final boolean isPersistent;

        // If raw is a multi-pair cookie header (`a=1; b=2`) without RFC 6265 attributes, keep all pairs.
        List<String> multiPairs = parseMultiPairShorthand(raw);
        if (multiPairs != null) {
            names = new ArrayList<>(multiPairs.size());
            for (String p : multiPairs) names.add(p.substring(0, p.indexOf('=')));
            kvString = String.join("; ", multiPairs);
            isExpired = false;
            isPersistent = false;
        } else if (okCookie != null) {
            names = Collections.singletonList(okCookie.name());
            kvString = okCookie.name() + "=" + okCookie.value();
            isExpired = okCookie.expiresAt() <= System.currentTimeMillis();
            isPersistent = !isExpired && okCookie.persistent();
        } else {
            invokeBooleanCallback(callback, false);
            return;
        }

        Bridge b = bridge;
        if (isExpired) {
            if (b != null) {
                for (String name : names) {
                    b.removeCookieKey(url, name);
                }
            }
            invokeBooleanCallback(callback, true);
            return;
        }
        if (b != null) b.setCookie(url, kvString, isPersistent);
        invokeBooleanCallback(callback, true);
    }

    private static HttpUrl normalizeHttpUrl(String url) {
        HttpUrl parsed = HttpUrl.parse(url);
        if (parsed != null) return parsed;
        String trimmed = url.trim();
        if (trimmed.startsWith(".")) trimmed = trimmed.substring(1);
        return HttpUrl.parse("https://" + trimmed);
    }

    /** Detects non-standard WebView shorthand `k1=v1; k2=v2` (2+ pairs, zero RFC 6265 attributes). */
    private static List<String> parseMultiPairShorthand(String raw) {
        if (raw.indexOf(';') < 0) return null;
        String[] parts = raw.split(";");
        List<String> pairs = new ArrayList<>(parts.length);
        for (int i = 0; i < parts.length; i++) {
            String p = parts[i].trim();
            if (p.isEmpty()) continue;
            int eq = p.indexOf('=');
            String name = (eq >= 0 ? p.substring(0, eq) : p).trim();
            if (i >= 1 && RFC6265_ATTRS.contains(name.toLowerCase(Locale.ROOT))) {
                return null; // Standard Set-Cookie with attributes -> delegate to OkHttp Cookie.parse
            }
            if (eq <= 0 || name.isEmpty()) return null;
            pairs.add(name + "=" + p.substring(eq + 1).trim());
        }
        return pairs.size() >= 2 ? pairs : null;
    }

    public void removeAllCookies(ValueCallback<Boolean> callback) { removeAllCookies((Object) callback); }

    public void removeAllCookies(Object callback) {
        Bridge b = bridge;
        if (b != null) b.removeAllCookies();
        invokeBooleanCallback(callback, true);
    }

    public void removeSessionCookies(ValueCallback<Boolean> callback) { removeSessionCookies((Object) callback); }

    public void removeSessionCookies(Object callback) {
        Bridge b = bridge;
        if (b != null) b.removeSessionCookies();
        invokeBooleanCallback(callback, true);
    }

    public void flush() {}

    @SuppressWarnings("unchecked")
    private static void invokeBooleanCallback(Object callback, boolean result) {
        if (callback == null) return;
        if (callback instanceof ValueCallback) {
            try { ((ValueCallback<Boolean>) callback).onReceiveValue(result); } catch (Throwable ignored) {}
            return;
        }
        try {
            Method m = callback.getClass().getMethod("onReceiveValue", Object.class);
            m.setAccessible(true);
            m.invoke(callback, result);
        } catch (Throwable ignored) {}
    }
}
