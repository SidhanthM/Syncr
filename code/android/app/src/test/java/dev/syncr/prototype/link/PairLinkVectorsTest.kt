package dev.syncr.prototype.link

import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

/** The shared pairing link vectors (`code/shared/link-v1/pair-link-v1.json`) as this phone reads them; the Mac check runs the same file. */
class PairLinkVectorsTest {
    private val table = JSONObject(File("../../shared/link-v1/pair-link-v1.json").canonicalFile.readText())
    private fun rows(name: String) = table.getJSONArray(name).let { a -> (0 until a.length()).map { a.getJSONObject(it) } }

    private fun expected(code: JSONObject) = PairLink(
        code.getString("host"), code.getInt("port"), code.getString("mac_id"), code.getString("name").ifEmpty { "your Mac" },
        if (code.isNull("expires")) null else code.getLong("expires"),
    )

    @Test fun everyLinkReadsAsItDidBeforeTheCoreHadTheRule() {
        val failures = ArrayList<String>()
        for (row in rows("parse")) {
            val name = row.getString("name")
            val key = if (row.has("phone_before")) "phone_before" else "expect"
            val got = runCatching { PairLink.parse(row.getString("text")) }
            when (row.opt(key) as? String) {
                // `"".toInt()` after a vacuous all-digits test: parse threw, and MainActivity calls it on the UI thread.
                "throws" -> if (got.exceptionOrNull() !is NumberFormatException) failures += "$name: did not throw ($got)"
                // 64 UTF-16 units ended between the two halves of a pair.
                "splits-a-pair" -> if (got.getOrNull()?.name?.let { it.length == 64 && it.last().isHighSurrogate() } != true) failures += "$name: $got"
                else -> {
                    val want = if (row.isNull(key)) null else expected(row.getJSONObject(key))
                    if (got.isFailure || got.getOrNull() != want) failures += "$name: got $got, wanted $want"
                }
            }
        }
        assertEquals(emptyList<String>(), failures)
    }

    /** The links a Mac writes, percent-encoding every byte that is not an ASCII letter, digit or `-._~`, read by this phone's parser. */
    @Test fun thisPhoneReadsEveryBuiltLinkBackAsItsCode() {
        for (row in rows("build")) assertEquals(row.getString("name"), expected(row.getJSONObject("code")), PairLink.parse(row.getString("url")))
    }
}
