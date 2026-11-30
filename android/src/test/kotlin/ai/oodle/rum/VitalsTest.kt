package ai.oodle.rum

import kotlin.test.Test
import kotlin.test.assertEquals

internal class VitalsTest {
  @Test
  fun cpuTicksAreUtimePlusStime() {
    // The command name can hold spaces and parentheses.
    val stat = "1234 (my (odd) app) S 1 2 3 4 5 6 7 8 9 10 250 50 0 0 20 0 1 0"
    assertEquals(300L, Vitals.parseCpuTicks(stat))
  }

  @Test
  fun cpuMsPerSecond() {
    // 50 ticks at 100 Hz is 500 ms of CPU in 2000 ms: 250 ms per second.
    assertEquals(250.0, Vitals.cpuMsPerSec(50, 100, 2000))
  }
}
