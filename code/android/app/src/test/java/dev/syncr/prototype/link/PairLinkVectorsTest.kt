package dev.syncr.prototype.link

import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

/** The shared pairing link vectors (`code/shared/link-v1/pair-link-v1.json`) through the app's own door to the core's reader. */
class PairLinkVectorsTest {
    private val table = JSONObject(File("../../shared/link-v1/pair-link-v1.json").canonicalFile.readText())
    private fun rows(name: String) = table.getJSONArray(name).let { a -> (0 until a.length()).map { a.getJSONObject(it) } }

    private fun expected(code: JSONObject) = PairLink(
        code.getString("host"), code.getInt("port"), code.getString("mac_id"), code.getString("name").ifEmpty { "your Mac" },
        if (code.isNull("expires")) null else code.getLong("expires"),
    )

    @Test fun everyLinkReadsAsTheTableSays() {
        val failures = ArrayList<String>()
        for (row in rows("parse")) {
            val got = PairLink.parse(row.getString("text"))
            val want = if (row.isNull("expect")) null else expected(row.getJSONObject("expect"))
            if (got != want) failures += "${row.getString("name")}: got $got, wanted $want"
        }
        assertEquals(emptyList<String>(), failures)
    }

    /** A phone not yet updated, scanning today's Mac: every byte outside `A-Z a-z 0-9 -._~` is escaped, and it reads the same code. */
    @Test fun aPhoneOfAnOlderBuildReadsEveryBuiltLinkBackAsItsCode() {
        val builds = rows("build")
        for (row in builds) {
            val read = OlderPhonePairLink.parse(row.getString("url"))
            assertEquals(row.getString("name"), expected(row.getJSONObject("code")), read?.let { PairLink(it.host, it.port, it.macId, it.name, it.expiresAt) })
        }
    }
}
