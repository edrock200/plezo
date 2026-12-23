package com.edde746.plezy.libass.media

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class LoadedTrackForTest {
  private val loaded = mapOf("3" to "english", "ext" to "french")

  @Test
  fun matchesTheIdWithAndWithoutMedia3sPrefix() {
    assertEquals("english", loadedTrackFor("3", loaded))
    assertEquals("english", loadedTrackFor("0:3", loaded))
    assertEquals("french", loadedTrackFor("1:ext", loaded))
  }

  @Test
  fun aSelectedTrackWhoseScriptHasNotArrivedIsNotAnotherTrack() {
    assertNull(loadedTrackFor("2:other", loaded))
    assertNull(loadedTrackFor(null, loaded))
  }
}
