package android.util;

import androidx.annotation.Keep;

/**
 * Thin android.util.LruCache alias backed by official Google androidx.collection.LruCache.
 */
@Keep
public class LruCache<K, V> extends androidx.collection.LruCache<K, V> {
    public LruCache(int maxSize) {
        super(maxSize);
    }
}
