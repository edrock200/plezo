package com.edde746.plezy.shared

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler

class AudioFocusManager(
  context: Context,
  private val handler: Handler,
  private val onPause: () -> Unit,
  private val onResume: () -> Unit,
  private val isPaused: () -> Boolean,
  private val log: (String) -> Unit = { message -> PlayerDebugLog.d(TAG) { message } },
  private val contentType: Int = AudioAttributes.CONTENT_TYPE_MOVIE
) {
  companion object {
    private const val TAG = "AudioFocusManager"
  }

  private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
  private var audioFocusRequest: AudioFocusRequest? = null
  @Volatile private var hasAudioFocus: Boolean = false

  @Volatile private var requested: Boolean = false

  /**
   * Another app took the focus, perhaps while this player was paused: a resume
   * has to ask for it again, or both play and calls no longer pause this one.
   */
  val wasTaken: Boolean get() = requested && !hasAudioFocus
  var wasPlayingBeforeFocusLoss: Boolean = false
    private set

  private val audioFocusChangeListener = AudioManager.OnAudioFocusChangeListener { focusChange ->
    when (focusChange) {
      AudioManager.AUDIOFOCUS_GAIN -> {
        log("Focus gained")
        hasAudioFocus = true
        if (wasPlayingBeforeFocusLoss) {
          onResume()
          wasPlayingBeforeFocusLoss = false
        }
      }
      AudioManager.AUDIOFOCUS_LOSS -> {
        log("Focus lost permanently")
        hasAudioFocus = false
        wasPlayingBeforeFocusLoss = !isPaused()
        onPause()
      }
      AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
        log("Focus lost transiently")
        hasAudioFocus = false
        wasPlayingBeforeFocusLoss = !isPaused()
        onPause()
      }
      AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
        log("Focus lost transiently (can duck)")
      }
    }
  }

  fun requestAudioFocus(): Boolean {
    PlayerDebugLog.d(TAG) { "Requesting audio focus" }
    requested = true

    val result = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      val focusRequest = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
        .setAudioAttributes(
          AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(contentType)
            .build()
        )
        .setOnAudioFocusChangeListener(audioFocusChangeListener, handler)
        .build()

      audioFocusRequest = focusRequest
      audioManager.requestAudioFocus(focusRequest)
    } else {
      @Suppress("DEPRECATION")
      audioManager.requestAudioFocus(
        audioFocusChangeListener,
        AudioManager.STREAM_MUSIC,
        AudioManager.AUDIOFOCUS_GAIN
      )
    }

    hasAudioFocus = (result == AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
    PlayerDebugLog.d(TAG) { "Audio focus request result: $result, granted: $hasAudioFocus" }
    return hasAudioFocus
  }

  fun abandonAudioFocus() {
    PlayerDebugLog.d(TAG) { "Abandoning audio focus" }

    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      audioFocusRequest?.let { audioManager.abandonAudioFocusRequest(it) }
      audioFocusRequest = null
    } else {
      @Suppress("DEPRECATION")
      audioManager.abandonAudioFocus(audioFocusChangeListener)
    }

    hasAudioFocus = false
    requested = false
    wasPlayingBeforeFocusLoss = false
  }

  /** The user paused: focus coming back does not start playback. */
  fun forgetResume() {
    wasPlayingBeforeFocusLoss = false
  }

  fun release() {
    abandonAudioFocus()
  }
}
