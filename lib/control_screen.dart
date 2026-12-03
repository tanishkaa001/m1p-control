import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'tag_controller.dart';
import 'tag_link.dart';

const _ledRed = Color(0xFFE53935);
const _buzzerOrange = Color(0xFFF57C00);
const _okGreen = Color(0xFF2E7D32);
const _waitAmber = Color(0xFFF9A825);

class ControlScreen extends StatefulWidget {
  const ControlScreen({super.key, required this.tag, required this.prefs});
  final TagInfo tag;
  final SharedPreferences prefs;

  @override
  State<ControlScreen> createState() => _ControlScreenState();
}

class _ControlScreenState extends State<ControlScreen> {
  late final TagController c;
  late final StreamSubscription<String> _msgSub;
  Timer? _ticker;
  bool _dialogOpen = false;
  bool _showLog = false;

  @override
  void initState() {
    super.initState();
    c = TagController(widget.tag, widget.prefs);
    c.addListener(_onChange);
    _msgSub = c.messages.listen((m) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(m)));
    });
    // Redraw the countdowns while something is blinking/ringing.
    _ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (mounted && c.runs.isNotEmpty) setState(() {});
    });
    c.connect();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _msgSub.cancel();
    c.removeListener(_onChange);
    c.dispose(); // also disconnects
    super.dispose();
  }

  void _onChange() {
    if (!mounted) return;
    setState(() {});
    if (c.state == LinkState.needPassword && !_dialogOpen) _askPassword();
  }

  Future<void> _askPassword() async {
    _dialogOpen = true;
    final pw = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _PasswordDialog(wrong: c.wrongPassword),
    );
    _dialogOpen = false;
    if (!mounted) return;
    if (pw == null) {
      Navigator.of(context).pop(); // cancelled: back to the scan list
    } else {
      c.connect(typedPassword: pw);
    }
  }

  @override
  Widget build(BuildContext context) {
    final canSend = c.state == LinkState.ready || c.state == LinkState.offline; // offline: reconnects, then sends
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.tag.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            Text(widget.tag.address, style: Theme.of(context).textTheme.labelMedium),
          ],
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _StatusCard(c: c),
          const SizedBox(height: 14),
          SizedBox(
            height: 64,
            child: FilledButton(
              onPressed: canSend ? c.findTag : null,
              style: FilledButton.styleFrom(
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
              ),
              child: const Text(
                'Find my tag  ·  light + sound',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
              ),
            ),
          ),
          const SizedBox(height: 14),
          _AlertCard(
            title: 'LED light',
            accent: _ledRed,
            verb: 'Blink',
            run: c.runs[Alert.led],
            seconds: c.ledSeconds,
            interval: c.ledInterval,
            onSeconds: (v) => c.setLed(seconds: v),
            onInterval: (v) => c.setLed(interval: v),
            onRemind: canSend ? () => c.remind(Alert.led) : null,
          ),
          const SizedBox(height: 14),
          _AlertCard(
            title: 'Buzzer',
            accent: _buzzerOrange,
            verb: 'Ring',
            run: c.runs[Alert.buzzer],
            seconds: c.buzzerSeconds,
            interval: c.buzzerInterval,
            onSeconds: (v) => c.setBuzzer(seconds: v),
            onInterval: (v) => c.setBuzzer(interval: v),
            onRemind: canSend ? () => c.remind(Alert.buzzer) : null,
            extra: [
              Text('Tone', style: Theme.of(context).textTheme.labelLarge),
              const SizedBox(height: 6),
              _ChipRow<int>(
                options: const {4000: '4000 Hz', 4500: '4500 Hz'},
                selected: c.buzzerHz,
                onSelect: c.state == LinkState.ready ? c.setBuzzerHz : null,
              ),
              const SizedBox(height: 10),
            ],
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: () => setState(() => _showLog = !_showLog),
            child: Text(_showLog ? 'Hide Bluetooth log' : 'Show Bluetooth log'),
          ),
          if (_showLog)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(12),
              ),
              child: SelectableText(
                c.logs.isEmpty ? '(empty)' : c.logs.reversed.take(80).join('\n'),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
              ),
            ),
        ],
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.c});
  final TagController c;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (Color color, String text) = switch (c.state) {
      LinkState.ready => (_okGreen, 'Connected · ready'),
      LinkState.busy => (_waitAmber, c.busyText),
      LinkState.needPassword => (_waitAmber, 'Password needed'),
      LinkState.offline => (theme.colorScheme.outline, 'Not connected'),
    };
    final details = [
      if (c.tag.batteryMv != null) 'Battery ${c.tag.batteryMv} mV',
      if (c.tag.tagId != null) 'ID ${c.tag.tagId}',
    ].join('  ·  ');
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(text, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                  if (details.isNotEmpty) Text(details, style: theme.textTheme.bodySmall),
                ],
              ),
            ),
            if (c.state == LinkState.busy)
              const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
            if (c.state == LinkState.offline)
              TextButton(onPressed: c.connect, child: const Text('Connect')),
          ],
        ),
      ),
    );
  }
}

