package android.os;

import androidx.annotation.Keep;

@Keep
public final class Build {
    public static final String BRAND = "Apple";
    public static final String MANUFACTURER = "Apple";
    public static final String MODEL = "iPhone";
    public static final String DEVICE = "iPhone";
    public static final String PRODUCT = "Leaflow";
    public static final String HARDWARE = "arm64";
    public static final String DISPLAY = "Leaflow";
    public static final String ID = "UP1A.231005.007";
    public static final String TAGS = "release-keys";
    public static final String TYPE = "user";
    public static final String USER = "leaflow";
    public static final String HOST = "ios";
    public static final String BOARD = "arm64";
    public static final String BOOTLOADER = "unknown";
    public static final String FINGERPRINT = "Apple/Leaflow/iPhone:14/UP1A.231005.007/1:user/release-keys";
    public static final String[] SUPPORTED_ABIS = new String[] { "arm64-v8a" };
    public static final String[] SUPPORTED_64_BIT_ABIS = new String[] { "arm64-v8a" };
    public static final String[] SUPPORTED_32_BIT_ABIS = new String[0];

    @Keep
    public static final class VERSION {
        public static final String RELEASE = "14";
        public static final int SDK_INT = 34;
        public static final String CODENAME = "REL";
        public static final String INCREMENTAL = "1";
        public static final String BASE_OS = "";
        public static final String SECURITY_PATCH = "2024-01-01";
    }

    @Keep
    public static final class VERSION_CODES {
        public static final int LOLLIPOP = 21;
        public static final int LOLLIPOP_MR1 = 22;
        public static final int M = 23;
        public static final int N = 24;
        public static final int N_MR1 = 25;
        public static final int O = 26;
        public static final int O_MR1 = 27;
        public static final int P = 28;
        public static final int Q = 29;
        public static final int R = 30;
        public static final int S = 31;
        public static final int S_V2 = 32;
        public static final int TIRAMISU = 33;
        public static final int UPSIDE_DOWN_CAKE = 34;
        public static final int VANILLA_ICE_CREAM = 35;
    }

    private Build() {}
}
