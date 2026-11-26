import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../palm/capture_controller.dart';
import '../palm/deploy_config.dart';
import '../palm/hand_detector.dart';
import '../palm/liveness_detector.dart';
import '../palm/palm_model_service.dart';
import '../palm/preprocessing.dart';
import 'api.dart';

final prefsProvider = Provider<SharedPreferences>((ref) => throw UnimplementedError('overridden in main'));
final apiProvider = Provider<Api>((ref) => throw UnimplementedError('overridden in main'));
final authProvider = StreamProvider<User?>((ref) => FirebaseAuth.instance.userChanges());

class ModeNotifier extends Notifier<String?> {
  static const _key = 'palmpay.mode';
  @override
  String? build() => ref.read(prefsProvider).getString(_key);
  Future<void> set(String? mode) async {
    final p = ref.read(prefsProvider);
    mode == null ? await p.remove(_key) : await p.setString(_key, mode);
    state = mode;
  }
}

final modeProvider = NotifierProvider<ModeNotifier, String?>(ModeNotifier.new);

final deployConfigProvider = FutureProvider<DeployConfig>((ref) => DeployConfig.load());

final palmModelProvider = FutureProvider<PalmModelService>((ref) async {
  final model = PalmModelService(await ref.watch(deployConfigProvider.future));
  await model.load();
  return model;
});

final captureControllerProvider =
    FutureProvider.family<CaptureController, void>((ref, _) async {
  final cfg = await ref.watch(deployConfigProvider.future);
  final model = await ref.watch(palmModelProvider.future);
  final detector = MediaPipeHandDetector();
  await detector.init();
  final ctrl = CaptureController(
    cfg: cfg,
    model: model,
    pre: PalmPreprocessor(cfg),
    handDetector: detector,
    liveness: const LivenessDetector(),
  );
  ref.onDispose(() {
    ctrl.dispose();
    detector.dispose();
  });
  return ctrl;
});
