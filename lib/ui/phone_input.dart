import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/phone_input.dart';
import '../core/providers.dart';
import 'theme.dart';
import 'widgets.dart';

/// Starts a phone-typing session for a set of fields; swapped in widget
/// tests, which can't open a socket on the fake clock.
Future<PhoneInput> Function({required List<PhoneFieldSpec> fields})
    startPhoneInput =
    ({required fields}) => PhoneInputSession.start(fields: fields);

/// A stand-in session for tests.
class FakePhoneInput implements PhoneInput {
  FakePhoneInput(this.url, this.values, this._onClose);
  @override
  final String url;
  @override
  final Future<Map<String, String>> values;
  final void Function() _onClose;
  @override
  Future<void> close() async => _onClose();
}

/// On a TV, a 📱 button for one text field's `suffixIcon`: type it on a phone
/// instead of with the remote. Null elsewhere (phones have keyboards). An
/// empty answer leaves the field unchanged.
Widget? phoneTypeButton(
  BuildContext context,
  TextEditingController controller, {
  required String label,
  bool obscure = false,
  bool multiline = false,
  ValueChanged<String>? onText,
}) {
  final tv = ProviderScope.containerOf(context, listen: false).read(tvProvider);
  if (!tv) return null;
  return IconButton(
    tooltip: 'Type on your phone',
    icon: const Icon(Icons.phone_android_rounded),
    onPressed: () async {
      final type = multiline
          ? PhoneFieldType.multiline
          : obscure
              ? PhoneFieldType.password
              : PhoneFieldType.text;
      final result = await _showPhoneForm(context, title: label, fields: [
        PhoneFieldSpec(
            key: 'v', label: label, type: type, initial: controller.text),
      ]);
      final text = result?['v'];
      // An empty answer (Send on a blank page) changes nothing.
      if (text == null || text.isEmpty) return;
      controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      onText?.call(text);
    },
  );
}

/// One field of a [phoneFormButton]: the controller its value is read from
/// and written back to, plus how it shows on the phone.
class PhoneFormField {
  PhoneFormField(this.controller,
      {required this.label, this.type = PhoneFieldType.text});
  final TextEditingController controller;
  final String label;
  final PhoneFieldType type;
}

/// On a TV, a button that types a whole form on the phone in one scan: one
/// page lists every field, pre-filled; one Send writes them all back —
/// empty values included, so a field can be cleared — then calls [onDone].
/// Null elsewhere (phones have keyboards).
Widget? phoneFormButton(
  BuildContext context, {
  required String label,
  required List<PhoneFormField> fields,
  VoidCallback? onDone,
}) {
  final tv = ProviderScope.containerOf(context, listen: false).read(tvProvider);
  if (!tv) return null;
  return OutlinedButton.icon(
    icon: const Icon(Icons.phone_android_rounded),
    label: const Text('Type on your phone'),
    onPressed: () async {
      final specs = [
        for (var i = 0; i < fields.length; i++)
          PhoneFieldSpec(
              key: '$i',
              label: fields[i].label,
              type: fields[i].type,
              initial: fields[i].controller.text),
      ];
      final result = await _showPhoneForm(context, title: label, fields: specs);
      if (result == null) return;
      for (var i = 0; i < fields.length; i++) {
        final text = result['$i'];
        if (text == null) continue; // not in the answer: leave it
        fields[i].controller.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
      }
      onDone?.call();
    },
  );
}

Future<Map<String, String>?> _showPhoneForm(
  BuildContext context, {
  required String title,
  required List<PhoneFieldSpec> fields,
}) =>
    showDialog<Map<String, String>>(
      context: context,
      builder: (_) => _PhoneFormDialog(title: title, fields: fields),
    );

class _PhoneFormDialog extends StatefulWidget {
  const _PhoneFormDialog({required this.title, required this.fields});
  final String title;
  final List<PhoneFieldSpec> fields;

  @override
  State<_PhoneFormDialog> createState() => _PhoneFormDialogState();
}

class _PhoneFormDialogState extends State<_PhoneFormDialog> {
  PhoneInput? _session;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      final s = await startPhoneInput(fields: widget.fields);
      if (!mounted) {
        unawaited(s.close());
        return;
      }
      setState(() => _session = s);
      final values = await s.values;
      if (mounted) Navigator.pop(context, values);
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  @override
  void dispose() {
    // Stop listening however the dialog closes.
    unawaited(_session?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    return FocusTrap(child: AlertDialog(
      icon: const Icon(Icons.phone_android_rounded),
      title: Text('Type "${widget.title}" on your phone'),
      content: SizedBox(
        width: 460,
        child: _error != null
            ? Text(
                friendlyError(_error!),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              )
            : session == null
            ? const Padding(padding: EdgeInsets.all(24), child: Loading())
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      // Dark modules on white: phone cameras need the
                      // contrast (and the quiet zone) to read it.
                      Container(
                        color: Colors.white,
                        padding: const EdgeInsets.all(8),
                        child: QrImageView(
                          data: session.url,
                          size: 150,
                          padding: EdgeInsets.zero,
                          backgroundColor: Colors.white,
                          semanticsLabel: session.url,
                        ),
                      ),
                      const SizedBox(width: 18),
                      const Expanded(
                        child: Text('Scan this with a phone on the same '
                            'Wi-Fi, or open this address in its browser:'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  // Plain text: a selectable one takes the remote's focus and keeps it.
                    Text(
                    session.url,
                    style: const TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.5,
                    ),
                  ),
                  const SizedBox(height: 14),
                  const Row(
                    children: [
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Waiting for your phone. The TV only listens '
                          'while this is open.',
                          style: TextStyle(color: Palette.muted),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ],
    ));
  }
}
