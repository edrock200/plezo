package com.edde746.plezy.exoplayer

import android.net.Uri
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import java.io.IOException
import java.io.InterruptedIOException
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

/**
 * Shortens the wait before a remote original file starts, without changing a byte the extractor sees.
 *
 * media3 opens such a file in three steps, each with a request of its own: the start, the index
 * (a Matroska file's Cues and many an MP4's `moov` are at the end), and the start again. Here
 *
 * - the last [Tuning.tailBytes] are requested together with the start, so the index is there when
 *   it is asked for, and what is missing of a larger one arrives over several requests at once;
 * - the first request stays open meanwhile, and the extractor carries on from it on its way back;
 * - an MP4 index at the front of [Tuning.splitFrom] or more is fetched in parallel pieces.
 *
 * Anything unexpected (no length, a server without ranges, a failed piece) ends in the plain
 * request media3 would have made. Only sources [isDirectFile] accepts take part: for a server
 * conversion a second request can start a second conversion, and an IPTV provider may allow one
 * connection only. After the start, one source passes everything straight through.
 */
@OptIn(UnstableApi::class)
internal class FastStartDataSource(
  private val sources: DataSource.Factory,
  private val tuning: Tuning = Tuning(),
  private val isDirectFile: (Uri) -> Boolean
) : DataSource {

  class Tuning(
    val tailBytes: Int = 128 * 1024,
    val minFileBytes: Long = 4L * 1024 * 1024,
    val splitFrom: Int = 1024 * 1024,
    val largestIndex: Int = 32 * 1024 * 1024,
    val pieceBytes: Int = 512 * 1024,
    val rewindBytes: Int = 512 * 1024,
    val startBytes: Long = 64L * 1024 * 1024,
    val parkMs: Long = 10_000,
    val stallMs: Long = 8_000
  )

  class Factory(private val sources: DataSource.Factory, private val isDirectFile: (Uri) -> Boolean) : DataSource.Factory {
    override fun createDataSource(): DataSource = FastStartDataSource(sources, isDirectFile = isDirectFile)
  }

  private enum class Phase { IDLE, STARTING, DONE }

  /** Where reads come from. */
  private enum class Mode { NONE, HEAD, PIECES, PLAIN }

  private val listeners = mutableListOf<TransferListener>()

  /** Guards the hand-over between the loading thread and the parking timeout. */
  private val lock = Any()
  private var phase = Phase.IDLE
  private var mode = Mode.NONE
  private var isOpen = false
  private var parkings = 0

  private var spec: DataSpec? = null
  private var total = 0L
  private var uri: Uri? = null
  private var headers: Map<String, List<String>> = emptyMap()

  // The first request, from byte 0 on.
  private var head: DataSource? = null
  private var headPosition = 0L
  private var headEnd = Long.MAX_VALUE
  private var layoutKnown = false
  private var kept = ByteArray(0)
  private var keptFrom = 0L
  private var rewoundTo = -1L

  private var tail: Piece? = null
  private var pieces: List<Piece> = emptyList()
  private var after: Opening? = null
  private var position = 0L

  private var plain: DataSource? = null

  override fun addTransferListener(transferListener: TransferListener) {
    listeners += transferListener
    head?.addTransferListener(transferListener)
    plain?.addTransferListener(transferListener)
  }

  override fun getUri(): Uri? = if (mode == Mode.PLAIN) plain?.uri else uri

  override fun getResponseHeaders(): Map<String, List<String>> = if (mode == Mode.PLAIN) plain?.responseHeaders.orEmpty() else headers

  override fun open(dataSpec: DataSpec): Long {
    synchronized(lock) {
      isOpen = true
      parkings++
    }
    if (phase == Phase.IDLE) {
      if (isStart(dataSpec)) return openHead(dataSpec)
      phase = Phase.DONE
    }
    if (phase == Phase.STARTING && dataSpec.uri == spec?.uri && dataSpec.length == C.LENGTH_UNSET.toLong()) {
      if (head != null && dataSpec.position in keptFrom..headPosition) {
        // Back from the index: carry on with the first request.
        finishStart(keepHead = true)
        rewoundTo = dataSpec.position
        if (rewoundTo == headPosition) stopRewinding()
        mode = Mode.HEAD
        return total - dataSpec.position
      }
      val left = total - dataSpec.position
      if (dataSpec.position > headPosition && left in 1..tuning.largestIndex) {
        openIndex(dataSpec.position)
        return left
      }
    }
    finishStart()
    return openPlain(dataSpec)
  }

  override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
    if (length == 0) return 0
    return when (mode) {
      Mode.HEAD -> readHead(buffer, offset, length)
      Mode.PIECES -> readPieces(buffer, offset, length)
      Mode.PLAIN -> plain!!.read(buffer, offset, length)
      Mode.NONE -> throw IOException("read before open")
    }
  }

  override fun close() {
    try {
      // The loading thread is interrupted when the load is given up rather than moved.
      val moving = phase == Phase.STARTING && head != null && !Thread.currentThread().isInterrupted
      if (!moving) {
        finishStart()
      } else {
        pieces.forEach { if (it !== tail) it.cancel() }
        pieces = emptyList()
      }
      plain?.let {
        plain = null
        it.close()
      }
    } finally {
      mode = Mode.NONE
      synchronized(lock) {
        isOpen = false
        if (phase == Phase.STARTING) {
          val parking = ++parkings
          timeouts.schedule({ giveUpParked(parking) }, tuning.parkMs, TimeUnit.MILLISECONDS)
        }
      }
    }
  }

  private fun isStart(dataSpec: DataSpec) = dataSpec.position == 0L &&
    dataSpec.length == C.LENGTH_UNSET.toLong() &&
    (dataSpec.uri.scheme == "https" || dataSpec.uri.scheme == "http") &&
    isDirectFile(dataSpec.uri)

  private fun openHead(dataSpec: DataSpec): Long {
    phase = Phase.STARTING
    spec = dataSpec
    // Nearby servers answer too fast for a guess at the index to be worth a request.
    if (!isNearby(dataSpec.uri.host)) tail = Piece.tail(sources, dataSpec, tuning.tailBytes)
    val source = newSource()
    head = source
    val length = try {
      source.open(dataSpec)
    } catch (e: Throwable) {
      finishStart()
      throw e
    }
    uri = source.uri
    headers = source.responseHeaders
    mode = Mode.HEAD
    if (length < tuning.minFileBytes) {
      // Unknown (-1) or too short to gain anything: this request is all there is.
      finishStart(keepHead = true)
    } else {
      total = length
      // Twice what is kept, so making room moves the bytes once per rewindBytes, not on every read.
      kept = ByteArray(2 * tuning.rewindBytes)
    }
    return length
  }

  private fun readHead(buffer: ByteArray, offset: Int, length: Int): Int {
    if (rewoundTo >= 0) {
      val count = minOf(length.toLong(), headPosition - rewoundTo).toInt()
      kept.copyInto(buffer, offset, (rewoundTo - keptFrom).toInt(), (rewoundTo - keptFrom).toInt() + count)
      rewoundTo += count
      if (rewoundTo == headPosition) stopRewinding()
      return count
    }
    if (headPosition == headEnd) {
      // The rest of the index comes from the pieces.
      closeHead()
      mode = Mode.PIECES
      position = headPosition
      return readPieces(buffer, offset, length)
    }
    val source = head ?: throw IOException("the first request is closed")
    val count = try {
      source.read(buffer, offset, minOf(length.toLong(), headEnd - headPosition).toInt())
    } catch (e: IOException) {
      // A retry must ask again, not carry on with a broken request.
      finishStart()
      throw e
    }
    if (count > 0) {
      if (phase == Phase.STARTING) keep(buffer, offset, count)
      headPosition += count
      if (phase == Phase.STARTING && !layoutKnown) lookForFrontIndex()
      if (phase == Phase.STARTING && headPosition > tuning.startBytes) {
        // Playing from the start without a trip to the index: there is none, or it was at the front.
        finishStart(keepHead = true)
        kept = ByteArray(0)
      }
    }
    return count
  }

  private fun stopRewinding() {
    rewoundTo = -1
    kept = ByteArray(0)
  }

  /** Remembers the last bytes read: an extractor goes back a little behind where it left. */
  private fun keep(buffer: ByteArray, offset: Int, count: Int) {
    val size = tuning.rewindBytes
    val fresh = minOf(count, size)
    val have = (headPosition - keptFrom).toInt()
    if (fresh == count && have + count <= kept.size) {
      buffer.copyInto(kept, have, offset, offset + count)
      return
    }
    val stay = minOf(have, size - fresh)
    if (stay < have) kept.copyInto(kept, 0, have - stay, have)
    buffer.copyInto(kept, stay, offset + count - fresh, offset + count)
    keptFrom = headPosition + count - fresh - stay
  }

  /** Finds an MP4's `moov` ahead of its media, and splits what is left of a large one. */
  private fun lookForFrontIndex() {
    if (keptFrom != 0L) {
      layoutKnown = true
      return
    }
    val index = when (val found = findFrontIndex(kept, headPosition.toInt())) {
      FrontIndex.NeedsMore -> return
      FrontIndex.None -> null
      is FrontIndex.At -> found
    }
    layoutKnown = true
    if (index == null || index.end >= total) return
    val left = index.end - headPosition
    if (left < tuning.splitFrom || left > tuning.largestIndex) return
    if (!acceptsRanges(headers) && tail?.hasAnswered != true) return
    val share = left / PARALLEL
    val base = spec!!
    finishStart(keepHead = true)
    kept = ByteArray(0)
    headEnd = headPosition + share
    pieces = (1 until PARALLEL).map { i ->
      val from = headPosition + share * i
      val to = if (i == PARALLEL - 1) index.end else from + share
      Piece(sources, base, from, (to - from).toInt())
    }
    // Media usually follows: have the request for it waiting.
    after = Opening(::newSource, base.at(index.end))
    Log.i(TAG, "Index of ${index.end - index.start} bytes at the front: $PARALLEL requests")
  }

  private fun openIndex(from: Long) {
    val tail = tail?.takeIf { !it.failed }
    val tailFrom = tail?.let { total - tuning.tailBytes } ?: total
    val gap = (tailFrom - from).coerceAtLeast(0)
    val count = ((gap + tuning.pieceBytes - 1) / tuning.pieceBytes).coerceAtMost((PARALLEL - 1).toLong()).toInt()
    val missing = (0 until count).map { i ->
      val start = from + gap * i / count
      Piece(sources, spec!!, start, (from + gap * (i + 1) / count - start).toInt())
    }
    tail?.expect(tailFrom, total)
    pieces = missing + listOfNotNull(tail)
    position = from
    mode = Mode.PIECES
    Log.i(TAG, "Index in the last ${total - from} bytes: ${if (tail == null) "not requested ahead" else "requested ahead"}, $count more")
  }

  private fun readPieces(buffer: ByteArray, offset: Int, length: Int): Int {
    plain?.let { return it.read(buffer, offset, length) }
    if (position >= total) return C.RESULT_END_OF_INPUT
    val piece = pieces.firstOrNull { it.covers(position) }
    if (piece != null) {
      val count = piece.read(position, buffer, offset, length, tuning.stallMs)
      if (count > 0) {
        position += count
        if (piece !== tail && !piece.covers(position)) pieces = pieces - piece
        return count
      }
    }
    // Past the pieces, or one of them failed.
    val ready = if (piece == null) after?.take(tuning.stallMs) else null
    after?.takeIf { ready == null }?.cancel()
    after = null
    val source = ready ?: newSource().also {
      if (piece != null) Log.w(TAG, "A piece of the index failed; asking for the rest at once")
      plain = it
      it.open(spec!!.at(position))
    }
    plain = source
    return source.read(buffer, offset, length)
  }

  private fun openPlain(dataSpec: DataSpec): Long {
    val source = newSource()
    plain = source
    mode = Mode.PLAIN
    return source.open(dataSpec)
  }

  private fun newSource(): DataSource = sources.createDataSource().also { source -> listeners.forEach(source::addTransferListener) }

  /** Ends the special treatment and lets go of what it held. */
  private fun finishStart(keepHead: Boolean = false) {
    synchronized(lock) { phase = Phase.DONE }
    tail?.cancel()
    tail = null
    pieces.forEach(Piece::cancel)
    pieces = emptyList()
    after?.cancel()
    after = null
    if (!keepHead) {
      closeHead()
      kept = ByteArray(0)
    }
  }

  private fun closeHead() {
    val source = head ?: return
    head = null
    try {
      source.close()
    } catch (e: IOException) {
      Log.d(TAG, "Closing the first request: ${e.javaClass.simpleName}")
    }
  }

  /** Playback stopped or went elsewhere without coming back for the first request. */
  private fun giveUpParked(parking: Int) = synchronized(lock) {
    if (!isOpen && parking == parkings) finishStart()
  }

  /** One range, fetched on a thread of its own and readable while it arrives. */
  private class Piece(
    private val sources: DataSource.Factory,
    private val request: DataSpec,
    private var start: Long,
    private val size: Int,
    private val isTail: Boolean = false
  ) {
    companion object {
      fun tail(sources: DataSource.Factory, spec: DataSpec, size: Int) = Piece(
        sources,
        // The length of the file is not known yet, so the range counts from its end.
        spec.buildUpon().setHttpRequestHeaders(spec.httpRequestHeaders + ("Range" to "bytes=-$size")).build(),
        -1,
        size,
        isTail = true
      )
    }

    private val monitor = Object()
    private var bytes = ByteArray(0)
    private var filled = 0
    private var answer: Pair<Long, Long>? = null
    private var expected: Pair<Long, Long>? = null

    @Volatile private var cancelled = false

    @Volatile var failed = false
      private set

    val hasAnswered: Boolean get() = synchronized(monitor) { answer != null && !failed }

    private val thread = Thread(::fetch, "plezilo-fast-start").apply {
      isDaemon = true
      start()
    }

    /** The place in the file the tail must be; one the server cut elsewhere is not used. */
    fun expect(from: Long, total: Long) = synchronized(monitor) {
      start = from
      expected = from to total
      if (answer != null && answer != expected) failed = true
    }

    fun covers(position: Long) = position >= start && position < start + size

    /** At least one byte from [position] on, or 0 when the piece cannot deliver it. */
    fun read(position: Long, buffer: ByteArray, offset: Int, length: Int, stallMs: Long): Int = synchronized(monitor) {
      val at = (position - start).toInt()
      var seen = filled
      var deadline = System.nanoTime() + stallMs * 1_000_000
      while (filled <= at) {
        if (failed || cancelled) return 0
        val wait = (deadline - System.nanoTime()) / 1_000_000
        if (wait <= 0) return 0
        try {
          monitor.wait(wait)
        } catch (e: InterruptedException) {
          Thread.currentThread().interrupt()
          throw InterruptedIOException()
        }
        if (filled != seen) {
          seen = filled
          deadline = System.nanoTime() + stallMs * 1_000_000
        }
      }
      if (failed) return 0
      val count = minOf(length, filled - at)
      bytes.copyInto(buffer, offset, at, at + count)
      count
    }

    fun cancel() {
      cancelled = true
      thread.interrupt()
      synchronized(monitor) { monitor.notifyAll() }
    }

    private fun fetch() {
      if (cancelled) return
      val source = sources.createDataSource()
      try {
        if (isTail) {
          source.open(request)
          val range = contentRange(source.responseHeaders) ?: throw IOException("no suffix range")
          synchronized(monitor) {
            answer = range
            if (range.second - range.first != size.toLong() || (expected != null && expected != range)) {
              throw IOException("another range")
            }
          }
        } else {
          source.open(request.at(start, size.toLong()))
        }
        val target = ByteArray(size)
        synchronized(monitor) { bytes = target }
        var at = 0
        while (at < size && !cancelled) {
          val count = source.read(target, at, minOf(size - at, READ_BYTES))
          if (count < 0) throw IOException("short piece")
          at += count
          synchronized(monitor) {
            filled = at
            monitor.notifyAll()
          }
        }
      } catch (e: Throwable) {
        // OutOfMemoryError included: the plain request needs no such buffer.
        if (!cancelled) Log.d(TAG, "Piece not available: ${e.javaClass.simpleName}")
        failed = true
        synchronized(monitor) { monitor.notifyAll() }
      } finally {
        try {
          source.close()
        } catch (_: IOException) {
        }
      }
    }
  }

  /** A request opened ahead on another thread and then handed to the reader. */
  private class Opening(create: () -> DataSource, spec: DataSpec) {
    private val monitor = Object()
    private var opened: DataSource? = null
    private var ended = false
    private var cancelled = false

    private val thread = Thread({
      val source = create()
      val ok = try {
        val wanted = synchronized(monitor) { !cancelled }
        if (wanted) source.open(spec)
        wanted
      } catch (_: IOException) {
        false
      }
      val unwanted = synchronized(monitor) {
        ended = true
        if (ok && !cancelled) opened = source
        monitor.notifyAll()
        opened == null
      }
      if (unwanted) closeQuietly(source)
    }, "plezilo-fast-start").apply {
      isDaemon = true
      start()
    }

    fun take(waitMs: Long): DataSource? = synchronized(monitor) {
      val deadline = System.nanoTime() + waitMs * 1_000_000
      while (!ended) {
        val wait = (deadline - System.nanoTime()) / 1_000_000
        if (wait <= 0) return null
        try {
          monitor.wait(wait)
        } catch (e: InterruptedException) {
          Thread.currentThread().interrupt()
          throw InterruptedIOException()
        }
      }
      opened.also { opened = null }
    }

    fun cancel() {
      val source = synchronized(monitor) {
        cancelled = true
        opened.also { opened = null }
      }
      thread.interrupt()
      source?.let(::closeQuietly)
    }

    private fun closeQuietly(source: DataSource) = try {
      source.close()
    } catch (_: IOException) {
    }
  }

  internal sealed interface FrontIndex {
    data object NeedsMore : FrontIndex
    data object None : FrontIndex
    data class At(val start: Long, val end: Long) : FrontIndex
  }

  internal companion object {
    private const val TAG = "FastStart"
    private const val PARALLEL = 4
    private const val READ_BYTES = 64 * 1024
    private const val LONGEST_PREAMBLE = 64 * 1024

    private val timeouts: ScheduledExecutorService by lazy {
      Executors.newSingleThreadScheduledExecutor { Thread(it, "plezilo-fast-start-timeout").apply { isDaemon = true } }
    }

    private fun DataSpec.at(position: Long, length: Long = C.LENGTH_UNSET.toLong()) = buildUpon().setPosition(position).setLength(length).build()

    /** Walks an MP4's leading boxes in the first [size] bytes of the file. */
    fun findFrontIndex(bytes: ByteArray, size: Int): FrontIndex {
      fun int(at: Int) = (0..3).fold(0L) { value, i -> (value shl 8) or (bytes[at + i].toLong() and 0xFF) }
      var at = 0L
      while (at <= LONGEST_PREAMBLE) {
        if (at + 16 > size) return FrontIndex.NeedsMore
        val i = at.toInt()
        val type = String(bytes, i + 4, 4, Charsets.ISO_8859_1)
        if (i == 0 && type != "ftyp") return FrontIndex.None
        val length = int(i).let { if (it == 1L) (int(i + 8) shl 32) or int(i + 12) else it }
        if (length < 8 || type == "mdat" || type == "moof") return FrontIndex.None
        if (type == "moov") return FrontIndex.At(at, at + length)
        at += length
      }
      return FrontIndex.None
    }

    /** The range in the answer: its first byte and the length of the file; null unless it runs to the end. */
    fun contentRange(headers: Map<String, List<String>>): Pair<Long, Long>? {
      val match = Regex("""bytes (\d+)-(\d+)/(\d+)""").find(header(headers, "Content-Range") ?: return null) ?: return null
      val (first, last, total) = match.destructured.toList().map { it.toLongOrNull() ?: return null }
      return if (last == total - 1 && first <= last) first to total else null
    }

    private fun acceptsRanges(headers: Map<String, List<String>>) = header(headers, "Accept-Ranges")?.contains("bytes", ignoreCase = true) == true

    // HttpURLConnection files the status line under a null key.
    private fun header(headers: Map<String, List<String>>, name: String): String? = headers.entries.firstOrNull { entry ->
      val key: String? = entry.key
      key.equals(name, ignoreCase = true)
    }?.value?.firstOrNull()

    /** An address in the home, where a request takes a millisecond. */
    fun isNearby(host: String?): Boolean {
      if (host == null) return false
      if (host == "localhost" || host.endsWith(".local") || ('.' !in host && ':' !in host)) return true
      // Plex writes the server's address into the name: 192-168-1-5.<hash>.plex.direct.
      val address = if (host.endsWith(".plex.direct")) host.substringBefore('.').replace('-', '.') else host
      val parts = address.split('.').map { it.toIntOrNull() ?: return false }
      if (parts.size != 4) return false
      return parts[0] == 10 || parts[0] == 127 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && parts[1] in 16..31)
    }
  }
}
