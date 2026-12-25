import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';
import 'storage_service.dart';

class SecurityService extends ChangeNotifier {
  static const int _pbkdf2Iterations = 25000;
  static const String _hashPrefix = 'pbkdf2_sha256';
  static const int _maxFreeAttempts = 5;

  final StorageService storageService;
  final LocalAuthentication _localAuth = LocalAuthentication();

  bool _isLocked = false;
  bool get isLocked => _isLocked;

  bool _isAuthenticatingBiometric = false;
  bool get isAuthenticatingBiometric => _isAuthenticatingBiometric;

  bool _canCheckBiometrics = false;
  bool get canCheckBiometrics => _canCheckBiometrics;

  List<BiometricType> _availableBiometrics = [];
  List<BiometricType> get availableBiometrics => _availableBiometrics;

  int _failedAttempts = 0;
  DateTime? _lockoutUntil;
  DateTime? get lockoutUntil => _lockoutUntil;
  int get failedAttempts => _failedAttempts;

  SecurityService({required this.storageService}) {
    // Fail-closed: if app lock is enabled, always start locked
    if (storageService.settings.isAppLockEnabled) {
      _isLocked = true;
    }
  }

  Future<void> init() async {
    try {
      _canCheckBiometrics = await _localAuth.canCheckBiometrics ||
          await _localAuth.isDeviceSupported();
      if (_canCheckBiometrics) {
        _availableBiometrics = await _localAuth.getAvailableBiometrics();
      }
      notifyListeners();
    } catch (e) {
      debugPrint('Error checking biometrics: $e');
    }
  }

  bool get hasFaceUnlock =>
      _availableBiometrics.contains(BiometricType.face);

  bool get hasFingerprint =>
      _availableBiometrics.contains(BiometricType.fingerprint) ||
      _availableBiometrics.contains(BiometricType.strong) ||
      _availableBiometrics.contains(BiometricType.weak);

