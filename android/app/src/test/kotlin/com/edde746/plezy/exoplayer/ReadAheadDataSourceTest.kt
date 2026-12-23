package com.edde746.plezy.exoplayer

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class ReadAheadDataSourceTest {
  private val data = ByteArray(1_000) { (it % 251).toByte() }

  /** Hands out at most [perRead] bytes at a time, as a network source does. */
  private inner class Source(private val perRead: Int) : DataSource {
    var reads = 0
    private var at = 0

    override fun open(dataSpec: DataSpec): Long {
      at = dataSpec.position.toInt()
      return (data.size - at).toLong()
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
      reads++
      if (at == data.size) return C.RESULT_END_OF_INPUT
      val count = minOf(length, perRead, data.size - at)
      data.copyInto(buffer, offset, at, at + count)
      at += count
      return count
    }

    override fun addTransferListener(transferListener: TransferListener) = Unit
    override fun getUri(): Uri? = null
    override fun getResponseHeaders(): Map<String, List<String>> = mapOf("Content-Type" to listOf("video/x-matroska"))
    override fun close() = Unit
  }

  private fun spec(position: Long) = DataSpec.Builder().setUri("https://media.example.com/a.mkv").setPosition(position).build()

  private fun DataSource.readAll(step: Int): ByteArray {
    val out = java.io.ByteArrayOutputStream()
    val buffer = ByteArray(step + 1)
    while (true) {
      val count = read(buffer, 1, step)
      if (count == C.RESULT_END_OF_INPUT) return out.toByteArray()
      out.write(buffer, 1, count)
    }
  }

  @Test
  fun smallReadsReturnTheSameBytesWithFewSourceReads() {
    val source = Source(perRead = 70)
    val subject = ReadAheadDataSource(source, bufferSize = 100)
    assertEquals(1_000L, subject.open(spec(0)))
    assertArrayEquals(data, subject.readAll(step = 3))
    // 15 refills and the end of the input, not one per small read.
    assertEquals(16, source.reads)
  }

  @Test
  fun largeReadsBypassTheBufferOnceItIsEmpty() {
    val source = Source(perRead = 1_000)
    val subject = ReadAheadDataSource(source, bufferSize = 100)
    subject.open(spec(0))
    val target = ByteArray(500)
    assertEquals(1, subject.read(target, 0, 1))
    assertEquals(99, subject.read(target, 1, 400))
    assertEquals(400, subject.read(target, 100, 400))
    assertEquals(2, source.reads)
    assertArrayEquals(data.copyOf(500), target)
  }

  @Test
  fun reopeningAtAnotherPositionDropsWhatWasBuffered() {
    val subject = ReadAheadDataSource(Source(perRead = 1_000), bufferSize = 100)
    subject.open(spec(0))
    subject.read(ByteArray(1), 0, 1)
    subject.close()
    assertEquals(500L, subject.open(spec(500)))
    assertArrayEquals(data.copyOfRange(500, 1_000), subject.readAll(step = 7))
    assertEquals(listOf("video/x-matroska"), subject.responseHeaders["Content-Type"])
  }
}
