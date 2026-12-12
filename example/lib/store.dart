import 'dart:async';

import 'package:flutter/foundation.dart';

// The state of a large app: thousands of records that change while the app
// runs, with figures that the screens derive from all of them.

enum JobStatus { open, active, done }

class Job {
  const Job(this.id, this.customer, this.status, this.value);
  final String id;
  final String customer;
  final JobStatus status;
  final int value;
}

const int _jobCount = 5000;
const int _changedPerTick = 50;
const Duration _tickEvery = Duration(seconds: 1);

/// The records. It changes them only while a screen listens.
class JobStore extends ChangeNotifier {
  List<Job> _jobs = List.generate(
    _jobCount,
    (i) => Job(
      'JOB-${10000 + i}',
      'Customer ${i % 400}',
      JobStatus.values[i % 3],
      (i * 7919) % 1000,
    ),
  );
  int _ticks = 0;
  Timer? _timer;

  List<Job> get jobs => _jobs;

  void _tick() {
    _ticks += 1;
    final next = List<Job>.of(_jobs);
    for (var i = 0; i < _changedPerTick; i++) {
      final at = (_ticks * 131 + i * 97) % next.length;
      final job = next[at];
      next[at] = Job(
        job.id,
        job.customer,
        JobStatus.values[(job.status.index + 1) % 3],
        (job.value + 13) % 1000,
      );
    }
    _jobs = next;
    notifyListeners();
  }

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    _timer ??= Timer.periodic(_tickEvery, (_) => _tick());
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      _timer?.cancel();
      _timer = null;
    }
  }
}

final JobStore jobStore = JobStore();

/// The figures of the board: totals by status and the largest open jobs.
({Map<JobStatus, int> totals, List<Job> largest}) summarize(List<Job> all) {
  final totals = {for (final s in JobStatus.values) s: 0};
  for (final job in all) {
    totals[job.status] = totals[job.status]! + job.value;
  }
  final largest = all.where((j) => j.status == JobStatus.open).toList()
    ..sort((a, b) => b.value - a.value);
  return (totals: totals, largest: largest.take(5).toList());
}
