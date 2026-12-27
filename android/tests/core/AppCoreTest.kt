package cc.chenx.flclash.core

import com.google.gson.JsonParser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class AppCoreTest {
    @Test
    fun `the default build calls the Go core`() {
        assertFalse(AppCore.isConcord)
    }

    @Test
    fun `go init params become concord core init params`() {
        val init = JsonParser.parseString(concordInitParams("""{"home-dir":"/data/x/files","version":34}""")).asJsonObject
        assertEquals("/data/x/files", init.get("home").asString)
        assertEquals(34, init.get("sdkInt").asInt)
        assertEquals(2, init.size())
        assertThrows(IllegalArgumentException::class.java) { concordInitParams("""{"version":34}""") }
    }

    @Test
    fun `go setup params become a replay with the legacy selection and test url`() {
        val replay =
            JsonParser.parseString(
                concordReplay("""{"test-url":"https://t.example/gen_204","selected-map":{"G":"a","H":"b"}}"""),
            ).asJsonObject
        assertEquals(0, replay.getAsJsonObject("platform").size())
        val legacy = replay.getAsJsonObject("legacy")
        assertEquals("a", legacy.getAsJsonObject("selection").get("G").asString)
        assertEquals("b", legacy.getAsJsonObject("selection").get("H").asString)
        assertEquals("https://t.example/gen_204", legacy.getAsJsonObject("options").get("testUrl").asString)
        val bare = JsonParser.parseString(concordReplay("{}")).asJsonObject.getAsJsonObject("legacy")
        assertEquals(0, bare.getAsJsonObject("selection").size())
        assertEquals("", bare.getAsJsonObject("options").get("testUrl").asString)
    }

    @Test
    fun `go tun options split into concord tun start lists`() {
        val dual =
            concordTunOptions(
                Core.TunOptions("gvisor", "198.18.0.1/30,fdfe:dcba:9876::1/126", "198.18.0.2,fdfe:dcba:9876::2", 9000, false, false, "bbr"),
            )
        assertEquals(listOf("198.18.0.1/30", "fdfe:dcba:9876::1/126"), dual.address)
        assertEquals(listOf("198.18.0.2", "fdfe:dcba:9876::2"), dual.dns)
        assertEquals(9000, dual.mtu)
        assertEquals("bbr", dual.congestionController)
        val hijack = concordTunOptions(Core.TunOptions("system", "198.18.0.1/30", "0.0.0.0", 1500, true, true, ""))
        assertEquals(listOf("0.0.0.0"), hijack.dns)
        assertNull(hijack.congestionController)
        assertEquals(mapOf("kind" to "inherited", "handle" to 7L), hijack.params(7L)["source"])
    }

    @Test
    fun `go traffic json reads up and down`() {
        assertEquals(12L to 34L, parseGoTraffic("""{"up":12,"down":34}"""))
    }
}