class _AlertCard extends StatelessWidget {
  const _AlertCard({
    required this.title,
    required this.accent,
    required this.verb,
    required this.run,
    required this.seconds,
    required this.interval,
    required this.onSeconds,
    required this.onInterval,
    required this.onRemind,
    this.extra = const [],
  });

  final String title;
  final Color accent;
  final String verb;
  final AlertRun? run;
  final int seconds;
  final int interval;
  final ValueChanged<int> onSeconds;
  final ValueChanged<int> onInterval;
  final VoidCallback? onRemind;
  final List<Widget> extra;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final r = run;
    return Card(
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 14,
                  height: 14,
                  decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
                ),
                const SizedBox(width: 10),
                Text(title, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
                const Spacer(),
                if (r != null)
                  Text(
                    '${verb}ing · ${r.secondsLeft}s',
                    style: TextStyle(color: accent, fontWeight: FontWeight.w600),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Text('How long', style: theme.textTheme.labelLarge),
            const SizedBox(height: 6),
            _ChipRow<int>(
              options: const {5: '5 s', 10: '10 s', 30: '30 s', 60: '1 min'},
              selected: seconds,
              onSelect: onSeconds,
            ),
            const SizedBox(height: 8),
            _NumberField(
              value: seconds,
              min: 1,
              max: 600,
              label: 'Seconds',
              hint: '1–600 s',
              onValid: onSeconds,
            ),
            const SizedBox(height: 12),
            Text('Speed', style: theme.textTheme.labelLarge),
            const SizedBox(height: 6),
            _ChipRow<int>(
              options: const {2: 'Fast', 5: 'Normal', 10: 'Slow'},
              selected: interval,
              onSelect: onInterval,
            ),
            const SizedBox(height: 8),
            _NumberField(
              value: interval,
              min: 1,
              max: 100,
              label: 'Interval (× 100 ms)',
              hint: '1–100 · every ${interval * 100} ms',
              onValid: onInterval,
            ),
            const SizedBox(height: 12),
            ...extra,
            if (r != null) ...[
              LinearProgressIndicator(value: r.progress, color: accent),
              const SizedBox(height: 12),
            ],
            SizedBox(
              height: 54,
              child: FilledButton(
                onPressed: onRemind,
                style: FilledButton.styleFrom(
                  backgroundColor: accent,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                child: Text(
                  r != null ? '$verb again' : '$verb now',
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChipRow<T> extends StatelessWidget {
  const _ChipRow({required this.options, required this.selected, required this.onSelect});
  final Map<T, String> options;
  final T? selected;
  final ValueChanged<T>? onSelect;

  @override
  Widget build(BuildContext context) {
    final select = onSelect;
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [
        for (final e in options.entries)
          ChoiceChip(
            label: Text(e.value),
            selected: e.key == selected,
            onSelected: select == null ? null : (_) => select(e.key),
          ),
      ],
    );
  }
}

/// Number box that only reports values inside [min]..[max].
class _NumberField extends StatefulWidget {
  const _NumberField({
    required this.value,
    required this.min,
    required this.max,
    required this.label,
    required this.hint,
    required this.onValid,
  });

  final int value;
  final int min;
  final int max;
  final String label;
  final String hint;
  final ValueChanged<int> onValid;

  @override
  State<_NumberField> createState() => _NumberFieldState();
}

class _NumberFieldState extends State<_NumberField> {
  late final TextEditingController _text = TextEditingController(text: '${widget.value}');

  @override
  void didUpdateWidget(covariant _NumberField old) {
    super.didUpdateWidget(old);
    // A preset chip was tapped: show the new value.
    if (widget.value != old.value && int.tryParse(_text.text) != widget.value) {
      _text.text = '${widget.value}';
    }
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final n = int.tryParse(_text.text);
    final bad = n == null || n < widget.min || n > widget.max;
    return TextField(
      controller: _text,
      keyboardType: TextInputType.number,
      inputFormatters: [
        FilteringTextInputFormatter.digitsOnly,
        LengthLimitingTextInputFormatter(3),
      ],
      decoration: InputDecoration(
        labelText: widget.label,
        helperText: bad ? null : widget.hint,
        errorText: bad ? 'Enter ${widget.min}–${widget.max}' : null,
        border: const OutlineInputBorder(),
        isDense: true,
      ),
      onChanged: (t) {
        setState(() {});
        final v = int.tryParse(t);
        if (v != null && v >= widget.min && v <= widget.max) widget.onValid(v);
      },
    );
  }
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.wrong});
  final bool wrong;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _pw = TextEditingController();
  bool _visible = false;

  @override
  void dispose() {
    _pw.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Tag password'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.wrong)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                'That password was wrong. Try again.',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          const Text('This tag is password-protected. The app remembers it after the first successful login.'),
          const SizedBox(height: 12),
          TextField(
            controller: _pw,
            obscureText: !_visible,
            maxLength: 16,
            autofocus: true,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'Password',
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: Icon(_visible ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => _visible = !_visible),
              ),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(
          onPressed: _pw.text.isEmpty ? null : () => Navigator.of(context).pop(_pw.text),
          child: const Text('Unlock'),
        ),
      ],
    );
  }
}