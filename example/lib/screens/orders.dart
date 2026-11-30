import 'package:flutter/material.dart';

import '../config.dart';
import '../model.dart';
import '../network.dart';
import '../telemetry/telemetry.dart';

class OrdersScreen extends StatefulWidget {
  const OrdersScreen({super.key});

  @override
  State<OrdersScreen> createState() => _OrdersScreenState();
}

class _OrdersScreenState extends State<OrdersScreen> {
  @override
  void initState() {
    super.initState();
    _load();
  }

  // The demo loads orders from its API; a request to the CI collector
  // host gives a resource event with trace headers.
  Future<void> _load() async {
    try {
      await appGet('$apiUrl/orders?driver=driver-ava');
    } catch (_) {
      // The list shows the orders that the app has.
    }
    telemetry.ready();
  }

  @override
  Widget build(BuildContext context) {
    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: orders.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, i) {
        final order = orders[i];
        return Semantics(
          label: 'Order ${order.id}, ${order.customer}',
          button: true,
          excludeSemantics: true,
          child: Material(
            color: const Color(0xfff2f4f7),
            borderRadius: BorderRadius.circular(12),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () =>
                  telemetry.action('Order opened', {'order': order.id}),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            order.id,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          Text(
                            order.customer,
                            style: const TextStyle(color: Color(0xff444444)),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      order.status.label,
                      style: const TextStyle(color: Color(0xff1f6feb)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
