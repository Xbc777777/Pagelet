package android.graphics;

import androidx.annotation.Keep;
import java.util.Locale;

/**
 * Minimal android.graphics.Color bit-operations & standard AOSP 17 named colors.
 */
@Keep
public class Color {
    public static final int BLACK       = 0xFF000000;
    public static final int DKGRAY      = 0xFF444444;
    public static final int GRAY        = 0xFF888888;
    public static final int LTGRAY      = 0xFFCCCCCC;
    public static final int WHITE       = 0xFFFFFFFF;
    public static final int RED         = 0xFFFF0000;
    public static final int GREEN       = 0xFF00FF00;
    public static final int BLUE        = 0xFF0000FF;
    public static final int YELLOW      = 0xFFFFFF00;
    public static final int CYAN        = 0xFF00FFFF;
    public static final int MAGENTA     = 0xFFFF00FF;
    public static final int TRANSPARENT = 0;

    public static int alpha(int color) { return color >>> 24; }
    public static int red(int color) { return (color >> 16) & 0xFF; }
    public static int green(int color) { return (color >> 8) & 0xFF; }
    public static int blue(int color) { return color & 0xFF; }
    public static int rgb(int r, int g, int b) { return 0xFF000000 | ((r & 0xFF) << 16) | ((g & 0xFF) << 8) | (b & 0xFF); }
    public static int argb(int a, int r, int g, int b) { return ((a & 0xFF) << 24) | ((r & 0xFF) << 16) | ((g & 0xFF) << 8) | (b & 0xFF); }

    public static int parseColor(String colorString) {
        if (colorString == null || colorString.isEmpty()) throw new IllegalArgumentException("Unknown color");
        String s = colorString.trim();
        if (s.charAt(0) == '#') {
            long color = Long.parseLong(s.substring(1), 16);
            if (s.length() == 7) {
                color |= 0x00000000FF000000L;
            } else if (s.length() != 9) {
                throw new IllegalArgumentException("Unknown color: " + colorString);
            }
            return (int) color;
        }
        switch (s.toLowerCase(Locale.ROOT)) {
            case "black": return BLACK;
            case "darkgray": case "darkgrey": return DKGRAY;
            case "gray": case "grey": return GRAY;
            case "lightgray": case "lightgrey": return LTGRAY;
            case "white": return WHITE;
            case "red": return RED;
            case "green": return GREEN;
            case "blue": return BLUE;
            case "yellow": return YELLOW;
            case "cyan": case "aqua": return CYAN;
            case "magenta": case "fuchsia": return MAGENTA;
            case "lime": return 0xFF00FF00;
            case "maroon": return 0xFF800000;
            case "navy": return 0xFF000080;
            case "olive": return 0xFF808000;
            case "purple": return 0xFF800080;
            case "silver": return 0xFFC0C0C0;
            case "teal": return 0xFF008080;
            case "transparent": return TRANSPARENT;
            default: throw new IllegalArgumentException("Unknown color: " + colorString);
        }
    }
}
