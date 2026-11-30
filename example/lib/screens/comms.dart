import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:oodle_rum_flutter/oodle_rum_flutter.dart';

import '../model.dart';
import '../telemetry/telemetry.dart';

class CommsScreen extends StatefulWidget {
  const CommsScreen({super.key});

  @override
  State<CommsScreen> createState() => _CommsScreenState();
}

class _CommsScreenState extends State<CommsScreen> {
  final TextEditingController _note = TextEditingController(text: driverNote);

  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addPostFrameCallback((_) => telemetry.ready());
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        for (final m in messages)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xffeef6ff),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  m.from,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(m.text),
              ],
            ),
          ),
        // Inputs are masked in replay; this subtree is hidden as a whole.
        OodlePrivacy(
          level: PrivacyLevel.hidden,
          child: TextField(
            controller: _note,
            decoration: const InputDecoration(
              labelText: 'Driver note',
              border: OutlineInputBorder(),
            ),
          ),
        ),
      ],
    );
  }
}
