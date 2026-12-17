package com.leaflow.legado.bridge;

import io.legado.app.utils.EncodingDetect;
import io.legado.app.utils.Utf8BomUtils;
import okhttp3.MediaType;

import java.nio.charset.Charset;
import java.nio.charset.StandardCharsets;
import java.util.Locale;

/**
 * Thin 1:1 delegate to upstream Legado charset resolution (OkHttpUtils.kt:79-95 + EncodingDetect.kt + ICU4J).
 *
 * Priority (matching verbatim upstream OkHttpUtils.ResponseBody.text):
 *   1. UTF BOM (UTF-8 / UTF-16BE / UTF-16LE)
 *   2. Explicit book-source charset hint (e.g. `{"charset":"gbk"}`)
 *   3. HTTP Content-Type header charset (via OkHttp MediaType)
 *   4. Upstream EncodingDetect.getHtmlEncode(bytes) (Jsoup DOM <meta> + ICU4J CharsetDetector)
 */
public final class ResponseCharsetDecoder {
    private ResponseCharsetDecoder() {}

    public static String decode(byte[] rawBytes, String explicitCharset, String contentTypeHeader) {
        if (rawBytes == null || rawBytes.length == 0) return "";

        // 0. UTF-16 BOMs (UTF-8 BOM is stripped by upstream Utf8BomUtils)
        if (rawBytes.length >= 2) {
            int b0 = rawBytes[0] & 0xFF;
            int b1 = rawBytes[1] & 0xFF;
            if (b0 == 0xFE && b1 == 0xFF) {
                return new String(rawBytes, 2, rawBytes.length - 2, StandardCharsets.UTF_16BE);
            }
            if (b0 == 0xFF && b1 == 0xFE) {
                return new String(rawBytes, 2, rawBytes.length - 2, StandardCharsets.UTF_16LE);
            }
        }

        byte[] data = Utf8BomUtils.INSTANCE.removeUTF8BOM(rawBytes);

        // 1. Explicit source charset (1:1 OkHttpUtils.kt:83-85)
        Charset explicit = resolveCharset(explicitCharset);
        if (explicit != null) {
            return new String(data, explicit);
        }

        // 2. HTTP Content-Type header charset (routed through resolveCharset so gb2312 -> GB18030, utf8 -> UTF-8)
        if (contentTypeHeader != null && !contentTypeHeader.isEmpty()) {
            try {
                MediaType mt = MediaType.parse(contentTypeHeader);
                if (mt != null) {
                    String rawParam = mt.parameter("charset");
                    Charset resolvedParam = resolveCharset(rawParam);
                    if (resolvedParam != null) {
                        return new String(data, resolvedParam);
                    }
                    Charset headerCs = mt.charset();
                    if (headerCs != null) {
                        Charset upgraded = resolveCharset(headerCs.name());
                        return new String(data, upgraded != null ? upgraded : headerCs);
                    }
                }
            } catch (Exception ignored) {
            }
        }

        // 3. Upstream Jsoup <meta> + ICU4J CharsetDetector (1:1 OkHttpUtils.kt:93-94)
        String detectedName = EncodingDetect.INSTANCE.getHtmlEncode(data);
        Charset detected = resolveCharset(detectedName);
        return new String(data, detected != null ? detected : StandardCharsets.UTF_8);
    }

    public static String detectEncode(byte[] rawBytes) {
        if (rawBytes == null || rawBytes.length == 0) return "UTF-8";
        return EncodingDetect.INSTANCE.getEncode(rawBytes);
    }

    private static Charset resolveCharset(String rawName) {
        if (rawName == null) return null;
        String name = rawName.trim().replace("\"", "").replace("'", "");
        if (name.isEmpty()) return null;
        String lower = name.toLowerCase(Locale.ROOT);
        if (lower.equals("gb2312") || lower.equals("gbk") || lower.equals("gb_2312")
                || lower.equals("gb2312-80") || lower.equals("csgb2312") || lower.equals("x-gbk")) {
            return safeCharset("GB18030", "GBK");
        }
        if (lower.equals("utf8")) return StandardCharsets.UTF_8;
        if (lower.equals("latin1") || lower.equals("latin-1")) return StandardCharsets.ISO_8859_1;
        return safeCharset(name, null);
    }

    private static Charset safeCharset(String primary, String fallback) {
        try {
            return Charset.forName(primary);
        } catch (Exception ignored) {
        }
        if (fallback != null) {
            try {
                return Charset.forName(fallback);
            } catch (Exception ignored) {
            }
        }
        return null;
    }
}
