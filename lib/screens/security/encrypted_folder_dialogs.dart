import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show SelectableText;
import 'package:flutter/services.dart';

import '../../services/security/biometric_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_dialog.dart';

/// What the user chose on the unlock dialog.
enum UnlockAction { password, biometric, recovery }

class UnlockRequest {
  const UnlockRequest(this.action, [this.password]);
  final UnlockAction action;
  final String? password;
}

const _codeStyle = TextStyle(fontFamily: 'monospace', fontSize: 17, fontWeight: FontWeight.w600, letterSpacing: 1);

/// Asks for a new password (with confirmation) when encrypting a folder. Null if canceled.
Future<String?> promptNewEncryptionPassword(BuildContext context, {required String folderName}) =>
    showCupertinoDialog<String>(context: context, builder: (_) => _NewPasswordDialog(folderName: folderName));

/// Shows the recovery code once. Returns only after the user confirms they saved it.
Future<void> showEncryptedRecoveryCode(BuildContext context, String code) =>
    showCupertinoDialog<void>(context: context, barrierDismissible: false, builder: (_) => _RecoveryDialog(code: code));

/// Asks how to unlock. Null if canceled.
Future<UnlockRequest?> promptUnlock(
  BuildContext context, {
  required String folderName,
  required bool biometricAvailable,
  String? error,
  bool autoPrompt = false,
}) =>
    showCupertinoDialog<UnlockRequest>(
      context: context,
      builder: (_) => _UnlockDialog(
        folderName: folderName,
        biometricAvailable: biometricAvailable,
        initialError: error,
        autoPrompt: autoPrompt,
      ),
    );

/// Asks for the recovery code. Null if canceled.
Future<String?> promptRecoveryCode(BuildContext context, {String? error}) =>
    showCupertinoDialog<String>(context: context, builder: (_) => _EnterRecoveryDialog(initialError: error));

/// Asks for a new password when changing it. Null if canceled.
Future<String?> promptChangePassword(BuildContext context) =>
    showCupertinoDialog<String>(context: context, builder: (_) => const _NewPasswordDialog(folderName: '', isChange: true));

/// Asks for a decoy password. Null if canceled.
Future<String?> promptDecoyPassword(BuildContext context) =>
    showCupertinoDialog<String>(context: context, builder: (_) => const _NewPasswordDialog(folderName: '', decoy: true));

// ---- dialogs ----

class _NewPasswordDialog extends StatefulWidget {
  const _NewPasswordDialog({required this.folderName, this.isChange = false, this.decoy = false});
  final String folderName;
  final bool isChange;
  final bool decoy;

  @override
  State<_NewPasswordDialog> createState() => _NewPasswordDialogState();
}

class _NewPasswordDialogState extends State<_NewPasswordDialog> {
  final _pw = TextEditingController();
  final _confirm = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _pw.dispose();
    _confirm.dispose();
    super.dispose();
  }

  void _submit() {
    final pw = _pw.text;
    if (pw.length < 6) {
      setState(() => _error = 'Use at least 6 characters.');
      return;
    }
    if (pw != _confirm.text) {
      setState(() => _error = 'The two passwords do not match.');
      return;
    }
    Navigator.pop(context, pw);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = MediaQuery.of(context).platformBrightness == Brightness.dark;
    final title = widget.decoy
        ? 'Decoy Password'
        : widget.isChange
            ? 'New Password'
            : 'Encrypt Folder';
    final desc = widget.decoy
        ? 'Set a second, different password. Entering it opens an empty folder instead of your real files — useful if you are ever forced to unlock it. Your real files stay hidden and are never shown or mentioned.'
        : widget.isChange
            ? 'Choose a new password for this folder. The recovery code stays the same.'
            : 'Files you add to this folder are encrypted on your phone before they are uploaded. Only this password (or the recovery code) can open them — no one else, not even the server.';
    final button = widget.decoy
        ? 'Set Decoy'
        : widget.isChange
            ? 'Save'
            : 'Encrypt';
    return AeroDialog(
      title: Text(title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            desc,
            style: TextStyle(fontSize: 13, color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight),
          ),
          const SizedBox(height: 4),
          AeroDialogField(
            controller: _pw,
            placeholder: widget.decoy ? 'Decoy password' : 'Password',
            onChanged: (_) => setState(() => _error = null),
          ),
          AeroDialogField(
            controller: _confirm,
            placeholder: widget.decoy ? 'Confirm decoy password' : 'Confirm password',
            error: _error,
            onSubmitted: _submit,
          ),
        ],
      ),
      actions: [
        AeroDialogAction(child: const Text('Cancel'), onPressed: () => Navigator.pop(context)),
        AeroDialogAction(child: Text(button), isDefaultAction: true, onPressed: _submit),
      ],
    );
  }
}

class _RecoveryDialog extends StatefulWidget {
  const _RecoveryDialog({required this.code});
  final String code;

  @override
  State<_RecoveryDialog> createState() => _RecoveryDialogState();
}

class _RecoveryDialogState extends State<_RecoveryDialog> {
  bool _copied = false;

