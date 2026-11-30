import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../model.dart';
import '../telemetry/telemetry.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, required this.onOpenOrders});

  final VoidCallback onOpenOrders;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addPostFrameCallback((_) => telemetry.ready());
  }

  @override
  Widget build(BuildContext context) {
    final next = orders.firstWhere((o) => o.status != OrderStatus.done);
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Good morning, ${demoUser.name.split(' ').first}',
            style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 12),
          Text(
            'Next stop: ${next.customer} (${next.window})',
            style: const TextStyle(fontSize: 15, color: Color(0xff555555)),
          ),
          const SizedBox(height: 12),
          // Large on purpose: CI taps the middle of the screen.
          Expanded(
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 280),
              child: FilledButton(
                style: FilledButton.styleFrom(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
                onPressed: () =>
                    telemetry.action('Shift started', {'stops': orders.length}),
                child: const Text(
                  'Start shift',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ),
          Semantics(
            label: 'Open orders',
            button: true,
            excludeSemantics: true,
            onTap: widget.onOpenOrders,
            child: TextButton(
              onPressed: widget.onOpenOrders,
              child: const Text(
                'View all orders',
                style: TextStyle(fontSize: 16),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
