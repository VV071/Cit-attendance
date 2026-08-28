import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';

/// What the server said about this handset's claim on the student's account.
enum DeviceClaimStatus {
  /// This device is the registered one (either already, or just now).
  ok,

  /// The account is registered to a DIFFERENT device. Attendance from here
  /// will be refused, so the student must not be left on the home screen
  /// believing otherwise.
  conflict,

  /// No roster document yet — nothing to bind to. The student can still use
  /// the app; they simply have not been added to a section.
  noProfile,

  /// The check could not be completed (offline, function unavailable).
  ///
  /// Distinct from [conflict] and treated as PASS by the client. A student
  /// standing in a classroom with a weak signal must not be locked out of
  /// their own app because a courtesy check timed out — and it costs nothing
  /// to be lenient here, because `submitAttendance` enforces the same rule
  /// server-side and cannot be skipped.
  unknown,
}

class DeviceClaim {
  final DeviceClaimStatus status;

  /// Last 4 characters of the registered device's id, when there is a
  /// conflict. Enough for a student to quote to an advisor looking at the same
  /// roster; not enough to be worth anything to anyone else.
  final String? boundDeviceHint;
  final DateTime? boundAt;

  const DeviceClaim(this.status, {this.boundDeviceHint, this.boundAt});

  bool get blocksUse => status == DeviceClaimStatus.conflict;

  /// What to tell the student. Written to be actionable: the only route back
  /// is through a staff member, so it says so.
  String get message => switch (status) {
        DeviceClaimStatus.conflict =>
          'Your account is already registered to another phone'
              '${boundDeviceHint != null ? ' (…$boundDeviceHint)' : ''}. '
              'Attendance can only be marked from that device. If you have '
              'changed phones, ask your advisor to release the old one, then '
              'sign in again here.',
        DeviceClaimStatus.noProfile =>
          "You aren't on a section roster yet. Ask your advisor to add you.",
        _ => '',
      };
}

/// One registered device per student (§7).
///
/// The claim below is a COURTESY, not the control. It exists so a student
/// learns at sign-in that they are on the wrong handset, rather than finding
/// out from an unexplained rejection while standing in a classroom with a
/// window closing. The control itself is in `submitAttendance`, which performs
/// the same check server-side and cannot be skipped by a modified client.
class DeviceBindingService {
  final FirebaseFunctions _functions;

  DeviceBindingService({FirebaseFunctions? functions})
      : _functions =
            functions ?? FirebaseFunctions.instanceFor(region: 'asia-south1');

  /// Claim this handset for the signed-in student.
  ///
  /// Never throws. Every failure resolves to [DeviceClaimStatus.unknown],
  /// which callers treat as "carry on" — see the field doc there.
  Future<DeviceClaim> claim(String deviceId) async {
    try {
      final res = await _functions
          .httpsCallable('claimStudentDevice')
          .call({'device_id': deviceId});
      final m = (res.data as Map).cast<String, dynamic>();
      return switch (m['status'] as String?) {
        'ok' || 'bound' => const DeviceClaim(DeviceClaimStatus.ok),
        'no_profile' => const DeviceClaim(DeviceClaimStatus.noProfile),
        'conflict' => DeviceClaim(
            DeviceClaimStatus.conflict,
            boundDeviceHint: m['bound_device_hint'] as String?,
            boundAt: DateTime.tryParse((m['device_bound_at'] ?? '').toString()),
          ),
        _ => const DeviceClaim(DeviceClaimStatus.unknown),
      };
    } catch (e) {
      debugPrint('[DeviceBinding] claim failed: $e');
      return const DeviceClaim(DeviceClaimStatus.unknown);
    }
  }

  /// Staff action: release a student's registered device so they can sign in
  /// on a new one.
  ///
  /// Throws on failure — unlike [claim], this one is a deliberate action taken
  /// by a person who is watching, and silently doing nothing would be worse
  /// than an error message.
  Future<void> release(String studentId) async {
    await _functions
        .httpsCallable('releaseStudentDevice')
        .call({'student_id': studentId});
  }
}
