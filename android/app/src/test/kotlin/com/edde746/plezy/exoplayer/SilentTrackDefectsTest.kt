package com.edde746.plezy.exoplayer

import androidx.media3.common.C
import androidx.media3.common.DataReader
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.TrackGroup
import androidx.media3.common.Tracks
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.extractor.DefaultExtractorInput
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.extractor.DiscardingTrackOutput
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorOutput
import androidx.media3.extractor.PositionHolder
import androidx.media3.extractor.SeekMap
import androidx.media3.extractor.TrackOutput
import androidx.media3.extractor.text.DefaultSubtitleParserFactory
import androidx.media3.extractor.ts.TsExtractor
import com.edde746.plezy.libass.media.AssHandler
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Files media3 reads without an error but plays wrongly.
 *
 * Fixtures, all made with ffmpeg: `hevc_plain.ts` is one second of HEVC and AAC;
 * `dovi_private.ts` is the same file with the video's PMT entry rewritten to
 * private data (stream type 6) registered as `DOVI`; `alac_laced.mkv` holds 48 kHz
 * ALAC with four packets of 4096 samples in each block.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SilentTrackDefectsTest {

  private class CapturedTrack(val type: Int) : TrackOutput {
    private val sink = DiscardingTrackOutput()
    var format: Format? = null
    val times = mutableListOf<Long>()

    override fun format(format: Format) {
      this.format = format
    }

    override fun sampleData(input: DataReader, length: Int, allowEndOfInput: Boolean, sampleDataPart: Int): Int = sink.sampleData(input, length, allowEndOfInput, sampleDataPart)

    override fun sampleData(data: ParsableByteArray, length: Int, sampleDataPart: Int) = sink.sampleData(data, length, sampleDataPart)

    override fun sampleMetadata(timeUs: Long, flags: Int, size: Int, offset: Int, cryptoData: TrackOutput.CryptoData?) {
      times.add(timeUs)
    }
  }

  private fun extract(extractor: Extractor, resource: String): List<CapturedTrack> {
    val data = checkNotNull(javaClass.getResourceAsStream(resource)).use { it.readBytes() }
    val tracks = mutableMapOf<Int, CapturedTrack>()
    extractor.init(object : ExtractorOutput {
      override fun track(id: Int, type: Int): TrackOutput = tracks.getOrPut(id) { CapturedTrack(type) }
      override fun endTracks() {}
      override fun seekMap(seekMap: SeekMap) {}
    })
    var position = 0
    val reader = DataReader { buffer, offset, length ->
      if (position >= data.size) {
        C.RESULT_END_OF_INPUT
      } else {
        minOf(length, data.size - position).also {
          data.copyInto(buffer, offset, position, position + it)
          position += it
        }
      }
    }
    var input = DefaultExtractorInput(reader, 0, data.size.toLong())
    val seek = PositionHolder()
    while (true) {
      when (extractor.read(input, seek)) {
        Extractor.RESULT_END_OF_INPUT -> return tracks.values.toList()
        Extractor.RESULT_SEEK -> {
          position = seek.position.toInt()
          input = DefaultExtractorInput(reader, seek.position, data.size.toLong())
        }
      }
    }
  }

  private fun tracksOf(resource: String): Tracks {
    val extractor = DefaultExtractorsFactory().createExtractors().first { it.underlyingImplementation is TsExtractor }
    return Tracks(
      extract(extractor, resource).mapNotNull { it.format }.map { format ->
        Tracks.Group(TrackGroup(format), false, intArrayOf(C.FORMAT_HANDLED), booleanArrayOf(true))
      }
    )
  }

  @Test
  fun privateDolbyVisionInATransportStreamIsNoticed() {
    val dolbyVision = tracksOf("/dovi_private.ts")
    assertTrue(dolbyVision.groups.none { it.type == C.TRACK_TYPE_VIDEO })
    assertTrue(transportStreamLacksVideo(dolbyVision, isLive = false))
    assertFalse("a radio channel has no picture", transportStreamLacksVideo(dolbyVision, isLive = true))
    assertFalse(transportStreamLacksVideo(tracksOf("/hevc_plain.ts"), isLive = false))
    assertFalse(transportStreamLacksVideo(Tracks.EMPTY, isLive = false))
    val mp4Sound = Format.Builder().setSampleMimeType(MimeTypes.AUDIO_AAC).setContainerMimeType(MimeTypes.VIDEO_MP4).build()
    val group = Tracks.Group(TrackGroup(mp4Sound), false, intArrayOf(C.FORMAT_HANDLED), booleanArrayOf(true))
    assertFalse(transportStreamLacksVideo(Tracks(listOf(group)), isLive = false))
  }

  @Test
  fun everyAlacPacketOfABlockHasItsOwnTime() {
    val track = extract(ZlibMatroskaExtractor(DefaultSubtitleParserFactory(), AssHandler()), "/alac_laced.mkv").single()
    assertEquals(MimeTypes.AUDIO_ALAC, track.format?.sampleMimeType)
    assertTrue(track.times.size >= 8)
    track.times.forEachIndexed { index, timeUs ->
      // Block times are whole milliseconds.
      assertEquals(index * 4096 * 1_000_000L / 48_000, timeUs, 1_000)
    }
  }

  private fun assertEquals(expected: Long, actual: Long, tolerance: Long) = assertTrue("expected $expected, was $actual", kotlin.math.abs(expected - actual) <= tolerance)

  @Test
  fun alacTimesStartOverAfterASeekAndOtherCodecsAreUntouched() {
    val captured = CapturedTrack(C.TRACK_TYPE_AUDIO)
    val output = AlacLaceTrackOutput(captured)
    val config = java.nio.ByteBuffer.allocate(24).putInt(4096).putInt(20, 48_000).array()
    val alac = Format.Builder().setSampleMimeType(MimeTypes.AUDIO_ALAC).setSampleRate(48_000).setInitializationData(listOf(config)).build()
    fun emit(timeUs: Long) = output.sampleMetadata(timeUs, 0, 1, 0, null)
    output.format(alac)
    emit(5_000)
    emit(5_000)
    output.reset()
    emit(5_000)
    assertEquals(listOf(5_000L, 90_333L, 5_000L), captured.times)

    captured.times.clear()
    output.format(alac.buildUpon().setSampleMimeType(MimeTypes.AUDIO_AAC).build())
    emit(7)
    emit(7)
    assertEquals(listOf(7L, 7L), captured.times)
    assertEquals(0, alacPacketFrames(alac.buildUpon().setSampleRate(44_100).build()))
  }
}
