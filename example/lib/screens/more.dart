import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../app.dart';
import '../fixture_native.dart';
import '../model.dart';
import '../scenario.dart';
import '../soak.dart';
import '../telemetry/telemetry.dart';

/// The profile, the sign-in form and the buttons that make the events of
/// the CI scenarios by hand.
class MoreScreen extends StatefulWidget {
  const MoreScreen({super.key});

  @override
  State<MoreScreen> createState() => _MoreScreenState();
}

class _MoreScreenState extends State<MoreScreen> {
  bool _replay = true;
  String? _session;
  final TextEditingController _email = TextEditingController(
    text: 'ava.chen@fieldwork.test',
  );
  final TextEditingController _password = TextEditingController(
    text: demoPassword,
  );

  @override
  void initState() {
    super.initState();
    telemetry.sessionId().then((id) {
      if (mounted) setState(() => _session = id);
    });
    SchedulerBinding.instance.addPostFrameCallback((_) => telemetry.ready());
  }

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  Widget _button(String label, VoidCallback onPressed) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: OutlinedButton(onPressed: onPressed, child: Text(label)),
  );

  @override
  Widget build(BuildContext context) {
    const row = TextStyle(fontSize: 15, color: Color(0xff333333));
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text('Telemetry: ${telemetryName()}', style: row),
        const SizedBox(height: 12),
        Text('Session: ${_session ?? '...'}', style: row),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Session replay'),
          value: _replay,
          onChanged: (v) {
            setState(() => _replay = v);
            telemetry.replay(v);
          },
        ),
        const Divider(),
        // A form with a password: replay masks both inputs, and the
        // password never shows (scripts/ci/check-collector.mjs).
        TextField(
          controller: _email,
          keyboardType: TextInputType.emailAddress,
          decoration: const InputDecoration(labelText: 'Email'),
        ),
        TextField(
          controller: _password,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Password'),
        ),
        _button('Sign in', () => telemetry.action('Signed in')),
        const Divider(height: 32),
        // The events of the CI scenarios, by hand.
        _button('Dart error', () {
          // An error in a tap handler: the framework catches it and
          // reports it to FlutterError.onError, where both SDKs listen.
          throw const FixtureError(dartErrorMessage);
        }),
        _button('Native crash', crashNatively),
        _button('Long task', () {
          telemetry.action('Long task button');
          blockUiIsolate(forcedBlockMs);
        }),
        _button('Soak walk', () => runSoak('soak-manual', 1, 12, goTo)),
      ],
    );
  }
}
