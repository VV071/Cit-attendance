import 'package:flutter/material.dart';

import 'app_theme.dart';

class Glass extends StatelessWidget {
  final Widget child;
  final EdgeInsets padding;
  const Glass({super.key, required this.child, this.padding = const EdgeInsets.all(AppTheme.spacingLg)});
  @override
  Widget build(BuildContext context) =>
      Container(decoration: AppTheme.glassDecoration(), padding: padding, child: child);
}

class PageShell extends StatelessWidget {
  final String title;
  final Widget child;
  final List<Widget>? actions;
  const PageShell({super.key, required this.title, required this.child, this.actions});
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(title), actions: actions),
        body: Container(
          decoration: const BoxDecoration(gradient: AppTheme.backgroundGradient),
          child: SafeArea(child: child),
        ),
      );
}

class BusyButton extends StatelessWidget {
  final String label;
  final bool busy;
  final VoidCallback? onPressed;
  const BusyButton({super.key, required this.label, required this.onPressed, this.busy = false});
  @override
  Widget build(BuildContext context) => SizedBox(
        width: double.infinity,
        child: ElevatedButton(
          onPressed: busy ? null : onPressed,
          child: busy
              ? const SizedBox(height: 20, width: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(label),
        ),
      );
}

/// Numeric keypad used for amounts, short IDs and PINs on the terminal.
class Keypad extends StatelessWidget {
  final ValueChanged<String> onKey;
  final bool decimal;
  const Keypad({super.key, required this.onKey, this.decimal = false});

  @override
  Widget build(BuildContext context) {
    final keys = ['1', '2', '3', '4', '5', '6', '7', '8', '9', decimal ? '.' : '', '0', '⌫'];
    return GridView.count(
      crossAxisCount: 3,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      childAspectRatio: 1.9,
      mainAxisSpacing: 8,
      crossAxisSpacing: 8,
      children: [
        for (final k in keys)
          k.isEmpty
              ? const SizedBox()
              : Material(
                  color: Colors.white.withOpacity(0.06),
                  borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                  child: InkWell(
                    key: ValueKey('key_$k'),
                    borderRadius: BorderRadius.circular(AppTheme.radiusMd),
                    onTap: () => onKey(k),
                    child: Center(child: Text(k, style: AppTheme.headlineLarge)),
                  ),
                ),
      ],
    );
  }
}

/// Applies one keypad press to a text value.
String applyKey(String value, String key, {int maxLength = 9, bool decimal = false}) {
  if (key == '⌫') return value.isEmpty ? value : value.substring(0, value.length - 1);
  if (key == '.') {
    if (!decimal || value.contains('.')) return value;
    return value.isEmpty ? '0.' : '$value.';
  }
  if (value.length >= maxLength) return value;
  final dot = value.indexOf('.');
  if (dot >= 0 && value.length - dot > 2) return value;
  return value == '0' ? key : value + key;
}

void toast(BuildContext context, String msg) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
