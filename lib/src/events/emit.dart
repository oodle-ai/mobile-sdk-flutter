// STUB(B1)
typedef EventData = Map<String, Object?>;

class ViewOwner {
  const ViewOwner({
    required this.sessionId,
    required this.sampled,
    required this.closing,
  });
  final String sessionId;
  final bool sampled;
  final bool closing;
}

bool canRecord() => false;
void emit(EventData data, {bool activity = true}) {}
void emitViewUpdate(EventData data, ViewOwner owner) {}
void emitRaw(EventData event) {}
void setViewCounter(void Function(EventData data)? fn) {}
void setErrorObserver(void Function(EventData data)? fn) {}
String attributesJson(Map<String, Object?>? attrs) => '';
