import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import 'firestore_ref.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/student_profile.dart';

/// The enrolment was written to this phone but did NOT reach Firestore.
///
/// Worth its own type because the consequence is specific and severe: palm
/// verification happens on the SERVER, against the document in Firestore. A
/// template that only exists on the handset cannot match anything, so a
/// student in this state will be refused at the classroom door no matter how
/// good their scan is — and, before this was surfaced, with no indication that
/// anything had gone wrong.
class ProfileSyncException implements Exception {
  final Object cause;
  const ProfileSyncException(this.cause);

  /// True when the write was actively REFUSED rather than merely undelivered.
  ///
  /// A refusal will not fix itself by retrying on a better connection — it
  /// means the document the client assembled is one the security rules will
  /// not accept — so the two need different advice.
  bool get isPermissionDenied {
    final c = cause;
    if (c is FirebaseException) return c.code == 'permission-denied';
    return c.toString().toLowerCase().contains('permission-denied');
  }

  String get message => isPermissionDenied
      ? 'The server refused to store your enrolment. This is a configuration '
          'problem, not something you can fix by trying again — please tell '
          'your advisor.'
      : 'Your enrolment was saved on this phone but has not reached the '
          'server yet. Attendance is checked on the server, so it will not '
          'work until this syncs. Reconnect and retry.';

  @override
  String toString() => 'ProfileSyncException($cause)';
}

/// Local-first persistence for the single `students/{student_id}` profile
/// document (unified spec §8). One document per student — enrollment stores the
/// palm template, the enrolled hand side, roster fields, and the device
/// binding.
///
/// - Writes locally to SharedPreferences immediately (never blocks UI on net).
/// - Upserts to Firestore in the background; retried on connectivity change.
/// - One-tap delete removes local immediately + a tombstone, then deletes the
///   server doc in the background so a deleted profile can't be resurrected by
///   a later read.
class StudentService {
  static const _collection = 'students';
  static const _localKey = 'student_profile_local';
  static const _pendingDeleteKey = 'student_profile_pending_delete';
  static const _networkTimeout = Duration(seconds: 10);

  final FirebaseFirestore _firestore;
  final Connectivity _connectivity;
  SharedPreferences? _prefs;

  StudentService({FirebaseFirestore? firestore, Connectivity? connectivity})
      : _firestore = firestore ?? appFirestore,
        _connectivity = connectivity ?? Connectivity();

