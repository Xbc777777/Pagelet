package io.legado.app.utils

import androidx.annotation.Keep
import io.legado.app.help.CacheManager

/**
 * 发现按钮信息
 * LEAFLOW-SEAM: Synchronize internal map & dirty flags for safe concurrent explore/action access.
 */
@Keep
class InfoMap(val sourceUrl: String) : MutableMap<String, String> {
    private var actualMap: MutableMap<String, String>
    @Volatile
    var needSave = false
    private var saveTime = 0

    init {
        val cache = CacheManager.get("infoMap_${sourceUrl}")
        actualMap = GSON.fromJsonObject<MutableMap<String, String>>(cache).getOrNull() ?: mutableMapOf()
    }

    /**
     * time 保存时间 单位为秒
     */
    @JvmOverloads
    @Synchronized
    fun save(time: Int = 0, need: Boolean = true) {
        needSave = need
        saveTime = time
    }

    fun saveNow() {
        val (json, ttl) = synchronized(this) {
            needSave = false
            GSON.toJson(LinkedHashMap(actualMap)) to saveTime
        }
        CacheManager.put("infoMap_${sourceUrl}", json, ttl)
    }

    @Synchronized
    fun get(): MutableMap<String, String> {
        return LinkedHashMap(actualMap)
    }

    @Synchronized
    fun set(value: Map<String, String>) {
        actualMap = LinkedHashMap(value)
    }

    @Synchronized override fun get(key: String) = actualMap[key]
    @Synchronized override fun put(key: String, value: String) = actualMap.put(key, value)
    @Synchronized override fun remove(key: String) = actualMap.remove(key)
    @Synchronized override fun putAll(from: Map<out String, String>) = actualMap.putAll(from)
    @Synchronized override fun containsKey(key: String) = actualMap.containsKey(key)
    @Synchronized override fun containsValue(value: String) = actualMap.containsValue(value)
    override val size @Synchronized get() = actualMap.size
    override val entries @Synchronized get() = LinkedHashMap(actualMap).entries
    override val keys @Synchronized get() = LinkedHashSet(actualMap.keys)
    override val values @Synchronized get() = ArrayList(actualMap.values)
    @Synchronized override fun isEmpty() = actualMap.isEmpty()
    @Synchronized override fun clear() = actualMap.clear()
}
