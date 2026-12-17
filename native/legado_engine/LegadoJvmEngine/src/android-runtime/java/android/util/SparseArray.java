package android.util;

import androidx.annotation.Keep;
import androidx.collection.SparseArrayCompat;

/**
 * Thin android.util.SparseArray alias backed by official Google androidx.collection.SparseArrayCompat.
 */
@Keep
public class SparseArray<E> extends SparseArrayCompat<E> {
    public SparseArray() {
        super();
    }

    public SparseArray(int initialCapacity) {
        super(initialCapacity);
    }

    public void set(int key, E value) {
        put(key, value);
    }

    public boolean contains(int key) {
        return containsKey(key);
    }

    @Override
    public SparseArray<E> clone() {
        SparseArray<E> copy = new SparseArray<>(size());
        copy.putAll(this);
        return copy;
    }
}
