package com.edde746.plezy.shared

import android.app.Activity
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AudioFocusManagerTest {
  private var paused = false
  private var resumes = 0

  private fun manager() = AudioFocusManager(
    context = Robolectric.buildActivity(Activity::class.java).setup().get(),
    handler = Handler(Looper.getMainLooper()),
    onPause = { paused = true },
    onResume = {
      paused = false
      resumes++
    },
    isPaused = { paused }
  )

  private fun AudioFocusManager.dispatch(change: Int) {
    val field = AudioFocusManager::class.java.getDeclaredField("audioFocusChangeListener").apply { isAccessible = true }
    (field.get(this) as AudioManager.OnAudioFocusChangeListener).onAudioFocusChange(change)
  }

  @Test
  fun focusTakenWhilePausedIsAskedForAgain() {
    val focus = manager()
    assertFalse("never requested", focus.wasTaken)
    assertTrue(focus.requestAudioFocus())
    paused = true
    focus.dispatch(AudioManager.AUDIOFOCUS_LOSS)
    assertTrue(focus.wasTaken)
    assertTrue(focus.requestAudioFocus())
    assertFalse(focus.wasTaken)
    focus.dispatch(AudioManager.AUDIOFOCUS_LOSS)
    focus.abandonAudioFocus()
    assertFalse("given up on purpose", focus.wasTaken)
  }

  @Test
  fun aPauseDuringTheInterruptionStaysPaused() {
    val focus = manager()
    focus.requestAudioFocus()
    focus.dispatch(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT)
    focus.forgetResume()
    focus.dispatch(AudioManager.AUDIOFOCUS_GAIN)
    assertEquals(0, resumes)

    paused = false
    focus.dispatch(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT)
    focus.dispatch(AudioManager.AUDIOFOCUS_GAIN)
    assertEquals(1, resumes)
  }
}