  @override
  Widget build(BuildContext context) {
    final isDark = MediaQuery.of(context).platformBrightness == Brightness.dark;
    return AeroDialog(
      title: const Text('Save Your Recovery Code'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'This is the only way back in if you forget the password. Write it down or save it somewhere safe — it is not stored anywhere else and cannot be shown again.',
            style: TextStyle(fontSize: 13, color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            decoration: BoxDecoration(
              color: isDark ? AppleColors.darkElevated : AppleColors.lightBackground,
              borderRadius: BorderRadius.circular(12),
            ),
            child: SelectableText(widget.code, textAlign: TextAlign.center, style: _codeStyle.copyWith(
              color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
            )),
          ),
          const SizedBox(height: 10),
          CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: widget.code));
              if (mounted) setState(() => _copied = true);
            },
            child: Text(_copied ? 'Copied ✓' : 'Copy', style: const TextStyle(fontSize: 14)),
          ),
        ],
      ),
      actions: [
        AeroDialogAction(child: const Text('I Saved It'), isDefaultAction: true, onPressed: () => Navigator.pop(context)),
      ],
    );
  }
}

class _UnlockDialog extends StatefulWidget {
  const _UnlockDialog({
    required this.folderName,
    required this.biometricAvailable,
    this.initialError,
    this.autoPrompt = false,
  });
  final String folderName;
  final bool biometricAvailable;
  final String? initialError;
  final bool autoPrompt;

  @override
  State<_UnlockDialog> createState() => _UnlockDialogState();
}

class _UnlockDialogState extends State<_UnlockDialog> {
  final _pw = TextEditingController();
  late String? _error = widget.initialError;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // Fingerprint-first: try it once as soon as the dialog opens, but keep the password field right
    // here on screen. If the fingerprint is cancelled or fails, the user simply types the password.
    if (widget.autoPrompt && widget.biometricAvailable) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _tryBiometric());
    }
  }

  @override
  void dispose() {
    _pw.dispose();
    super.dispose();
  }

  /// Runs the fingerprint prompt from within the dialog so the dialog stays underneath. On success
  /// the caller just reads the remembered key; on cancel/fail the password field is still here.
  Future<void> _tryBiometric() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final ok = await BiometricService.instance.authenticate(reason: 'Unlock “${widget.folderName}”');
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context, const UnlockRequest(UnlockAction.biometric));
      return;
    }
    setState(() {
      _busy = false;
      _error = 'Fingerprint not recognised — enter your password instead.';
    });
  }

  void _submit() {
    if (_pw.text.isEmpty) {
      setState(() => _error = 'Enter the password.');
      return;
    }
    Navigator.pop(context, UnlockRequest(UnlockAction.password, _pw.text));
  }

  @override
  Widget build(BuildContext context) {
    final isDark = MediaQuery.of(context).platformBrightness == Brightness.dark;
    return AeroDialog(
      title: const Text('Locked Folder'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Unlock “${widget.folderName}”.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight),
          ),
          if (widget.biometricAvailable) ...[
            const SizedBox(height: 12),
            CupertinoButton(
              padding: const EdgeInsets.symmetric(vertical: 12),
              color: AppleColors.systemBlue,
              borderRadius: BorderRadius.circular(12),
              onPressed: _busy ? null : _tryBiometric,
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(CupertinoIcons.lock_shield_fill, size: 22, color: CupertinoColors.white),
                  SizedBox(width: 8),
                  Text('Use Fingerprint',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: CupertinoColors.white)),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Text(
              'or enter the password',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight),
            ),
            const SizedBox(height: 4),
          ],
          AeroDialogField(controller: _pw, placeholder: 'Password', error: _error, onSubmitted: _submit),
          CupertinoButton(
            padding: EdgeInsets.zero,
            onPressed: () => Navigator.pop(context, const UnlockRequest(UnlockAction.recovery)),
            child: const Text('Forgot password? Use recovery code', style: TextStyle(fontSize: 13)),
          ),
        ],
      ),
      actions: [
        AeroDialogAction(child: const Text('Cancel'), onPressed: () => Navigator.pop(context)),
        AeroDialogAction(child: const Text('Unlock'), isDefaultAction: true, onPressed: _submit),
      ],
    );
  }
}

class _EnterRecoveryDialog extends StatefulWidget {
  const _EnterRecoveryDialog({this.initialError});
  final String? initialError;

  @override
  State<_EnterRecoveryDialog> createState() => _EnterRecoveryDialogState();
}

class _EnterRecoveryDialogState extends State<_EnterRecoveryDialog> {
  final _code = TextEditingController();
  late String? _error = widget.initialError;

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  void _submit() {
    if (_code.text.trim().isEmpty) {
      setState(() => _error = 'Enter your recovery code.');
      return;
    }
    Navigator.pop(context, _code.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AeroDialog(
      title: const Text('Recovery Code'),
      content: AeroDialogField(
        controller: _code,
        placeholder: 'XXXX-XXXX-XXXX-XXXX-XXXX-XXXX',
        error: _error,
        onSubmitted: _submit,
      ),
      actions: [
        AeroDialogAction(child: const Text('Cancel'), onPressed: () => Navigator.pop(context)),
        AeroDialogAction(child: const Text('Open'), isDefaultAction: true, onPressed: _submit),
      ],
    );
  }
}
