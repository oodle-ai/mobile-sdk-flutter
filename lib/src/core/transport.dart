// STUB(B1)
const String ingestPath = '/v1/rum/ingest';
const String tracesPath = '/v1/rum/traces';
const String eventsBatchKey = 'events';
const String replayBatchKey = 'replay';
const String telemetryBatchKey = 'sdk_telemetry';
const String spansBatchKey = 'spans';
const String sdkName = 'flutter';
const String batchIdHeader = 'X-Oodle-Batch-Id';

void enqueue(String key, Map<String, Object?> item, [int? bytesHint]) {}
void flush() {}
void persistOutbox({bool sync = false}) {}
void setReplayDropHandler(void Function()? fn) {}
bool isServerRateLimited(String category) => false;
