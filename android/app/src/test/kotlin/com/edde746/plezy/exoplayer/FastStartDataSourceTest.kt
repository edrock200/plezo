package com.edde746.plezy.exoplayer

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.TransferListener
import java.io.IOException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.random.Random
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class FastStartDataSourceTest {
  private fun tuning(parkMs: Long, startBytes: Long = Long.MAX_VALUE) = FastStartDataSource.Tuning(
    tailBytes = 1_000,
    minFileBytes = 10_000,
    splitFrom = 4_000,
    largestIndex = 30_000,
    pieceBytes = 2_000,
    rewindBytes = 3_000,
    startBytes = startBytes,
    parkMs = parkMs,
    stallMs = 500
  )

  /** A server holding [data]; every request is noted as "from-" / "from-to" / "last N". */
  private class Server(var data: ByteArray) {
    val requests = CopyOnWriteArrayList<String>()
    private val stillOpen = CopyOnWriteArrayList<String>()
    var knowsSuffixes = true
    var acceptsRanges = true
    var failFrom: Long? = null
    var breakHeadAt = Int.MAX_VALUE
    var hold: CountDownLatch? = null

    fun source(): DataSource = object : DataSource {
      private var at = 0
      private var end = 0
      private var isOpen = false
      private var name = ""
      private var fromStart = false
      private var headers = emptyMap<String, List<String>>()

      override fun open(dataSpec: DataSpec): Long {
        val suffix = dataSpec.httpRequestHeaders["Range"]?.removePrefix("bytes=-")?.toInt()
        val from = if (suffix != null) (if (knowsSuffixes) data.size - suffix else 0) else dataSpec.position.toInt()
        end = if (dataSpec.length == C.LENGTH_UNSET.toLong()) data.size else from + dataSpec.length.toInt()
        name = when {
          suffix != null -> "last $suffix"
          end == data.size -> "$from-"
          else -> "$from-$end"
        }
        requests += name
        if (from > 0) hold?.await(5, TimeUnit.SECONDS)
        if (from > 0 && failFrom?.let { from >= it } == true) {
          failFrom = null
          throw IOException("503")
        }
        headers = buildMap {
          if (acceptsRanges) put("accept-ranges", listOf("bytes"))
          if (from > 0) put("Content-Range", listOf("bytes $from-${end - 1}/${data.size}"))
        }
        at = from
        fromStart = from == 0
        isOpen = true
        stillOpen += name
        return (end - from).toLong()
      }

      override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        check(isOpen)
        if (fromStart && at >= breakHeadAt) {
          breakHeadAt = Int.MAX_VALUE
          throw IOException("reset")
        }
        if (at == end) return C.RESULT_END_OF_INPUT
        val count = minOf(length, 700, end - at)
        data.copyInto(buffer, offset, at, at + count)
        at += count
        return count
      }

      override fun close() {
        if (isOpen) stillOpen -= name
        isOpen = false
      }

      override fun getUri(): Uri? = Uri.parse("https://media.example.com/film")
      override fun getResponseHeaders() = headers
      override fun addTransferListener(transferListener: TransferListener) = Unit
    }

    fun awaitOpen(count: Int) {
      val deadline = System.currentTimeMillis() + 3_000
      while (stillOpen.size != count) {
        if (System.currentTimeMillis() > deadline) throw AssertionError("expected $count open: $stillOpen, asked: $requests")
        Thread.sleep(5)
      }
    }
  }

  private fun bytes(size: Int) = Random(7).nextBytes(size).also { it[4] = 'x'.code.toByte() }

  private fun box(type: String, size: Int) = ByteArray(size).also {
    for (i in 0..3) it[i] = (size shr (24 - 8 * i)).toByte()
    type.toByteArray().copyInto(it, 4)
  }

  private fun subject(server: Server, direct: Boolean = true, parkMs: Long = 1_000) = FastStartDataSource({ server.source() }, tuning(parkMs)) { direct }

  private fun spec(position: Long, host: String = "media.example.com") = DataSpec.Builder().setUri("https://$host/film").setPosition(position).build()

  private fun DataSource.take(count: Int, step: Int = 333): ByteArray {
    val out = ByteArray(count)
    var at = 0
    while (at < count) {
      val read = read(out, at, minOf(step, count - at))
      if (read == C.RESULT_END_OF_INPUT) return out.copyOf(at)
      at += read
    }
    return out
  }

  private fun Server.slice(from: Int, count: Int) = data.copyOfRange(from, minOf(data.size, from + count))

  @Test
  fun anIndexAtTheEndCostsNoRequestOfItsOwnAndTheFirstOneCarriesOn() {
    val server = Server(bytes(50_000))
    val subject = subject(server)
    assertEquals(50_000L, subject.open(spec(0)))
    assertArrayEquals(server.slice(0, 5_000), subject.take(5_000))
    subject.close()
    assertEquals(600L, subject.open(spec(49_400)))
    assertArrayEquals(server.slice(49_400, 600), subject.take(9_999))
    subject.close()
    assertEquals(45_500L, subject.open(spec(4_500)))
    assertArrayEquals(server.slice(4_500, 45_500), subject.take(99_999))
    subject.close()
    assertEquals(setOf("0-", "last 1000"), server.requests.toSet())
    assertEquals(2, server.requests.size)
    server.awaitOpen(0)
  }

  @Test
  fun whatIsMissingOfALargerIndexArrivesInPieces() {
    val server = Server(bytes(50_000))
    val subject = subject(server)
    subject.open(spec(0))
    subject.take(1_000)
    subject.close()
    assertEquals(10_000L, subject.open(spec(40_000)))
    assertArrayEquals(server.slice(40_000, 10_000), subject.take(99_999))
    assertEquals(setOf("0-", "last 1000", "40000-43000", "43000-46000", "46000-49000"), server.requests.toSet())
    subject.close()
    server.awaitOpen(1)
    subject.open(spec(1_000))
    assertArrayEquals(server.slice(1_000, 2_000), subject.take(2_000))
    subject.close()
    server.awaitOpen(0)
  }

  @Test
  fun aLargeFrontIndexIsSplitAndTheMediaAfterItIsWaiting() {
    val server = Server(box("ftyp", 32) + box("free", 8) + box("moov", 20_000) + bytes(40_000))
    val subject = subject(server)
    subject.open(spec(0))
    assertArrayEquals(server.data, subject.take(99_999))
    assertEquals(C.RESULT_END_OF_INPUT, subject.read(ByteArray(1), 0, 1))
    // The end of the file is not needed; its request may be given up before it is sent.
    assertEquals(5, server.requests.count { !it.startsWith("last") })
    assertTrue(server.requests.contains("20040-"))
    subject.close()
    server.awaitOpen(0)
  }

  @Test
  fun aFailedPieceIsAskedForAgainInOneRequest() {
    for (failFrom in listOf(5_000L, 10_000L, 20_040L)) {
      val server = Server(box("ftyp", 40) + box("moov", 20_000) + bytes(40_000)).apply { this.failFrom = failFrom }
      val subject = subject(server)
      subject.open(spec(0))
      assertArrayEquals(server.data, subject.take(99_999))
      subject.close()
      server.awaitOpen(0)
    }
  }

  @Test
  fun aServerThatDoesNotKnowSuffixesOrRangesStillPlays() {
    val moov = box("ftyp", 40) + box("moov", 20_000) + bytes(40_000)
    val server = Server(moov).apply {
      knowsSuffixes = false
      acceptsRanges = false
    }
    val subject = subject(server)
    subject.open(spec(0))
    assertArrayEquals(moov, subject.take(99_999))
    subject.close()
    assertEquals(listOf("0-"), server.requests.filter { !it.startsWith("last") })

    server.data = bytes(50_000)
    val matroska = subject(server)
    matroska.open(spec(0))
    matroska.take(1_000)
    matroska.close()
    matroska.open(spec(49_500))
    assertArrayEquals(server.slice(49_500, 500), matroska.take(999))
    matroska.close()
    matroska.open(spec(900))
    assertArrayEquals(server.slice(900, 100), matroska.take(100))
    matroska.close()
    server.awaitOpen(0)
  }

  @Test
  fun aFileThatChangedItsLengthIsNotMixed() {
    val server = Server(bytes(50_000)).apply { hold = CountDownLatch(1) }
    val subject = subject(server)
    subject.open(spec(0))
    subject.take(100)
    subject.close()
    server.data = server.data + bytes(500)
    server.hold!!.countDown()
    subject.open(spec(49_500))
    assertArrayEquals(server.slice(49_500, 500), subject.take(500))
    subject.close()
  }

  @Test
  fun aBrokenFirstRequestIsNotCarriedOn() {
    val server = Server(bytes(50_000)).apply { breakHeadAt = 1_400 }
    val subject = subject(server)
    subject.open(spec(0))
    assertThrows(IOException::class.java) { subject.take(5_000) }
    subject.close()
    subject.open(spec(1_400))
    assertArrayEquals(server.slice(1_400, 5_000), subject.take(5_000))
    assertTrue(server.requests.contains("1400-"))
    subject.close()
    server.awaitOpen(0)
  }

  @Test
  fun aResumeGoesStraightThere() {
    val server = Server(bytes(90_000))
    val subject = subject(server)
    subject.open(spec(0))
    subject.take(500)
    subject.close()
    subject.open(spec(89_500))
    subject.take(500)
    subject.close()
    assertEquals(65_000L, subject.open(spec(25_000)))
    assertArrayEquals(server.slice(25_000, 3_000), subject.take(3_000))
    server.awaitOpen(1)
    subject.close()
    server.awaitOpen(0)
  }

  @Test
  fun aFirstRequestNobodyComesBackForIsClosed() {
    val server = Server(bytes(50_000))
    val subject = subject(server)
    subject.open(spec(0))
    subject.take(500)
    subject.close()
    server.awaitOpen(0)
    // Coming back later still works, with a request of its own.
    subject.open(spec(400))
    assertArrayEquals(server.slice(400, 700), subject.take(700))
    subject.close()
  }

  @Test
  fun aCancelledLoadLeavesNothingOpen() {
    val server = Server(bytes(50_000))
    val subject = subject(server)
    subject.open(spec(0))
    subject.take(500)
    Thread.currentThread().interrupt()
    subject.close()
    assertTrue(Thread.interrupted())
    server.awaitOpen(0)
  }

  @Test
  fun conversionsNearbyServersAndShortFilesGetNoExtraRequest() {
    val server = Server(bytes(50_000))
    subject(server, direct = false).run {
      open(spec(0))
      take(500)
      close()
    }
    subject(server).run {
      open(spec(0, host = "192.168.1.20"))
      take(500)
      close()
    }
    assertEquals(listOf("0-", "0-"), server.requests.toList())
    server.data = bytes(5_000)
    subject(server).run {
      assertEquals(5_000L, open(spec(0)))
      assertArrayEquals(server.data, take(9_999))
      close()
    }
    server.awaitOpen(0)
  }

  @Test
  fun aFilmThatPlaysOnFromTheStartIsNoLongerStarting() {
    val server = Server(bytes(50_000))
    val subject = FastStartDataSource({ server.source() }, tuning(1_000, startBytes = 20_000)) { true }
    subject.open(spec(0))
    assertArrayEquals(server.slice(0, 40_000), subject.take(40_000))
    subject.close()
    server.awaitOpen(0)
    subject.open(spec(39_000))
    assertArrayEquals(server.slice(39_000, 5_000), subject.take(5_000))
    subject.close()
    assertTrue(server.requests.toString(), "39000-" in server.requests)
  }

  @Test
  fun anyOrderOfReadsGivesTheFilesOwnBytes() {
    val random = Random(11)
    repeat(300) {
      val size = random.nextInt(12_000, 70_000)
      val server = Server(if (it % 2 == 0) bytes(size) else box("ftyp", 40) + box("moov", random.nextInt(3_000, 25_000)) + bytes(size))
      if (it % 5 == 0) server.failFrom = random.nextLong(1, size.toLong())
      val subject = subject(server, parkMs = 20)
      var from = 0
      repeat(5) {
        try {
          subject.open(spec(from.toLong()))
          val count = random.nextInt(1, 9_000)
          assertArrayEquals(server.slice(from, count), subject.take(count, step = random.nextInt(1, 5_000)))
        } catch (_: IOException) {
          // The refused request; the next open must work.
        }
        subject.close()
        from = if (random.nextBoolean()) server.data.size - random.nextInt(1, 9_000) else random.nextInt(0, server.data.size)
      }
      server.awaitOpen(0)
    }
  }

  @Test
  fun knowsAddressesInTheHome() {
    for (host in listOf("192.168.1.5", "10.0.0.2", "172.20.0.1", "nas", "nas.local", "192-168-1-5.abc.plex.direct")) {
      assertTrue(host, FastStartDataSource.isNearby(host))
    }
    for (host in listOf("media.example.com", "172.40.0.1", "8.8.8.8", "8-8-8-8.abc.plex.direct", null)) {
      assertFalse("$host", FastStartDataSource.isNearby(host))
    }
  }
}
