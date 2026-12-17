import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';

import '../../services/security/safe_vault_service.dart';
import '../../services/security/vault_crypto.dart';
import '../../theme/apple_theme.dart';

enum VaultRecoveryChoice { recovered, startOver }

/// Shows a new recovery code for the unlocked vault. It only counts once the user has confirmed
/// that it was saved. Returns false if they left it for later.
Future<bool> showNewRecoveryCode(BuildContext context) async {
  await SafeVaultService.instance.markRecoveryCodeOffered();
  if (!context.mounted) return false;
  return await showCupertinoDialog<bool>(context: context, builder: (_) => const _NewCodeDialog()) ?? false;
}

/// Asks for the recovery code. Null if canceled.
Future<VaultRecoveryChoice?> enterRecoveryCode(BuildContext context, {required bool canStartOver}) =>
    showCupertinoDialog<VaultRecoveryChoice>(
      context: context,
      builder: (_) => _EnterCodeDialog(canStartOver: canStartOver),
    );

const _codeStyle = TextStyle(fontFamily: 'monospace', fontSize: 17, fontWeight: FontWeight.w600);

Widget _errorText(String? error) => error == null
    ? const SizedBox(height: 8)
    : Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(error, style: const TextStyle(color: AppleColors.systemRed, fontSize: 12)),
      );

class _NewCodeDialog extends StatefulWidget {
  const _NewCodeDialog();

  @override
  State<_NewCodeDialog> createState() => _NewCodeDialogState();
}

class _NewCodeDialogState extends State<_NewCodeDialog> {
  final _code = RecoveryCode.generate();
  final _controller = TextEditingController();
  bool _confirming = false;
  bool _copied = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    final end = RecoveryCode.normalize(_controller.text);
    if (end != _code.substring(_code.length - 4)) {
      setState(() => _error = 'That does not match. Check the code you saved.');
      return;
    }
    setState(() => _busy = true);
    final ok = await SafeVaultService.instance.saveRecoveryCode(_code);
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context, true);
    } else {
      setState(() {
        _busy = false;
        _error = 'Could not set up the code. Check the free storage and try again.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_confirming) {
      return CupertinoAlertDialog(
        title: const Text('Confirm Recovery Code'),
        content: Column(
          children: [
            const SizedBox(height: 6),
            const Text('Type the last 4 characters of the code you saved.'),
            const SizedBox(height: 12),
            CupertinoTextField(
              controller: _controller,
              autofocus: true,
              maxLength: 4,
              textAlign: TextAlign.center,
              autocorrect: false,
              enableSuggestions: false,
              textCapitalization: TextCapitalization.characters,
              style: _codeStyle,
            ),
            _errorText(_error),
          ],
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: _busy ? null : () => setState(() => _confirming = false),
            child: const Text('Back'),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: _busy ? null : _confirm,
            child: const Text('Confirm'),
          ),
        ],
      );
    }
    return CupertinoAlertDialog(
      title: const Text('Save Your Recovery Code'),
      content: Column(
        children: [
          const SizedBox(height: 6),
          const Text(
            'This code opens your vault after reinstalling the app, or if you forget the PIN. '
            'Keep it somewhere outside this phone. It is shown only now.',
          ),
          const SizedBox(height: 14),
          Text(
            '${_code.substring(0, 14)}\n${_code.substring(15)}',
            textAlign: TextAlign.center,
            style: _codeStyle,
          ),
          const SizedBox(height: 12),
          const Text(
            'Without it, vault files are lost if the app is uninstalled or its data is cleared.',
            style: TextStyle(fontSize: 12),
          ),
        ],
      ),
      actions: [
        CupertinoDialogAction(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: _code));
            if (mounted) setState(() => _copied = true);
          },
          child: Text(_copied ? 'Copied' : 'Copy'),
        ),
        CupertinoDialogAction(
          isDefaultAction: true,
          onPressed: () => setState(() => _confirming = true),
          child: const Text('I Saved It'),
        ),
        CupertinoDialogAction(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Later'),
        ),
      ],
    );
  }
}

class _EnterCodeDialog extends StatefulWidget {
  const _EnterCodeDialog({required this.canStartOver});

  final bool canStartOver;

  @override
  State<_EnterCodeDialog> createState() => _EnterCodeDialogState();
}

class _EnterCodeDialogState extends State<_EnterCodeDialog> {
  final _controller = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (RecoveryCode.normalize(_controller.text).length != RecoveryCode.length) {
      setState(() => _error = 'The code has ${RecoveryCode.length} characters.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await SafeVaultService.instance.recoverWithCode(_controller.text);
    if (!mounted) return;
    if (result == VaultRecovery.opened) {
      Navigator.pop(context, VaultRecoveryChoice.recovered);
      return;
    }
    setState(() {
      _busy = false;
      _error = result == VaultRecovery.otherVault
          ? 'This code belongs to an earlier vault, not to this one.'
          : 'This code does not open the vault.';
    });
  }

  Future<void> _startOver() async {
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => CupertinoAlertDialog(
        title: const Text('Start a New Vault?'),
        content: const Text(
          'Files from your earlier vault stay locked, and you can no longer open them in the new vault, '
          'even if you find the code later.',
        ),
        actions: [
          CupertinoDialogAction(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Start New Vault'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) Navigator.pop(context, VaultRecoveryChoice.startOver);
  }

  @override
  Widget build(BuildContext context) {
    return CupertinoAlertDialog(
      title: const Text('Enter Recovery Code'),
      content: Column(
        children: [
          const SizedBox(height: 6),
          Text(
            widget.canStartOver
                ? 'This phone has a vault that needs your recovery code to open.'
                : 'Your recovery code opens the vault. You then choose a new PIN.',
          ),
          const SizedBox(height: 12),
          CupertinoTextField(
            controller: _controller,
            autofocus: true,
            minLines: 1,
            maxLines: 2,
            placeholder: 'XXXX-XXXX-XXXX-…',
            textAlign: TextAlign.center,
            autocorrect: false,
            enableSuggestions: false,
            textCapitalization: TextCapitalization.characters,
            style: _codeStyle,
          ),
          _errorText(_error),
        ],
      ),
      actions: [
        CupertinoDialogAction(
          isDefaultAction: true,
          onPressed: _busy ? null : _open,
          child: const Text('Open Vault'),
        ),
        if (widget.canStartOver)
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: _busy ? null : _startOver,
            child: const Text('I Lost the Code'),
          ),
        CupertinoDialogAction(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
