import 'package:intl/intl.dart';

final _inr = NumberFormat.currency(locale: 'en_IN', symbol: '₹', decimalDigits: 2);

/// All money is integer paise end to end; doubles only for display.
String rupees(int paise) => _inr.format(paise / 100);

/// "12", "12.5", "12.50" -> paise. Null for anything else (incl. >2 decimals).
int? parseRupees(String input) {
  final m = RegExp(r'^\s*(\d{1,7})(?:\.(\d{1,2}))?\s*$').firstMatch(input);
  if (m == null) return null;
  final frac = (m.group(2) ?? '').padRight(2, '0');
  final paise = int.parse(m.group(1)!) * 100 + int.parse(frac.isEmpty ? '0' : frac);
  return paise > 0 ? paise : null;
}
