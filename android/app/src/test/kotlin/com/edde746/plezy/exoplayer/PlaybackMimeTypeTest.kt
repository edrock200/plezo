package com.edde746.plezy.exoplayer

import androidx.media3.common.MimeTypes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PlaybackMimeTypeTest {

  @Test
  fun livePlaybackIsAlwaysHls() {
    assertEquals(MimeTypes.APPLICATION_M3U8, playbackMimeType(isLive = true))
  }

  @Test
  fun nonLivePlaybackUsesNormalSourceInference() {
    assertNull(playbackMimeType(isLive = false))
  }

  @Test
  fun rawTransportStreamsAreNotPlaylists() {
    assertEquals(true, isTransportStreamUrl("http://tv.example/live/u/p/7.ts?token=a"))
    assertEquals(false, isTransportStreamUrl("https://tv.example/live/7.m3u8"))
    assertEquals(false, isTransportStreamUrl("https://tv.example/start?file=7.ts"))
  }
}