  DocumentReference<Map<String, dynamic>> _doc(String id) =>
      _firestore.collection(_collection).doc(id);

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
  }

  // ── Save (local-first) ──────────────────────────────────────────────────

  /// Persist the profile locally, then push it to Firestore.
  ///
  /// THROWS [ProfileSyncException] if the push does not land.
  ///
  /// ── Why this awaits, when "local-first" says it should not ──────────────
  ///
  /// It used to fire the Firestore write and return immediately, routing any
  /// failure into a `debugPrint` — which release builds strip. That is the
  /// single defect behind both halves of "the embedding sync is not working":
  ///
  ///   1. Enrolment reported SUCCESS whether or not the server ever received
  ///      the template. The student saw a tick and a confetti animation.
  ///   2. The local copy stayed `synced: false`, and [getProfile] prefers an
  ///      unsynced local profile over the server's — so the enrolling phone
  ///      went on showing "enrolled" for ever while the server had nothing, or
  ///      still had the PREVIOUS enrolment.
  ///
  /// From there both reported symptoms follow directly. A second device reads
  /// the server and disagrees with the first. And attendance — which is scored
  /// SERVER-SIDE, against whatever the server actually holds — gets compared
  /// to a stale template: comfortably above an impostor, comfortably below the
  /// threshold. A genuine palm at 0.459 against an impostor at 0.08 is exactly
  /// the shape of "right person, wrong template".
  ///
  /// Local-first is still honoured: the local write happens FIRST and is kept
  /// even when the push fails, so nothing is lost and [syncPending] can retry.
  /// What changes is that the caller is told, instead of being lied to.
  Future<void> saveProfile(StudentProfile profile) async {
    await _clearPendingDelete(profile.studentId);

    final existing = _localProfile();
    final toSave = (existing != null && existing.studentId == profile.studentId)
        ? profile.asUpdateOf(existing)
        : profile;

    await _saveLocal(toSave);

    try {
      await _pushAndVerify(toSave);
    } catch (e) {
      debugPrint('[StudentService] sync FAILED for ${toSave.docId}: $e');
      throw ProfileSyncException(e);
    }
    await _saveLocal(toSave.copyWith(synced: true));
    debugPrint('[StudentService] synced ${toSave.docId} '
        '(${toSave.templates.length} templates)');
  }

  /// Write the profile to Firestore and CONFIRM the biometric actually landed.
  ///
  /// ── Why the read-back ───────────────────────────────────────────────────
  ///
  /// A write that returns without throwing is not the same as an enrolment
  /// that is usable. The document the server ends up holding is what every
  /// future verification is scored against, and it is assembled by MERGING
  /// this payload into whatever was already there — so the only way to know
  /// the student is really enrolled is to look.
  ///
  /// It catches the failure that is otherwise completely silent: the biometric
  /// arriving in a shape the server will not score. Verification prefers the
  /// multi-template `embeddings` array and falls back to the single averaged
  /// `embedding`; if the array is missing, every future scan is compared
  /// against one blurred vector instead of four. That costs roughly the entire
  /// margin between a genuine match and a rejection — and it presents to the
  /// student as a low score on a perfectly good palm.
  ///
  /// Cheap: one small read, once, at the end of enrolment.
  Future<void> _pushAndVerify(StudentProfile profile) async {
    await _doc(profile.docId)
        .set(profile.toFirestore(), SetOptions(merge: true))
        .timeout(_networkTimeout);

    final check = await _doc(profile.docId)
        .get(const GetOptions(source: Source.server))
        .timeout(_networkTimeout);
    final stored = check.data();
    if (stored == null) {
      throw StateError('the enrolment document was not created');
    }
    final storedTemplates = (stored['embeddings'] as List?)?.length ?? 0;
    final storedLegacy = (stored['embedding'] as List?)?.length ?? 0;
    final expected = profile.templates.length;
    if (expected > 0 && storedTemplates != expected) {
      throw StateError('stored $storedTemplates of $expected palm templates');
    }
    if (expected == 0 && storedLegacy != 256) {
      throw StateError('the palm template did not store correctly');
    }
  }

  // ── Delete (DPDP §10 — one tap, optimistic) ─────────────────────────────

  /// Erase the student's biometric data.
  ///
  /// This CLEARS the biometric fields rather than deleting the document.
  /// Deleting the whole doc also destroyed `section` / `assigned_classroom` /
  /// `roster_email` — fields the advisor owns and the student cannot re-create
  /// — so a student who deleted their palm silently vanished from their
  /// section's roster and could never take attendance again, even after
  /// re-enrolling (the fresh doc had no section to inherit). DPDP requires
  /// erasing the biometric, not the class membership.
  Future<void> deleteProfile(String studentId) async {
    await _removeLocal();
    await _setPendingDelete(studentId);

    _clearBiometricsRemote(studentId).then((_) {
      _clearPendingDelete(studentId);
      debugPrint('[StudentService] cleared biometrics for $studentId');
    }).catchError((e) {
      debugPrint('[StudentService] biometric clear for $studentId queued: $e');
    });
  }

  /// The server-side erasure: drop the biometric fields, leave everything the
  /// advisor set untouched. `FieldValue.delete()` removes the keys outright so
  /// no stale embedding lingers in the document.
  Future<void> _clearBiometricsRemote(String studentId) {
    return _doc(studentId).update({
      // BOTH shapes, or the erasure is a lie.
      //
      // This used to delete only the legacy single `embedding`. The
      // multi-template `embeddings` array — which is what the server actually
      // scores against, in preference to the legacy field — survived
      // untouched. So "delete my palm" left the biometric on the server and
      // still verifiable, which is a DPDP problem in its own right, and it
      // also left a re-enrolment merging into a document that still carried
      // the old templates.
      //
      // firestore.rules already anticipated this: `isBiometricErasure` demands
      // that NEITHER 'embedding' nor 'embeddings' is present in the resulting
      // document. Deleting only one meant the erasure write was itself
      // rejected — permission-denied — and then retried for ever by the
      // pending-delete queue, silently.
      'embedding': FieldValue.delete(),
      'embeddings': FieldValue.delete(),
      'embedding_count': FieldValue.delete(),
      'template_spread_ok': FieldValue.delete(),
      'enroll_illumination': FieldValue.delete(),
      'enroll_pose': FieldValue.delete(),
      'hand_side': FieldValue.delete(),
      'model_version': FieldValue.delete(),
      'consent': false,
      'updated_at': DateTime.now().toIso8601String(),
    }).timeout(_networkTimeout);
  }

  // ── Read ────────────────────────────────────────────────────────────────
  /// Returns the student's profile, or null if not enrolled. Tries Firestore,
  /// falls back to the local cache; never blocks longer than [_networkTimeout].
  Future<StudentProfile?> getProfile(String studentId) async {
    try {
      final connectivity = await _connectivity.checkConnectivity();
      if (connectivity.contains(ConnectivityResult.none)) {
        return _localProfileFor(studentId);
      }

      // Flush a queued erasure in the background — don't block the read on it.
      unawaited(_processPendingDelete());
      final clearPending = _pendingDelete() == studentId;

      final snap = await _doc(studentId)
          .get(const GetOptions(source: Source.serverAndCache))
          .timeout(_networkTimeout);

      if (!snap.exists) {
        // Server says no doc. Keep an unsynced local profile (not yet pushed),
        // otherwise clear the cache so a server-side delete propagates here.
        final local = _localProfileFor(studentId);
        if (local != null && !local.synced) return local;
        await _removeLocal();
        return null;
      }

      var remote = StudentProfile.fromFirestore(snap.data()!).copyWith(synced: true);

      // An erasure that hasn't reached the server yet: the doc still carries
      // the old embedding, so present it as already-erased (roster intact)
      // rather than letting the palm appear to come back.
      if (clearPending) {
        final cleared = remote.withoutBiometrics();
        await _saveLocal(cleared);
        return cleared;
      }

      // Don't let a stale server read clobber a newer local write that hasn't
      // synced yet — e.g. a background sync that's still in flight, or one
      // that failed (a security-rule rejection, a network blip). Without this,
      // a foreground refresh right after enrolling could show the pre-enroll
      // (or pre-re-enroll) server state and make the just-captured embedding
      // appear to "disappear". Kick a sync retry now that we know we're online.
      final local = _localProfileFor(studentId);
      if (local != null && !local.synced && local.updatedAt.isAfter(remote.updatedAt)) {
        unawaited(syncPending());
        // Keep the newer local biometric fields, but take the roster fields
        // (section / classroom / device binding) from the server — the student
        // can't write those, so a local value is only ever a stale copy. This
        // is what made "start attendance" report "section not set" right after
        // a re-enrollment.
        final merged = local.withRosterFrom(remote);
        await _saveLocal(merged);
        return merged;
      }

      await _saveLocal(remote);
      return remote;
    } catch (e) {
      debugPrint('[StudentService] read failed, using local: $e');
      return _localProfileFor(studentId);
    }
  }

  /// Retry anything still queued. Safe to call often; does nothing when there
  /// is nothing pending.
  ///
  /// Uses the SAME write-and-verify path as [saveProfile], so a retry is held
  /// to the same standard as the original attempt. Marking a profile synced
  /// here on the strength of a bare `set()` would recreate exactly the bug
  /// this class of check exists to close: the phone believing an enrolment is
  /// on the server when the server cannot score it.
  Future<int> syncPending() async {
    var done = await _processPendingDelete();
    final local = _localProfile();
    if (local != null && !local.synced) {
      try {
        await _pushAndVerify(local);
        await _saveLocal(local.copyWith(synced: true));
        done++;
      } catch (e) {
        debugPrint('[StudentService] retry for ${local.docId} failed: $e');
      }
    }
    return done;
  }

  void startAutoSync() {
    _connectivity.onConnectivityChanged.listen((results) {
      if (!results.contains(ConnectivityResult.none)) syncPending();
    });
  }

  // ── Private ─────────────────────────────────────────────────────────────
  Future<int> _processPendingDelete() async {
    final id = _pendingDelete();
    if (id == null) return 0;
    try {
      // Retries the biometric CLEAR, not a document delete — see deleteProfile.
      await _clearBiometricsRemote(id);
      await _clearPendingDelete(id);
      return 1;
    } catch (e) {
      debugPrint('[StudentService] pending erasure $id still queued: $e');
      return 0;
    }
  }

  Future<void> _saveLocal(StudentProfile profile) async {
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    await prefs.setString(_localKey, profile.encode());
  }

  Future<void> _removeLocal() async {
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    await prefs.remove(_localKey);
  }

  StudentProfile? _localProfile() {
    final raw = _prefs?.getString(_localKey);
    if (raw == null) return null;
    try {
      return StudentProfile.decode(raw);
    } catch (_) {
      return null;
    }
  }

  StudentProfile? _localProfileFor(String studentId) {
    final p = _localProfile();
    return (p != null && p.studentId == studentId) ? p : null;
  }

  String? _pendingDelete() => _prefs?.getString(_pendingDeleteKey);

  Future<void> _setPendingDelete(String id) async {
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    await prefs.setString(_pendingDeleteKey, id);
  }

  Future<void> _clearPendingDelete(String id) async {
    final prefs = _prefs ?? await SharedPreferences.getInstance();
    if (prefs.getString(_pendingDeleteKey) == id) {
      await prefs.remove(_pendingDeleteKey);
    }
  }
}
