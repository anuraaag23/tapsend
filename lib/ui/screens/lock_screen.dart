import 'dart:async';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../services/security_service.dart';
import '../../theme/ios_animated_icons.dart';
import '../../theme/liquid_glass_surface.dart';
import '../../theme/liquid_glass_theme.dart';
import '../../theme/rubber_elastic.dart';

class LockScreen extends StatefulWidget {
  final SecurityService securityService;
  final bool isSettingUpPin;
  final bool isVerifyingCurrentPin;
  final ValueChanged<String>? onPinCreated;

  const LockScreen({
    super.key,
    required this.securityService,
    this.isSettingUpPin = false,
    this.isVerifyingCurrentPin = false,
    this.onPinCreated,
  });

  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  String _enteredPin = '';
  String _firstEnteredPin = '';
  bool _isConfirmingPin = false;
  String _errorMessage = '';

  late AnimationController _shakeController;
  late Animation<double> _shakeAnimation;
  Timer? _lockoutTicker;

  bool get _canCancel => widget.isSettingUpPin || widget.isVerifyingCurrentPin;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _shakeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );

    _shakeAnimation = TweenSequence<double>([
      TweenSequenceItem(tween: Tween(begin: 0.0, end: -12.0), weight: 1),
      TweenSequenceItem(tween: Tween(begin: -12.0, end: 12.0), weight: 2),
      TweenSequenceItem(tween: Tween(begin: 12.0, end: -8.0), weight: 2),
      TweenSequenceItem(tween: Tween(begin: -8.0, end: 8.0), weight: 2),
      TweenSequenceItem(tween: Tween(begin: 8.0, end: 0.0), weight: 1),
    ]).animate(_shakeController);

    _syncLockoutTicker();

    if (!widget.isSettingUpPin &&
        widget.securityService.canCheckBiometrics &&
        widget.securityService.storageService.settings.isBiometricEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _triggerBiometrics());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        !widget.isSettingUpPin &&
        widget.securityService.canCheckBiometrics &&
        widget.securityService.storageService.settings.isBiometricEnabled &&
        !widget.securityService.isAuthenticatingBiometric) {
      _triggerBiometrics();
    }
  }

  void _syncLockoutTicker() {
    _lockoutTicker?.cancel();
    _lockoutTicker = null;
    if (widget.securityService.isInLockout) {
      _lockoutTicker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        if (!widget.securityService.isInLockout) {
          _lockoutTicker?.cancel();
          _lockoutTicker = null;
          setState(() => _errorMessage = '');
        } else {
          setState(() {
            _errorMessage =
                'Too many attempts. Try again in ${widget.securityService.remainingLockoutSeconds}s';
          });
        }
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lockoutTicker?.cancel();
    _shakeController.dispose();
    super.dispose();
  }

  Future<void> _triggerBiometrics() async {
    final ok = await widget.securityService.authenticateBiometric();
    if (ok && widget.isVerifyingCurrentPin && mounted) {
      Navigator.pop(context, true);
    }
  }

  void _onDigitPressed(String digit) {
    if (_shakeController.isAnimating || _enteredPin.length >= 6) return;
    if (!widget.isSettingUpPin && widget.securityService.isInLockout) {
      _syncLockoutTicker();
      setState(() {
        _errorMessage =
            'Too many attempts. Try again in ${widget.securityService.remainingLockoutSeconds}s';
      });
      return;
    }
    HapticFeedback.lightImpact();
    setState(() {
      _enteredPin += digit;
      _errorMessage = '';
    });
    if (_enteredPin.length == 6) {
      _handleCompletedPin();
    }
  }

  void _onDeletePressed() {
    if (_enteredPin.isEmpty || _shakeController.isAnimating) return;
    HapticFeedback.selectionClick();
    setState(() {
      _enteredPin = _enteredPin.substring(0, _enteredPin.length - 1);
      _errorMessage = '';
    });
  }

  void _handleCompletedPin() {
    if (widget.isSettingUpPin) {
      if (!_isConfirmingPin) {
        setState(() {
          _firstEnteredPin = _enteredPin;
          _enteredPin = '';
          _isConfirmingPin = true;
        });
      } else {
        if (_enteredPin == _firstEnteredPin) {
          widget.onPinCreated?.call(_enteredPin);
          Navigator.pop(context, _enteredPin);
        } else {
          _triggerShake('Passcodes do not match. Try again.');
          setState(() {
            _enteredPin = '';
            _firstEnteredPin = '';
            _isConfirmingPin = false;
          });
        }
      }
    } else {
      final success = widget.securityService.verifyPin(_enteredPin);
      if (success && widget.isVerifyingCurrentPin) {
        Navigator.pop(context, true);
        return;
      }
      if (!success) {
        if (widget.securityService.isInLockout) {
          _syncLockoutTicker();
          _triggerShake(
            'Too many attempts. Try again in ${widget.securityService.remainingLockoutSeconds}s',
          );
        } else {
          _triggerShake('Incorrect passcode');
        }
        setState(() => _enteredPin = '');
      }
    }
  }

  void _triggerShake(String error) {
    HapticFeedback.heavyImpact();
    setState(() => _errorMessage = error);
    _shakeController.forward(from: 0.0);
  }

  @override
  Widget build(BuildContext context) {
    String title = 'Tap Send Locked';
    String subtitle = 'Enter your 6-digit passcode';

    if (widget.isSettingUpPin) {
      if (_isConfirmingPin) {
        title = 'Confirm Passcode';
        subtitle = 'Re-enter your 6-digit passcode to confirm';
      } else {
        title = 'Set App Passcode';
        subtitle = 'Create a secure 6-digit passcode for Tap Send';
      }
    } else if (widget.isVerifyingCurrentPin) {
      title = 'Verify Passcode';
      subtitle = 'Enter your current 6-digit passcode to turn off App Lock';
    }

    final isDark = LiquidGlassTheme.isDark(context);
    final textColor = LiquidGlassTheme.ink(context);
    final mutedColor = LiquidGlassTheme.inkMuted(context);
    final accent = LiquidGlassTheme.primary;

    return Focus(
      autofocus: true,
      onKeyEvent: (_, event) {
        if (event is! KeyDownEvent) return KeyEventResult.ignored;
        final key = event.logicalKey;
        if (key == LogicalKeyboardKey.backspace || key == LogicalKeyboardKey.delete) {
          _onDeletePressed();
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.escape && _canCancel) {
          Navigator.pop(context);
          return KeyEventResult.handled;
        }
        final ch = event.character;
        if (ch != null && ch.length == 1 && ch.codeUnitAt(0) >= 48 && ch.codeUnitAt(0) <= 57) {
          _onDigitPressed(ch);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Scaffold(
      backgroundColor: isDark ? LiquidGlassTheme.bgDark : LiquidGlassTheme.bgLight,
      body: LiquidGlassBackdropCanvas(
        child: SafeArea(
          child: Stack(
            children: [
              LayoutBuilder(
                builder: (context, constraints) {
                  final isLandscape = constraints.maxWidth > constraints.maxHeight;
                  final isCompact = constraints.maxHeight < 620 || constraints.maxWidth < 360;
                  final btnSize = isCompact ? 56.0 : 72.0;
                  final btnSpacing = isCompact ? 10.0 : 16.0;

                  final badge = LiquidGlassSurface(
                    width: isCompact ? 62 : 76,
                    height: isCompact ? 62 : 76,
                    borderRadius: 38,
                    liveBlur: false,
                    tintColor: accent.withValues(alpha: 0.85),
                    accentWetColor: accent,
                    child: Center(
                      child: IOSAnimatedIcon(
                        kind: IOSSymbolKind.lockShield,
                        color: LiquidGlassTheme.mintMist,
                        size: isCompact ? 30 : 36,
                        active: true,
                        isDark: true,
                      ),
                    ),
                  );

                  final headerCol = Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      badge,
                      SizedBox(height: isCompact ? 12 : 18),
                      Text(
                        title,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: isCompact ? 20 : 24,
                          fontWeight: FontWeight.w800,
                          color: textColor,
                          letterSpacing: -0.5,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _errorMessage.isNotEmpty ? _errorMessage : subtitle,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: _errorMessage.isNotEmpty ? FontWeight.w700 : FontWeight.w500,
                          color: _errorMessage.isNotEmpty ? LiquidGlassTheme.systemRed : mutedColor,
                        ),
                      ),
                      SizedBox(height: isCompact ? 18 : 26),
                      _buildPinDots(isDark),
                    ],
                  );

                  final padCol = ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: isCompact ? 248 : 310),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _buildNumpadRow(['1', '2', '3'], ['', 'ABC', 'DEF'], textColor, mutedColor, btnSize),
                        SizedBox(height: btnSpacing),
                        _buildNumpadRow(['4', '5', '6'], ['GHI', 'JKL', 'MNO'], textColor, mutedColor, btnSize),
                        SizedBox(height: btnSpacing),
                        _buildNumpadRow(['7', '8', '9'], ['PQRS', 'TUV', 'WXYZ'], textColor, mutedColor, btnSize),
                        SizedBox(height: btnSpacing),
                        _buildBottomRow(textColor, mutedColor, btnSize),
                      ],
                    ),
                  );

                  if (isLandscape) {
                    return Center(
                      child: SingleChildScrollView(
                        physics: GlassLockableScrollPhysics.platform(bouncingOnIos: Platform.isIOS),
                        padding: EdgeInsets.fromLTRB(
                          _canCancel ? 68 : 28,
                          16,
                          28,
                          16,
                        ),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 780),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Expanded(child: headerCol),
                              const SizedBox(width: 28),
                              padCol,
                            ],
                          ),
                        ),
                      ),
                    );
                  }

                  return Center(
                    child: SingleChildScrollView(
                      physics: GlassLockableScrollPhysics.platform(bouncingOnIos: Platform.isIOS),
                      padding: EdgeInsets.fromLTRB(
                        24,
                        _canCancel ? 62 : 16,
                        24,
                        16,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          headerCol,
                          SizedBox(height: isCompact ? 20 : 34),
                          padCol,
                        ],
                      ),
                    ),
                  );
                },
              ),
              if (_canCancel)
                Positioned(
                  top: 12,
                  left: 16,
                  child: LiquidGlassTapButton(
                    onTap: () => Navigator.pop(context),
                    width: 44,
                    height: 44,
                    borderRadius: 22,
                    semanticLabel: 'Cancel',
                    child: Icon(CupertinoIcons.xmark, size: 18, color: textColor),
                  ),
                ),
            ],
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildPinDots(bool isDark) {
    final accent = LiquidGlassTheme.primary;
    return AnimatedBuilder(
      animation: _shakeAnimation,
      builder: (context, child) {
        return Transform.translate(offset: Offset(_shakeAnimation.value, 0), child: child);
      },
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: List.generate(6, (i) {
          final isFilled = i < _enteredPin.length;
          return SizedBox(
            width: 31,
            height: 18,
            child: Center(
              child: AnimatedScale(
                scale: isFilled ? 1.0 : 0.82,
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                child: Container(
                  width: 17,
                  height: 17,
                  decoration: BoxDecoration(
                    color: isFilled
                        ? accent
                        : (isDark
                            ? LiquidGlassTheme.mintMist.withValues(alpha: 0.16)
                            : LiquidGlassTheme.obsidianPine.withValues(alpha: 0.12)),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: isFilled
                          ? LiquidGlassTheme.mintMist.withValues(alpha: 0.72)
                          : (isDark
                              ? LiquidGlassTheme.mintMist.withValues(alpha: 0.25)
                              : LiquidGlassTheme.obsidianPine.withValues(alpha: 0.14)),
                    ),
                    boxShadow: isFilled
                        ? [BoxShadow(color: accent.withValues(alpha: 0.45), blurRadius: 8)]
                        : const [],
                  ),
                ),
              ),
            ),
          );
        }),
      ),
    );
  }

  Widget _buildNumpadRow(
    List<String> digits,
    List<String> letters,
    Color textColor,
    Color mutedColor,
    double size,
  ) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: List.generate(3, (i) {
        return LiquidGlassTapButton(
          onTap: () => _onDigitPressed(digits[i]),
          width: size,
          height: size,
          borderRadius: size / 2,
          glassStrength: 0.62,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                digits[i],
                style: TextStyle(
                  fontSize: size < 60 ? 22 : 27,
                  fontWeight: FontWeight.w500,
                  color: textColor,
                  height: 1.0,
                ),
              ),
              SizedBox(
                height: size < 60 ? 11 : 13,
                child: letters[i].isNotEmpty
                    ? Center(
                        child: Text(
                          letters[i],
                          style: TextStyle(
                            fontSize: size < 60 ? 8.5 : 9.5,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 1.2,
                            color: mutedColor,
                            height: 1.0,
                          ),
                        ),
                      )
                    : null,
              ),
            ],
          ),
        );
      }),
    );
  }

  Widget _buildBottomRow(Color textColor, Color mutedColor, double size) {
    final canBiometric = !widget.isSettingUpPin &&
        widget.securityService.canCheckBiometrics &&
        widget.securityService.storageService.settings.isBiometricEnabled;

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        if (canBiometric)
          LiquidGlassTapButton(
            onTap: _triggerBiometrics,
            width: size,
            height: size,
            borderRadius: size / 2,
            semanticLabel: 'Biometric unlock',
            child: Icon(
              Platform.isIOS ? CupertinoIcons.viewfinder : Icons.fingerprint_rounded,
              size: size < 60 ? 24 : 28,
              color: LiquidGlassTheme.accentInk(context),
            ),
          )
        else
          SizedBox(width: size, height: size),
        LiquidGlassTapButton(
          onTap: () => _onDigitPressed('0'),
          width: size,
          height: size,
          borderRadius: size / 2,
          glassStrength: 0.62,
          child: Text(
            '0',
            style: TextStyle(fontSize: size < 60 ? 22 : 27, fontWeight: FontWeight.w500, color: textColor),
          ),
        ),
        LiquidGlassTapButton(
          onTap: _onDeletePressed,
          width: size,
          height: size,
          borderRadius: size / 2,
          semanticLabel: 'Backspace',
          child: Transform.translate(
            offset: const Offset(-1.5, 0),
            child: Icon(CupertinoIcons.delete_left_fill, size: size < 60 ? 20 : 23, color: textColor),
          ),
        ),
      ],
    );
  }
}
