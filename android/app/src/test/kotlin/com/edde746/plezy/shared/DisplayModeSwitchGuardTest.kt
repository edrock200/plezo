package com.edde746.plezy.shared

import android.view.InputDevice
import android.view.KeyCharacterMap
import android.view.KeyEvent
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class DisplayModeSwitchGuardTest {
  @After
  fun tearDown() = DisplayModeSwitchGuard.reset()

  private fun key(
    code: Int = KeyEvent.KEYCODE_MEDIA_PAUSE,
    device: Int = KeyCharacterMap.VIRTUAL_KEYBOARD,
    source: Int = InputDevice.SOURCE_UNKNOWN,
    action: Int = KeyEvent.ACTION_DOWN
  ) = KeyEvent(0L, 0L, action, code, 0, 0, device, 0, 0, source)

  private fun dropped(event: KeyEvent, nowMs: Long = 10_500L) = DisplayModeSwitchGuard.shouldDrop(event, nowMs)

  @Test
  fun dropsOnlyASystemPauseAfterASwitch() {
    DisplayModeSwitchGuard.markSwitched(nowMs = 10_000L)

    assertTrue(dropped(key()))
    assertTrue(dropped(key(action = KeyEvent.ACTION_UP)))
    assertTrue(dropped(key(source = InputDevice.SOURCE_HDMI)))
    assertFalse(dropped(key(device = 3, source = InputDevice.SOURCE_KEYBOARD)))
    assertFalse(dropped(key(KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE)))
    assertFalse(dropped(key(KeyEvent.KEYCODE_MEDIA_PLAY)))
  }

  @Test
  fun passesEverythingOutsideTheWindow() {
    assertFalse(dropped(key()))

    DisplayModeSwitchGuard.markSwitched(nowMs = 10_000L)
    assertTrue(dropped(key(), nowMs = 12_999L))
    assertFalse(dropped(key(), nowMs = 13_000L))

    // The display landing on the mode later starts the window again.
    DisplayModeSwitchGuard.markSwitched(nowMs = 14_000L)
    assertTrue(dropped(key(), nowMs = 14_500L))
  }
}
