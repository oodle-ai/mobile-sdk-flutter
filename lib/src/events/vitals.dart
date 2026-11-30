// STUB(B2)
void startVitals() {}
void stopVitals() {}

/// Frame, memory and CPU stats since the last call, as view fields
/// (`refresh_rate_avg`, `refresh_rate_min`, `slow_frame_count`,
/// `frozen_frame_count`, `memory_avg_bytes`, `memory_max_bytes`,
/// `cpu_ms_per_sec`). Synchronous: native samples are polled ahead.
Map<String, Object?> takeVitals() => {};
