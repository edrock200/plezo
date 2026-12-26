package com.edde746.plezy.iptv

import android.content.Context
import android.media.AudioAttributes as PlatformAudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.extractor.ts.DefaultTsPayloadReaderFactory
import com.edde746.plezy.exoplayer.PlezyRenderersFactory
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry

/**
 * IPTV multiview: up to four small ExoPlayers at once, each drawing into its own Flutter texture
 * (the main video player owns one native surface, so it cannot show several streams).
 *
 * Only the tile Dart marks as the audio tile plays sound; the others run at volume 0. Audio focus
 * is taken once for the whole multiview (each ExoPlayer taking it would make them pause each other).
 * Stream addresses carry IPTV logins: they are never logged.
 */
@OptIn(UnstableApi::class)
class MultiviewPlugin :
  FlutterPlugin,
  MethodChannel.MethodCallHandler,
  EventChannel.StreamHandler {

  companion object {
    private const val TAG = "MultiviewPlugin"
    private const val METHOD_CHANNEL = "com.plezy/multiview"
    private const val EVENT_CHANNEL = "com.plezy/multiview/events"
    private const val MAX_TILES = 4
  }

  private class Tile(
    val id: Int,
    val player: ExoPlayer,
    val producer: TextureRegistry.SurfaceProducer,
    val trackSelector: DefaultTrackSelector
  ) {
    var volume = 0f
    var width = 0
    var height = 0
  }

  private var context: Context? = null
  private var textures: TextureRegistry? = null
  private var methodChannel: MethodChannel? = null
  private var eventChannel: EventChannel? = null
  private var events: EventChannel.EventSink? = null
  private val main = Handler(Looper.getMainLooper())
  private val tiles = mutableMapOf<Int, Tile>()
  private var nextId = 1
  private var focusRequest: AudioFocusRequest? = null
  private var pausedForFocus = false

  override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    context = binding.applicationContext
    textures = binding.textureRegistry
    methodChannel = MethodChannel(binding.binaryMessenger, METHOD_CHANNEL).also { it.setMethodCallHandler(this) }
    eventChannel = EventChannel(binding.binaryMessenger, EVENT_CHANNEL).also { it.setStreamHandler(this) }
  }

  override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    disposeAll()
    methodChannel?.setMethodCallHandler(null)
    eventChannel?.setStreamHandler(null)
    methodChannel = null
    eventChannel = null
    textures = null
    context = null
  }

  override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
    events = sink
  }

  override fun onCancel(arguments: Any?) {
    events = null
  }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    try {
      when (call.method) {
        "create" -> create(call, result)
        "open" -> {
          val tile = tileOf(call) ?: return result.success(false)
          val url = call.argument<String>("url") ?: return result.error("ARG", "url missing", null)
          @Suppress("UNCHECKED_CAST")
          val headers = (call.argument<Map<String, String>>("headers") ?: emptyMap())
          open(tile, url, headers)
          result.success(true)
        }
        "stop" -> {
          tileOf(call)?.player?.let {
            it.stop()
            it.clearMediaItems()
          }
          result.success(null)
        }
        "setVolume" -> {
          val tile = tileOf(call) ?: return result.success(null)
          val volume = (call.argument<Double>("volume") ?: 0.0).toFloat().coerceIn(0f, 1f)
          tile.volume = volume
          tile.player.volume = volume
          if (volume > 0f) requestFocus()
          result.success(null)
        }
        "setMaxVideoSize" -> {
          val tile = tileOf(call) ?: return result.success(null)
          val w = call.argument<Int>("width") ?: Int.MAX_VALUE
          val h = call.argument<Int>("height") ?: Int.MAX_VALUE
          tile.trackSelector.setParameters(tile.trackSelector.buildUponParameters().setMaxVideoSize(w, h))
          result.success(null)
        }
        "dispose" -> {
          tileOf(call)?.let(::disposeTile)
          if (tiles.isEmpty()) abandonFocus()
          result.success(null)
        }
        "disposeAll" -> {
          disposeAll()
          result.success(null)
        }
        else -> result.notImplemented()
      }
    } catch (e: Exception) {
      Log.w(TAG, "${call.method} failed: ${e.javaClass.simpleName}")
      result.error("MULTIVIEW", e.message ?: e.javaClass.simpleName, null)
    }
  }

  private fun tileOf(call: MethodCall): Tile? = call.argument<Int>("id")?.let { tiles[it] }

  private fun create(call: MethodCall, result: MethodChannel.Result) {
    val ctx = context ?: return result.error("NO_CONTEXT", "not attached", null)
    val registry = textures ?: return result.error("NO_CONTEXT", "not attached", null)
    if (tiles.size >= MAX_TILES) return result.error("LIMIT", "at most $MAX_TILES tiles", null)
    val maxWidth = call.argument<Int>("maxWidth") ?: 1920
    val maxHeight = call.argument<Int>("maxHeight") ?: 1080

    val producer = registry.createSurfaceProducer()
    val trackSelector = DefaultTrackSelector(ctx).apply {
      setParameters(buildUponParameters().setMaxVideoSize(maxWidth, maxHeight))
    }
    val renderers = PlezyRenderersFactory(ctx).apply {
      setEnableDecoderFallback(true)
      setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_ON)
      // Decoded sound only: volume 0 does not mute a receiver's passthrough stream, and an
      // output takes one such stream at a time.
      shouldBlockDirectAudioOutput = { true }
    }
    val player = ExoPlayer.Builder(ctx)
      .setRenderersFactory(renderers)
      .setTrackSelector(trackSelector)
      .setAudioAttributes(
        AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(),
        false
      )
      .build()
    player.volume = 0f
    val id = nextId++
    val tile = Tile(id, player, producer, trackSelector)
    tiles[id] = tile

    player.setVideoSurface(producer.surface)
    producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
      override fun onSurfaceAvailable() {
        tiles[id]?.let { it.player.setVideoSurface(it.producer.surface) }
      }

      override fun onSurfaceCleanup() {
        tiles[id]?.player?.clearVideoSurface()
      }
    })
    player.addListener(object : Player.Listener {
      override fun onPlaybackStateChanged(state: Int) {
        when (state) {
          Player.STATE_BUFFERING -> emit(id, "buffering")
          Player.STATE_READY -> emit(id, "playing")
          Player.STATE_ENDED -> emit(id, "ended")
          Player.STATE_IDLE -> Unit
        }
      }

      override fun onVideoSizeChanged(videoSize: VideoSize) {
        if (videoSize.width <= 0 || videoSize.height <= 0) return
        val t = tiles[id] ?: return
        t.width = videoSize.width
        t.height = videoSize.height
        t.producer.setSize(videoSize.width, videoSize.height)
        val displayWidth = (videoSize.width * videoSize.pixelWidthHeightRatio).toInt().coerceAtLeast(1)
        emit(id, "size", mapOf("width" to displayWidth, "height" to videoSize.height))
      }

      override fun onPlayerError(error: PlaybackException) {
        val t = tiles[id] ?: return
        if (error.errorCode == PlaybackException.ERROR_CODE_BEHIND_LIVE_WINDOW) {
          t.player.seekToDefaultPosition()
          t.player.prepare()
          return
        }
        // The code name only: an IPTV error message can quote the stream address.
        Log.w(TAG, "tile $id error ${error.errorCodeName}")
        emit(id, "error", mapOf("code" to error.errorCodeName))
      }
    })
    result.success(mapOf("id" to id, "textureId" to producer.id()))
  }

  private fun open(tile: Tile, url: String, headers: Map<String, String>) {
    val ctx = context ?: return
    val http = DefaultHttpDataSource.Factory()
      .setConnectTimeoutMs(15_000)
      .setReadTimeoutMs(15_000)
      .setAllowCrossProtocolRedirects(true)
      // Headers, never setUserAgent: a factory user agent would replace the source's own.
      .setDefaultRequestProperties(headers.toMutableMap().apply { putIfAbsent("User-Agent", "Plezilo") })
    val extractors = DefaultExtractorsFactory().setTsExtractorFlags(
      DefaultTsPayloadReaderFactory.FLAG_ALLOW_NON_IDR_KEYFRAMES or DefaultTsPayloadReaderFactory.FLAG_DETECT_ACCESS_UNITS
    )
    val sources = DefaultMediaSourceFactory(ctx, extractors).setDataSourceFactory(http)
    val builder = MediaItem.Builder().setUri(url)
    val path = url.substringBefore('?').lowercase()
    if (path.endsWith(".m3u8") || path.contains("/hls/")) builder.setMimeType(MimeTypes.APPLICATION_M3U8)
    tile.player.setMediaSource(sources.createMediaSource(builder.build()))
    tile.player.prepare()
    tile.player.playWhenReady = !pausedForFocus
    tile.player.volume = tile.volume
  }

  private fun emit(id: Int, state: String, extra: Map<String, Any> = emptyMap()) {
    main.post { events?.success(mapOf("id" to id, "state" to state) + extra) }
  }

  private fun disposeTile(tile: Tile) {
    tiles.remove(tile.id)
    try {
      tile.player.clearVideoSurface()
      tile.player.release()
    } catch (e: Exception) {
      Log.w(TAG, "release failed: ${e.javaClass.simpleName}")
    }
    tile.producer.setCallback(null)
    tile.producer.release()
  }

  private fun disposeAll() {
    tiles.values.toList().forEach(::disposeTile)
    abandonFocus()
  }

  private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
    when (change) {
      AudioManager.AUDIOFOCUS_LOSS, AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
        pausedForFocus = true
        tiles.values.forEach { it.player.playWhenReady = false }
        // A lasting loss never comes back by itself: the next box picked or channel tuned asks again.
        if (change == AudioManager.AUDIOFOCUS_LOSS) dropFocus()
      }
      AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> tiles.values.forEach { it.player.volume = it.volume * 0.2f }
      AudioManager.AUDIOFOCUS_GAIN -> {
        if (pausedForFocus) {
          pausedForFocus = false
          tiles.values.forEach { it.player.playWhenReady = true }
        }
        tiles.values.forEach { it.player.volume = it.volume }
      }
    }
  }

  private fun requestFocus() {
    if (focusRequest != null || legacyFocus) return
    val audio = context?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
      val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
        .setAudioAttributes(
          PlatformAudioAttributes.Builder()
            .setUsage(PlatformAudioAttributes.USAGE_MEDIA)
            .setContentType(PlatformAudioAttributes.CONTENT_TYPE_MOVIE)
            .build()
        )
        .setOnAudioFocusChangeListener(focusListener, main)
        .build()
      if (audio.requestAudioFocus(request) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return
      focusRequest = request
    } else {
      @Suppress("DEPRECATION")
      val answer = audio.requestAudioFocus(focusListener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN)
      if (answer != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return
      legacyFocus = true
    }
    if (pausedForFocus) {
      pausedForFocus = false
      tiles.values.forEach { it.player.playWhenReady = true }
    }
  }

  private var legacyFocus = false

  private fun abandonFocus() {
    dropFocus()
    pausedForFocus = false
  }

  private fun dropFocus() {
    val audio = context?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return
    focusRequest?.let { if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) audio.abandonAudioFocusRequest(it) }
    if (legacyFocus) {
      @Suppress("DEPRECATION")
      audio.abandonAudioFocus(focusListener)
    }
    focusRequest = null
    legacyFocus = false
  }
}
