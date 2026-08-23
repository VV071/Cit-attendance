import 'package:cloud_firestore/cloud_firestore.dart';

import 'firestore_ref.dart';

/// Advisor/admin/coordinator role, backed by a `staff/{uid}` document. A
/// coordinator or admin is provisioned out-of-band (Firebase console / the
/// seed script) as the bootstrap step; from then on a coordinator can add
/// advisors entirely from within the app (see AdvisorService.assignAdvisor —
/// no further console work needed). Its existence is authority; `role`
/// distinguishes advisor / admin / coordinator. Students have no staff doc.
class StaffProfile {
  final String uid;
  final String role; // 'advisor' | 'admin' | 'coordinator'
  final List<String> sections; // all sections this advisor owns
  final String? section; // convenience: the primary section (sections[0])
  final String? classroomId; // advisor's default classroom
  final String? name;

  /// Whether `staff/{uid}.palm` holds a usable template — the prerequisite for
  /// opening a year-3 period (build brief §5). Only the presence is carried
  /// here; the embedding itself never needs to reach the client for anything
  /// this profile is used for.
  final bool palmEnrolled;
  final String? palmModelVersion;

  const StaffProfile({
    required this.uid,
    required this.role,
    this.sections = const [],
    this.section,
    this.classroomId,
    this.name,
    this.palmEnrolled = false,
    this.palmModelVersion,
  });

  // 'admin' is the LEGACY role value from before the §7 hierarchy
  // (advisor / coordinator / hod). It is treated as coordinator-equivalent so
  // accounts that predate the migration keep working.
  bool get isAdmin => role == 'admin' || role == 'coordinator' || role == 'hod';
  bool get isCoordinator => role == 'coordinator' || role == 'admin';
  bool get isHod => role == 'hod';
  bool get isAdvisor => role == 'advisor' || isAdmin;

  /// Any staff member may register and fingerprint a venue.
  ///
  /// Deliberately broad: a room cannot be used as a venue until it has a
  /// fingerprint, and the person who knows which room a class is in — and is
  /// standing in it — is the advisor. Restricting this to coordinators made
  /// fingerprinting a bottleneck that blocked the rollout.
  ///
  /// This grants no new power to defraud: an advisor already opens the session
  /// and already holds the manual-marking backstop, so anyone willing to abuse
  /// this can already mark whoever they like by hand.
  bool get canManageVenues => true;

  factory StaffProfile.fromFirestore(Map<String, dynamic> d, String uid) {
    final sections = ((d['sections'] as List?) ?? const [])
        .map((e) => e.toString())
        .toList();
    return StaffProfile(
        uid: uid,
        role: d['role'] as String? ?? 'advisor',
        sections: sections,
        // Prefer the explicit `section` field; else the first of `sections`.
        section: (d['section'] as String?) ??
            (sections.isNotEmpty ? sections.first : null),
        classroomId: d['classroom_id'] as String?,
        name: d['name'] as String?,
        // Enrolled if EITHER shape is present: the multi-template
        // `embeddings[]` written by current enrolment, or the legacy single
        // `embedding`. Checking only the latter would report a staff member who
        // re-enrolled under the new flow as not enrolled at all.
        palmEnrolled: d['palm'] is Map &&
            (((d['palm']['embeddings'] as List?)?.isNotEmpty ?? false) ||
                (d['palm']['embedding'] as List?)?.length == 256),
        palmModelVersion: (d['palm'] is Map) ? d['palm']['model_version'] as String? : null,
      );
  }
}

class StaffService {
  final FirebaseFirestore _firestore;
  StaffService({FirebaseFirestore? firestore})
      : _firestore = firestore ?? appFirestore;

  /// Returns the staff profile for a uid, or null if the user is not staff.
  Future<StaffProfile?> profileFor(String uid) async {
    final snap = await _firestore.collection('staff').doc(uid).get();
    if (!snap.exists) return null;
    return StaffProfile.fromFirestore(snap.data()!, uid);
  }
}
