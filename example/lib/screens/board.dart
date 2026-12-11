import 'package:flutter/material.dart';

import '../store.dart';

// The part of each screen that makes the app large, as a real app is:
// animations that always run, figures from the whole store, pictures, and
// cards with a deep tree. The SDKs read these widgets (taps, replay).

const int _photos = 8;
const int _pictures = 24;
const int _cards = 30;
const int _depth = 15;

class Board extends StatelessWidget {
  const Board({super.key});

  @override
  Widget build(BuildContext context) {
    return const Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Animations(),
        Expanded(
          child: SingleChildScrollView(
            primary: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [_Figures(), _Cards()],
            ),
          ),
        ),
      ],
    );
  }
}

class _Animations extends StatefulWidget {
  const _Animations();

  @override
  State<_Animations> createState() => _AnimationsState();
}

class _AnimationsState extends State<_Animations>
    with TickerProviderStateMixin {
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat();
  late final AnimationController _fill = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2400),
  )..repeat();

  @override
  void dispose() {
    _spin.dispose();
    _fill.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          // A transform that only the raster thread changes.
          RotationTransition(
            turns: _spin,
            child: const ColoredBox(
              color: Color(0xff1f6feb),
              child: SizedBox.square(dimension: 18),
            ),
          ),
          const SizedBox(width: 12),
          // A layout that the UI thread changes on each frame.
          Expanded(
            child: AnimatedBuilder(
              animation: _fill,
              builder: (context, _) => FractionallySizedBox(
                alignment: Alignment.centerLeft,
                widthFactor: _fill.value,
                child: const ColoredBox(
                  color: Color(0xff1f6feb),
                  child: SizedBox(height: 6),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Figures extends StatelessWidget {
  const _Figures();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: ListenableBuilder(
        listenable: jobStore,
        builder: (context, _) {
          final (:totals, :largest) = summarize(jobStore.jobs);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Open ${totals[JobStatus.open]} · '
                'Active ${totals[JobStatus.active]} · '
                'Done ${totals[JobStatus.done]}',
              ),
              for (final j in largest) Text('${j.id} ${j.customer} ${j.value}'),
            ],
          );
        },
      ),
    );
  }
}

class _Cards extends StatelessWidget {
  const _Cards();

  Widget _nested(int depth, Widget child) => depth == 0
      ? child
      : ColoredBox(
          color: depth.isOdd ? const Color(0xfff2f4f7) : Colors.white,
          child: Padding(
            padding: const EdgeInsets.all(0.5),
            child: _nested(depth - 1, child),
          ),
        );

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width / 4;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          children: [
            for (var i = 0; i < _pictures; i++)
              Image.asset(
                'assets/photo-${i % _photos + 1}.png',
                width: width,
                height: 72,
                fit: BoxFit.cover,
              ),
          ],
        ),
        for (var i = 0; i < _cards; i++)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: InkWell(
              onTap: () {},
              child: _nested(_depth, Text('Product line $i')),
            ),
          ),
      ],
    );
  }
}
