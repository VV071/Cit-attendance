import 'package:cloud_functions/cloud_functions.dart';

/// Thin wrapper over the callable Cloud Functions. Every money decision is
/// made server-side; the app only sends evidence and shows the verdict.
class Api {
  final FirebaseFunctions _f;
  Api(this._f);

  Future<Map<String, dynamic>> call(String name, [Map<String, dynamic>? data]) async {
    final r = await _f
        .httpsCallable(name, options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
        .call<dynamic>(data ?? const {});
    return Map<String, dynamic>.from(r.data as Map);
  }
}

/// True when the failure means "could not reach the server", i.e. the
/// terminal may fall back to an offline payment.
bool isNetworkFailure(Object e) =>
    e is FirebaseFunctionsException && (e.code == 'unavailable' || e.code == 'deadline-exceeded');

String errorText(Object e) => e is FirebaseFunctionsException ? (e.message ?? e.code) : e.toString();