  bool get isInLockout {
    final until = _lockoutUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  int get remainingLockoutSeconds {
    final until = _lockoutUntil;
    if (until == null) return 0;
    final diff = until.difference(DateTime.now()).inSeconds;
    return diff > 0 ? diff : 0;
  }

  void lock() {
    if (_isAuthenticatingBiometric) return;
    if (storageService.settings.isAppLockEnabled) {
      if (!_isLocked) {
        _isLocked = true;
        notifyListeners();
      }
    }
  }

  void unlock() {
    _failedAttempts = 0;
    _lockoutUntil = null;
    _isLocked = false;
    notifyListeners();
  }

  static String _randomSaltHex([int byteLen = 16]) {
    final rng = Random.secure();
    final bytes = List<int>.generate(byteLen, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Constant-time string comparison to avoid timing side-channels.
  static bool _constantTimeEquals(String a, String b) {
    final ab = utf8.encode(a);
    final bb = utf8.encode(b);
    if (ab.length != bb.length) return false;
    int diff = 0;
    for (int i = 0; i < ab.length; i++) {
      diff |= ab[i] ^ bb[i];
    }
    return diff == 0;
  }

  /// PBKDF2-HMAC-SHA256 derived key formatted as:
  /// `pbkdf2_sha256$<iterations>$<saltHex>$<derivedHex>`
  static String hashPin(String pin, String salt, {int iterations = _pbkdf2Iterations}) {
    final passwordBytes = utf8.encode(pin);
    final saltBytes = utf8.encode(salt);
    final hmac = Hmac(sha256, passwordBytes);
    final block = Uint8List(saltBytes.length + 4);
    block.setRange(0, saltBytes.length, saltBytes);
    block[saltBytes.length + 3] = 1; // big-endian block index = 1

    var u = Uint8List.fromList(hmac.convert(block).bytes);
    final t = Uint8List.fromList(u);
    for (int i = 1; i < iterations; i++) {
      u = Uint8List.fromList(hmac.convert(u).bytes);
      for (int j = 0; j < t.length; j++) {
        t[j] ^= u[j];
      }
    }
    final derivedHex = t.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '$_hashPrefix\$$iterations\$$salt\$$derivedHex';
  }

  static String _legacyHashPin(String pin, String salt) {
    final bytes = utf8.encode('tapsend_salt_${salt}_${pin}_key');
    return sha256.convert(bytes).toString();
  }

  void _recordFailedAttempt() {
    _failedAttempts++;
    if (_failedAttempts >= _maxFreeAttempts) {
      final exp = (_failedAttempts - _maxFreeAttempts).clamp(0, 5);
      final waitSec = min(300, 15 * (1 << exp));
      _lockoutUntil = DateTime.now().add(Duration(seconds: waitSec));
      notifyListeners();
    }
  }

  bool verifyPin(String enteredPin) {
    if (isInLockout) return false;
    final storedPin = storageService.settings.appLockPin;
    final deviceSalt = storageService.settings.deviceId;
    if (storedPin.isEmpty) return false;

    // 1. Versioned PBKDF2-HMAC-SHA256 format
    if (storedPin.startsWith('$_hashPrefix\$')) {
      final parts = storedPin.split('\$');
      if (parts.length != 4) {
        _recordFailedAttempt();
        return false;
      }
      final parsedIters = int.tryParse(parts[1]);
      if (parsedIters == null || parsedIters < _pbkdf2Iterations || parsedIters > 500000) {
        _recordFailedAttempt();
        return false;
      }
      final salt = parts[2];
      final expected = hashPin(enteredPin, salt, iterations: parsedIters);
      if (_constantTimeEquals(expected, storedPin)) {
        unlock();
        return true;
      }
      _recordFailedAttempt();
      return false;
    }

    // 2. Legacy single-round SHA-256 format: verify in constant time & upgrade cleanly
    if (storedPin.length == 64 && RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(storedPin)) {
      final legacyExpected = _legacyHashPin(enteredPin, deviceSalt);
      if (_constantTimeEquals(legacyExpected, storedPin.toLowerCase())) {
        storageService.settings.appLockPin = hashPin(enteredPin, _randomSaltHex());
        storageService.saveSettings();
        unlock();
        return true;
      }
      _recordFailedAttempt();
      return false;
    }

    // 3. Legacy plaintext PIN fallback: migrate immediately to PBKDF2
    if (_constantTimeEquals(enteredPin, storedPin)) {
      storageService.settings.appLockPin = hashPin(enteredPin, _randomSaltHex());
      storageService.saveSettings();
      unlock();
      return true;
    }
    _recordFailedAttempt();
    return false;
  }

  Future<bool> authenticateBiometric() async {
    if (!storageService.settings.isAppLockEnabled ||
        !storageService.settings.isBiometricEnabled ||
        !_canCheckBiometrics) {
      return false;
    }

    _isAuthenticatingBiometric = true;
    try {
      final didAuthenticate = await _localAuth.authenticate(
        localizedReason: 'Scan fingerprint or face to unlock Tap Send',
        biometricOnly: false,
        persistAcrossBackgrounding: true,
      );

      if (didAuthenticate) {
        unlock();
        return true;
      }
    } on PlatformException catch (e) {
      debugPrint('Biometric authentication error: $e');
    } finally {
      _isAuthenticatingBiometric = false;
    }
    return false;
  }

  Future<void> setAppLock({
    required bool enabled,
    required String pin,
    required bool biometric,
    required bool immediate,
  }) async {
    final settings = storageService.settings;
    if (enabled && pin.isEmpty && settings.appLockPin.isEmpty) {
      // Fail closed: do not turn on app lock without a valid PIN hash
      throw ArgumentError('A non-empty PIN is required to enable app lock');
    }
    settings.isAppLockEnabled = enabled;
    if (!enabled) {
      settings.appLockPin = '';
      _isLocked = false;
      _failedAttempts = 0;
      _lockoutUntil = null;
    } else if (pin.isNotEmpty) {
      settings.appLockPin = hashPin(pin, _randomSaltHex());
    }
    settings.isBiometricEnabled = biometric;
    settings.isImmediateLockEnabled = immediate;
    await storageService.saveSettings();
    notifyListeners();
  }
}
