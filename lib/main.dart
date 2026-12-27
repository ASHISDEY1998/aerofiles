import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'screens/home_shell.dart';
import 'screens/transfer/transfer_progress_screen.dart';
import 'services/background_transfer_service.dart';
import 'services/log_service.dart';
import 'services/quick_access_service.dart';
import 'services/network/server_route.dart';
import 'screens/player/mini_player.dart';
import 'services/security/biometric_service.dart';
import 'services/network/trusted_certificates.dart';
import 'services/security/safe_vault_service.dart';
import 'services/settings_service.dart';
import 'services/transfer_manager_service.dart';
import 'services/usb_service.dart';
import 'services/web/browser_store.dart';
import 'services/web/download_service.dart';
import 'theme/apple_theme.dart';
import 'widgets/app_lock_overlay.dart';
import 'widgets/transfer_progress_bubble.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  HttpOverrides.global = TrustedCertificates();

  // Initialize diagnostics logging
  await LogService.instance.init();

  // Initialize biometric & app lock service
  await BiometricService.instance.init();

  // Initialize safe vault service
  await SafeVaultService.instance.init();

  // Global uncaught error hooks
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    LogService.instance.error('FLUTTER', details.exceptionAsString(), details.exception, details.stack);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    LogService.instance.error('PLATFORM', error.toString(), error, stack);
    return false;
  };

  // Initialize universal video engine (libmpv)
  MediaKit.ensureInitialized();

  // Initialize persistent user settings
  await SettingsService.instance.init();

  await QuickAccessService.instance.init();
  ServerRoute.watchApp();

  // Initialize USB & external storage service
  await UsbService.instance.init();

  BrowserStore.connectDownloads();
  await BrowserStore.loadSettings();
  // Downloads the app was closed on carry on without opening the browser
  if (SettingsService.instance.browserEnabled) unawaited(DownloadService.instance.load());

  BackgroundTransferService.init(
    onOpenTransfers: () {
      final navigator = AeroFilesApp.navigatorKey.currentState;
      if (navigator != null && TransferManagerService.instance.tasks.value.isNotEmpty) {
        TransferProgressScreen.open(navigator);
      }
    },
    // Reopening the app should start from the home screen, not from an old player page
    onScreenClosed: () =>
        AeroFilesApp.navigatorKey.currentState?.popUntil((route) => route.isFirst),
  );

  TransferManagerService.instance.isTransferring.addListener(() {
    if (TransferManagerService.instance.isTransferring.value) {
      BackgroundTransferService.askBatteryUnrestrictedOnce();
    }
  });

  runApp(const AeroFilesApp());
}

class AeroFilesApp extends StatelessWidget {
  static final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  const AeroFilesApp({super.key});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: SettingsService.instance,
      builder: (context, _) {
        final mode = SettingsService.instance.themeMode;
        final isDark = mode == ThemeMode.dark ||
            (mode == ThemeMode.system &&
                WidgetsBinding.instance.platformDispatcher.platformBrightness == Brightness.dark);

        SystemChrome.setSystemUIOverlayStyle(
          SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
            statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
            systemNavigationBarColor: isDark ? AppleColors.darkCard : AppleColors.lightCard,
            systemNavigationBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
          ),
        );

        return MaterialApp(
          navigatorKey: AeroFilesApp.navigatorKey,
          title: 'AeroFiles',
          debugShowCheckedModeBanner: false,
          themeMode: mode,
          theme: AppleTheme.lightTheme,
          darkTheme: AppleTheme.darkTheme,
          home: const HomeShell(),
          builder: (context, child) => AppLockOverlay(
            child: TransferProgressOverlay(
              child: MiniPlayerHost(
                navigatorKey: AeroFilesApp.navigatorKey,
                child: child ?? const SizedBox.shrink(),
              ),
            ),
          ),
        );
      },
    );
  }
}
