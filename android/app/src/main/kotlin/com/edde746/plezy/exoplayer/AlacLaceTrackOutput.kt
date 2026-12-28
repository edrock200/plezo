package com.edde746.plezy.exoplayer

import androidx.media3.common.C
import androidx.media3.common.DataReader
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.extractor.ExtractorOutput
import androidx.media3.extractor.SeekMap
import androidx.media3.extractor.TrackOutput

/**
 * Gives every ALAC packet of a Matroska block its own time.
 *
 * A block can hold several packets (lacing) but carries one timestamp. Without a
 * default duration in the track header media3 stamps them all with it, so the
 * audio clock steps back at every packet and the picture stutters after it. The
 * packets' length is in the codec's own configuration.
 */
internal class AlacLaceTrackOutput(private val delegate: TrackOutput) : TrackOutput {
  private var packetFrames = 0
  private var sampleRate = 0
  private var blockTimeUs = C.TIME_UNSET
  private var packetInBlock = 0

  fun reset() {
    blockTimeUs = C.TIME_UNSET
    packetInBlock = 0
  }

  override fun format(format: Format) {
    reset()
    sampleRate = format.sampleRate
    packetFrames = alacPacketFrames(format)
    delegate.format(format)
  }

  override fun sampleMetadata(timeUs: Long, flags: Int, size: Int, offset: Int, cryptoData: TrackOutput.CryptoData?) {
    packetInBlock = if (timeUs == blockTimeUs) packetInBlock + 1 else 0
    blockTimeUs = timeUs
    val shiftUs = if (packetFrames == 0 || timeUs == C.TIME_UNSET) 0L else packetInBlock * packetFrames * 1_000_000L / sampleRate
    delegate.sampleMetadata(timeUs + shiftUs, flags, size, offset, cryptoData)
  }

  override fun durationUs(durationUs: Long) = delegate.durationUs(durationUs)

  override fun sampleData(input: DataReader, length: Int, allowEndOfInput: Boolean, sampleDataPart: Int): Int = delegate.sampleData(input, length, allowEndOfInput, sampleDataPart)

  override fun sampleData(data: ParsableByteArray, length: Int, sampleDataPart: Int) = delegate.sampleData(data, length, sampleDataPart)
}

/** Samples per ALAC packet, or 0 when [format] is not ALAC or its configuration cannot be trusted. */
internal fun alacPacketFrames(format: Format): Int {
  if (format.sampleMimeType != MimeTypes.AUDIO_ALAC || format.sampleRate <= 0) return 0
  val config = format.initializationData.firstOrNull() ?: return 0
  // The 24-byte configuration ends the data, after an optional 'alac' box header.
  val start = config.size - ALAC_CONFIG_BYTES
  if (start != 0 && start != ALAC_BOX_HEADER_BYTES) return 0
  val data = ParsableByteArray(config).apply { position = start }
  val frames = data.readInt()
  data.position = start + ALAC_CONFIG_BYTES - 4
  return if (frames in 1..MAX_ALAC_PACKET_FRAMES && data.readInt() == format.sampleRate) frames else 0
}

private const val ALAC_CONFIG_BYTES = 24
private const val ALAC_BOX_HEADER_BYTES = 12
private const val MAX_ALAC_PACKET_FRAMES = 65_536

/** Wraps the audio tracks of a Matroska file with [AlacLaceTrackOutput]. */
internal class AlacLaceExtractorOutputWrapper(private val delegate: ExtractorOutput) : ExtractorOutput {
  private val outputs = mutableListOf<AlacLaceTrackOutput>()

  fun resetTracks() = outputs.forEach { it.reset() }

  override fun track(id: Int, type: Int): TrackOutput {
    val original = delegate.track(id, type)
    if (type != C.TRACK_TYPE_AUDIO) return original
    return AlacLaceTrackOutput(original).also { outputs.add(it) }
  }

  override fun endTracks() = delegate.endTracks()
  override fun seekMap(seekMap: SeekMap) = delegate.seekMap(seekMap)
}
