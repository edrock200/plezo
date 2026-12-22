package com.edde746.plezy.shared

import android.os.SystemClock
import android.view.KeyCharacterMap
import android.view.KeyEvent

/**
 * Drops the Pause a TV box sends to itself while HDMI renegotiates after a
 * display mode switch (Silo Android #1182 / #1312: a Fire TV Cube behind an AV
 * receiver, about half a second after the switch).
 *
 * The media-session route is already covered on the Dart side
 * (`FrameRateMatcher.suppressesMediaPause`); this covers the same Pause arriving
 * as a window key. Fire OS leaves the key's input source unset, so what
 * identifies it is that no input device is behind it. Play/Pause toggles and
 * keys from a remote or keyboard pass through.
 */
object DisplayModeSwitchGuard {
  private const val TAG = "DisplayModeSwitchGuard"

  /** How long after a mode switch a system Pause counts as noise. */
  const val SETTLE_WINDOW_MS = 3_000L

  @Volatile
  private var lastSwitchAtMs: Long? = null

  /** A switch was requested, or the display just landed on the requested mode. */
  fun markSwitched(nowMs: Long = SystemClock.elapsedRealtime()) {
    lastSwitchAtMs = nowMs
  }

  fun reset() {
    lastSwitchAtMs = null
  }

  fun shouldDrop(event: KeyEvent, nowMs: Long = SystemClock.elapsedRealtime()): Boolean {
    if (event.keyCode != KeyEvent.KEYCODE_MEDIA_PAUSE) return false
    if (event.deviceId != KeyCharacterMap.VIRTUAL_KEYBOARD) return false
    val at = lastSwitchAtMs ?: return false
    if (nowMs - at !in 0 until SETTLE_WINDOW_MS) return false
    if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
      PlayerDebugLog.d(TAG) { "dropped a system Pause ${nowMs - at}ms after a display mode switch" }
    }
    return true
  }
}
