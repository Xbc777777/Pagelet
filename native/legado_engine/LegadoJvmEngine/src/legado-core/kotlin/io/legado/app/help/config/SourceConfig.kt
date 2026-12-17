package io.legado.app.help.config

import io.legado.app.help.CacheManager

// LEAFLOW-SEAM: Backed by CacheManager KV instead of Android FileSharedPreferences
object SourceConfig {
    private const val PREFIX = "sourceConfig_"

    fun setBookScore(origin: String, name: String, author: String, score: Int) {
        val preScore = getBookScore(origin, name, author)
        val newScore = if (preScore != 0) score - preScore else score
        CacheManager.put("$PREFIX$origin", (getSourceScore(origin) + newScore).toString())
        CacheManager.put("$PREFIX${origin}_${name}_${author}", score.toString())
    }

    fun getBookScore(origin: String, name: String, author: String): Int {
        return CacheManager.get("$PREFIX${origin}_${name}_${author}")?.toIntOrNull() ?: 0
    }

    fun getSourceScore(origin: String): Int {
        return CacheManager.get("$PREFIX$origin")?.toIntOrNull() ?: 0
    }

    fun removeSource(origin: String) {
        CacheManager.delete("$PREFIX$origin")
        CacheManager.deleteMemoryByPrefix("$PREFIX$origin")
    }
}
