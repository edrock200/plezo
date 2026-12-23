package com.edde746.plezy.exoplayer

import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec

/**
 * Serves an extractor's tiny reads from memory.
 *
 * media3's Matroska extractor reads its seek index a field at a time, one to
 * eight bytes per read, and each read otherwise runs through the whole source
 * chain and its transfer listeners. A film with dozens of picture-subtitle
 * tracks carries an index of several MB, which keeps a slow TV box busy for
 * many seconds before playback starts (Silo Android #1373).
 *
 * Reads at least as large as the buffer bypass it, so sample data is not copied
 * twice, and a refill takes only what the source has ready.
 */
@OptIn(UnstableApi::class)
internal class ReadAheadDataSource(
  private val source: DataSource,
  bufferSize: Int = BUFFER_SIZE
) : DataSource by source {
  private val chunk = ByteArray(bufferSize)
  private var next = 0
  private var end = 0

  override fun open(dataSpec: DataSpec): Long {
    discard()
    return source.open(dataSpec)
  }

  override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
    if (length == 0) return 0
    if (next == end) {
      if (length >= chunk.size) return source.read(buffer, offset, length)
      val filled = source.read(chunk, 0, chunk.size)
      if (filled <= 0) return filled
      next = 0
      end = filled
    }
    val served = minOf(length, end - next)
    chunk.copyInto(buffer, offset, next, next + served)
    next += served
    return served
  }

  // Interface delegation skips Java default methods; media3 picks extractors by these.
  override fun getResponseHeaders(): Map<String, List<String>> = source.responseHeaders

  override fun close() {
    discard()
    source.close()
  }

  private fun discard() {
    next = 0
    end = 0
  }

  class Factory(private val sources: DataSource.Factory) : DataSource.Factory {
    override fun createDataSource(): DataSource = ReadAheadDataSource(sources.createDataSource())
  }

  private companion object {
    const val BUFFER_SIZE = 32 * 1024
  }
}
