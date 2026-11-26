import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Minimal secret storage seam: Keystore/Keychain in the app, a map in tests.
abstract class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class DeviceSecretStore implements SecretStore {
  static const _s = FlutterSecureStorage();
  @override
  Future<String?> read(String key) => _s.read(key: key);
  @override
  Future<void> write(String key, String value) => _s.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _s.delete(key: key);
}

/// The terminal's Ed25519 identity. The private seed never leaves secure storage;
/// the server verifies every offline record against the registered public key.
class TerminalSigner {
  static const _seedKey = 'palmpay.terminal.ed25519.seed';
  final SecretStore store;
  final _alg = Ed25519();
  SimpleKeyPair? _kp;

  TerminalSigner(this.store);

  Future<SimpleKeyPair> _keyPair() async {
    if (_kp != null) return _kp!;
    final saved = await store.read(_seedKey);
    if (saved != null) return _kp = await _alg.newKeyPairFromSeed(base64Decode(saved));
    final kp = await _alg.newKeyPair();
    await store.write(_seedKey, base64Encode(await kp.extractPrivateKeyBytes()));
    return _kp = kp;
  }

  Future<String> publicKeyB64() async => base64Encode((await (await _keyPair()).extractPublicKey()).bytes);

  Future<String> sign(String payload) async {
    final sig = await _alg.sign(utf8.encode(payload), keyPair: await _keyPair());
    return base64Encode(sig.bytes);
  }

  Future<void> reset() async {
    _kp = null;
    await store.delete(_seedKey);
  }
}
