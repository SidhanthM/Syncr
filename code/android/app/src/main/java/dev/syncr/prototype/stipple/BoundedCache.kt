package dev.syncr.prototype.stipple

/** A least-recently-used cache capped by the total size of what it holds (mask images), safe to share between threads. */
class BoundedCache<K, V>(private val capBytes: Long, private val sizeOf: (V) -> Long) {
    private val map = LinkedHashMap<K, V>(16, 0.75f, true)
    private var bytes = 0L

    @Synchronized operator fun get(key: K): V? = map[key]

    @Synchronized fun put(key: K, value: V) {
        map.put(key, value)?.let { bytes -= sizeOf(it) }
        bytes += sizeOf(value)
        val it = map.entries.iterator()
        while (bytes > capBytes && map.size > 1 && it.hasNext()) {
            val e = it.next()
            if (e.key == key) continue
            bytes -= sizeOf(e.value); it.remove()
        }
    }

    @get:Synchronized val size: Int get() = map.size
    @get:Synchronized val totalBytes: Long get() = bytes
}
