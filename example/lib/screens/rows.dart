import 'package:flutter/material.dart';

/// Makes a screen heavy for the cost runs (ROWS, scripts/compare/soak.sh).
/// The list is not lazy, so each row is in the widget and render trees
/// that the SDKs read: its tap handler, and its place in a replay
/// snapshot.
class Rows extends StatelessWidget {
  const Rows({super.key, required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      primary: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < count; i++)
            InkWell(
              onTap: () {},
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Row(
                  children: [
                    const DecoratedBox(
                      decoration: BoxDecoration(
                        color: Color(0xffcccccc),
                        shape: BoxShape.circle,
                      ),
                      child: SizedBox.square(dimension: 16),
                    ),
                    const SizedBox(width: 8),
                    Text('Item ${i + 1}'),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
