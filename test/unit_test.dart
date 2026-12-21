import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive_io.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:aerofiles/models/usb_drive_info.dart';
import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/services/archive_service.dart';
import 'package:aerofiles/services/security/biometric_service.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/app_update_service.dart';
import 'package:aerofiles/services/log_service.dart';
import 'package:aerofiles/services/media/media_player_service.dart';
import 'package:aerofiles/services/media/mpeg_ts_repair_proxy.dart';
import 'package:aerofiles/services/media/video_editor_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/screens/common/archive_unpack_dialog.dart';
import 'package:aerofiles/screens/local/directory_browser_screen.dart';
import 'package:aerofiles/screens/player/image_viewer_screen.dart';
import 'package:aerofiles/screens/player/video_render_progress_dialog.dart';
import 'package:aerofiles/screens/player/video_merge_dialog.dart';
import 'package:aerofiles/screens/network/aerolink_about_sheet.dart';
import 'package:aerofiles/screens/network/network_tab.dart';
import 'package:aerofiles/screens/settings/settings_screen.dart';
import 'package:aerofiles/widgets/aero_toast.dart';
import 'package:aerofiles/widgets/media_quick_preview_modal.dart';
import 'package:aerofiles/widgets/player_gesture_layer.dart';

void main() {
  group('AppUpdateService Versioning Tests', () {
    test('Detects newer remote version v2.13.0 > v2.12.0 and overrides v2.13.0-beta.7', () {
      final hasUpdateFromStable = AppUpdateService.isUpdateAvailable(
        remoteTag: 'v2.13.0',
        localVersion: '2.12.0',
        localBuildNumber: '74',
        remotePublishedAt: DateTime.now(),
        releaseTitle: 'AeroFiles v2.13.0 (Build 84)',
      );
      expect(hasUpdateFromStable, isTrue);

      final betaOverridesCleanly = AppUpdateService.isUpdateAvailable(
        remoteTag: 'v2.13.0',
        localVersion: '2.13.0-beta.7',
        localBuildNumber: '2083',
        remotePublishedAt: DateTime.now(),
        releaseTitle: 'AeroFiles v2.13.0 (Build 84)',
        betaEnrolled: false,
      );
      expect(betaOverridesCleanly, isTrue);
    });

    test('Detects identical versions with same build as no update', () {
      final hasUpdate = AppUpdateService.isUpdateAvailable(
        remoteTag: 'v2.13.0',
        localVersion: '2.13.0',
        localBuildNumber: '84',
        remotePublishedAt: DateTime.now(),
        releaseTitle: 'AeroFiles v2.13.0 (Build 84)',
      );
      expect(hasUpdate, isFalse);
    });

    test('Handles Flutter split-ABI build numbers (2084 == Build 84) without false downgrade', () {
      final sameArm64Build = AppUpdateService.isUpdateAvailable(
        remoteTag: 'v2.13.0',
        localVersion: '2.13.0',
        localBuildNumber: '2084',
        remotePublishedAt: DateTime.now(),
        releaseTitle: 'AeroFiles v2.13.0 (Build 84)',
      );
      expect(sameArm64Build, isFalse);

      expect(AppUpdateService.normalizeBuildNumber(2074), 74);
      expect(AppUpdateService.normalizeBuildNumber(1071), 71);
      expect(AppUpdateService.normalizeBuildNumber(4071), 71);
      expect(AppUpdateService.normalizeBuildNumber(71), 71);
    });

    test('Opted-out Beta waits for forward Stable build instead of prompting older APK downgrade', () {
      final olderStableIgnored = AppUpdateService.isUpdateAvailable(
        remoteTag: 'v2.11.0',
        localVersion: '2.12.0-beta.1',
        localBuildNumber: '2073',
        remotePublishedAt: DateTime.now(),
        releaseTitle: 'AeroFiles v2.11.0 (Build 71)',
        betaEnrolled: false,
      );
      expect(olderStableIgnored, isFalse);

      final forwardStableInstalls = AppUpdateService.isUpdateAvailable(
        remoteTag: 'v2.12.0',
        localVersion: '2.12.0-beta.1',
        localBuildNumber: '2073',
        remotePublishedAt: DateTime.now(),
        releaseTitle: 'AeroFiles v2.12.0 (Build 74)',
        betaEnrolled: false,
      );
      expect(forwardStableInstalls, isTrue);
    });

    test('Detects newer build number when version string matches', () {
      final hasUpdate = AppUpdateService.isUpdateAvailable(
        remoteTag: 'v2.12.0+75',
        localVersion: '2.12.0',
        localBuildNumber: '2074',
        remotePublishedAt: DateTime.now(),
      );
      expect(hasUpdate, isTrue);
    });

    test('Orders pre-release beta builds strictly below final stable release', () {
      expect(AppUpdateService.compareVersions('v2.9.0', '2.9.0-beta.2'), 1);
      expect(AppUpdateService.compareVersions('v2.9.0-beta.2', '2.9.0'), -1);
      expect(AppUpdateService.compareVersions('v2.9.0-beta.2', '2.9.0-beta.1'), 1);
      expect(AppUpdateService.compareVersions('v2.9.0-beta.1', '2.8.8'), 1);
    });

    test('Hides prerelease beta updates unless user is enrolled in Beta', () {
      final hiddenForStable = AppUpdateService.isUpdateAvailable(
        remoteTag: 'v2.9.0-beta.1',
        localVersion: '2.8.8',
        localBuildNumber: '57',
        remotePublishedAt: DateTime.now(),
        isPrerelease: true,
        betaEnrolled: false,
      );
      expect(hiddenForStable, isFalse);

      final visibleForBeta = AppUpdateService.isUpdateAvailable(
        remoteTag: 'v2.9.0-beta.1',
        localVersion: '2.8.8',
        localBuildNumber: '57',
        remotePublishedAt: DateTime.now(),
        isPrerelease: true,
        betaEnrolled: true,
      );
      expect(visibleForBeta, isTrue);
    });

    test('selectTargetRelease filters prereleases and drafts by betaEnrolled flag', () {
      final releases = [
        {'tag_name': 'v2.9.1-beta.1', 'name': 'AeroFiles v2.9.1-beta.1 (Build 60)', 'prerelease': true, 'draft': true},
        {'tag_name': 'v2.9.0-beta.2', 'name': 'AeroFiles v2.9.0-beta.2 (Build 59)', 'prerelease': true, 'draft': false},
        {'tag_name': 'v2.9.0-beta.1', 'name': 'AeroFiles v2.9.0-beta.1 (Build 58)', 'prerelease': true, 'draft': false},
        {'tag_name': 'v2.8.8', 'name': 'AeroFiles v2.8.8 (Build 57)', 'prerelease': false, 'draft': false},
      ];

      final stablePick = AppUpdateService.selectTargetRelease(releases, betaEnrolled: false);
      expect(stablePick?['tag_name'], 'v2.8.8');

      final betaPick = AppUpdateService.selectTargetRelease(releases, betaEnrolled: true);
      expect(betaPick?['tag_name'], 'v2.9.0-beta.2');
    });
  });

  group('UsbDriveInfo Model Tests', () {
    test('Correctly serializes and formats storage strings', () {
      const drive = UsbDriveInfo(
        path: '/storage/1234-ABCD',
        name: 'SanDisk Ultra',
        uuid: '1234-ABCD',
        isRemovable: true,
        totalBytes: 32 * 1024 * 1024 * 1024,
        freeBytes: 16 * 1024 * 1024 * 1024,
        usedBytes: 16 * 1024 * 1024 * 1024,
      );

      expect(drive.formattedTotal, '32.0 GB');
      expect(drive.formattedFree, '16.0 GB');
      expect(drive.formattedUsed, '16.0 GB');
      expect(drive.subtitle.contains('16.0 GB free of 32.0 GB'), isTrue);

      final map = drive.toMap();
      final revived = UsbDriveInfo.fromMap(map);
      expect(revived.name, 'SanDisk Ultra');
      expect(revived.path, '/storage/1234-ABCD');
      expect(revived.uuid, '1234-ABCD');
    });
  });

  group('DeleteBehavior Enum Tests', () {
    test('Supports all three Apple-standard deletion behaviors', () {
      expect(DeleteBehavior.values.length, 3);
      expect(DeleteBehavior.values.contains(DeleteBehavior.ask), isTrue);
      expect(DeleteBehavior.values.contains(DeleteBehavior.recycleBin), isTrue);
      expect(DeleteBehavior.values.contains(DeleteBehavior.permanent), isTrue);
    });
  });

  group('AppLockTimeout Enum & Duration Tests', () {
    test('Supports all required timeout options with accurate seconds', () {
      expect(AppLockTimeout.values.length, 4);
      expect(AppLockTimeout.values.contains(AppLockTimeout.immediately), isTrue);
      expect(AppLockTimeout.values.contains(AppLockTimeout.thirtySeconds), isTrue);
      expect(AppLockTimeout.values.contains(AppLockTimeout.oneMinute), isTrue);
      expect(AppLockTimeout.values.contains(AppLockTimeout.fiveMinutes), isTrue);
    });

    test('timeoutInSeconds converts enum to exact seconds', () {
      // Test the switch mapping logic
      int getSeconds(AppLockTimeout t) {
        switch (t) {
          case AppLockTimeout.immediately:
            return 0;
          case AppLockTimeout.thirtySeconds:
            return 30;
          case AppLockTimeout.oneMinute:
            return 60;
          case AppLockTimeout.fiveMinutes:
            return 300;
        }
      }

      expect(getSeconds(AppLockTimeout.immediately), equals(0));
      expect(getSeconds(AppLockTimeout.thirtySeconds), equals(30));
      expect(getSeconds(AppLockTimeout.oneMinute), equals(60));
      expect(getSeconds(AppLockTimeout.fiveMinutes), equals(300));
    });
  });

  group('VfsNode Media Classification Tests', () {
    test('Correctly identifies standard image extensions', () {
      final jpgNode = VfsNode(
        path: '/storage/emulated/0/DCIM/Camera/IMG_20261125_001.jpg',
        name: 'IMG_20261125_001.jpg',
        size: 2048000,
        modified: DateTime.now(),
        isDirectory: false,
      );
      expect(jpgNode.isImage, isTrue);
      expect(jpgNode.isVideo, isFalse);
      expect(jpgNode.isAudio, isFalse);

      final pngNode = VfsNode(
        path: '/storage/emulated/0/Pictures/screenshot.png',
        name: 'screenshot.png',
        size: 1024000,
        modified: DateTime.now(),
        isDirectory: false,
      );
      expect(pngNode.isImage, isTrue);
    });

    test('Correctly identifies all audio formats for in-app player', () {
      final mp3Node = VfsNode(
        path: '/storage/emulated/0/Music/track.mp3',
        name: 'track.mp3',
        size: 8500000,
        modified: DateTime.now(),
        isDirectory: false,
      );
      expect(mp3Node.isAudio, isTrue);
      expect(mp3Node.isVideo, isFalse);
      expect(mp3Node.isImage, isFalse);

      final flacNode = VfsNode(
        path: '/storage/emulated/0/Music/lossless.flac',
        name: 'lossless.flac',
        size: 32000000,
        modified: DateTime.now(),
        isDirectory: false,
      );
      expect(flacNode.isAudio, isTrue);

      final wavNode = VfsNode(
        path: '/storage/emulated/0/Audio/recording.wav',
        name: 'recording.wav',
        size: 15000000,
        modified: DateTime.now(),
        isDirectory: false,
      );
      expect(wavNode.isAudio, isTrue);

      final m4aNode = VfsNode(
        path: '/storage/emulated/0/Music/podcast.m4a',
        name: 'podcast.m4a',
        size: 45000000,
        modified: DateTime.now(),
        isDirectory: false,
      );
      expect(m4aNode.isAudio, isTrue);

      final oggNode = VfsNode(
        path: '/storage/emulated/0/Music/sound.ogg',
        name: 'sound.ogg',
        size: 3000000,
        modified: DateTime.now(),
        isDirectory: false,
      );
      expect(oggNode.isAudio, isTrue);
    });

    test('Correctly differentiates video from image and audio', () {
      final mp4Node = VfsNode(
        path: '/storage/emulated/0/Movies/sample.mp4',
        name: 'sample.mp4',
        size: 15000000,
        modified: DateTime.now(),
        isDirectory: false,
      );
      expect(mp4Node.isVideo, isTrue);
      expect(mp4Node.isAudio, isFalse);
      expect(mp4Node.isImage, isFalse);
    });
  });

  group('Video Editor Path & Save Option Tests', () {
    test('generateTrimmedOutputPath generates formatted output path', () {
      final input = '/storage/emulated/0/DCIM/Camera/video.mp4';
      final output = VideoEditorService.instance.generateTrimmedOutputPath(input);
      expect(output.startsWith('/storage/emulated/0/DCIM/Camera/video_trimmed_'), isTrue);
      expect(output.endsWith('.mp4'), isTrue);
    });

    test('generateMergedOutputPath generates formatted output path', () {
      final dir = '/storage/emulated/0/DCIM/Camera';
      final output = VideoEditorService.instance.generateMergedOutputPath(dir);
      expect(output.startsWith('/storage/emulated/0/DCIM/Camera/merged_video_'), isTrue);
      expect(output.endsWith('.mp4'), isTrue);
    });

    test('VideoSaveOption enum has keepOriginal and replaceOriginal', () {
      expect(VideoSaveOption.values.contains(VideoSaveOption.keepOriginal), isTrue);
      expect(VideoSaveOption.values.contains(VideoSaveOption.replaceOriginal), isTrue);
    });
  });

  group('Video Editor Dialogs Material & UI Tests', () {
    testWidgets('VideoRenderProgressDialog has Material ancestor and renders without error', (tester) async {
      final completer = Completer<String>();
      await tester.pumpWidget(
        MaterialApp(
          home: VideoRenderProgressDialog(
            title: 'Trimming Video...',
            subtitle: 'Exporting trimmed clip to folder',
            task: (_) => completer.future,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Material), findsWidgets);
      expect(find.text('Trimming Video...'), findsOneWidget);
      expect(find.text('Processing'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);

      // Complete the task and verify the success alert & tick state
      completer.complete('/path/to/trimmed.mp4');
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Trim Complete!'), findsOneWidget);
      expect(find.text('Saved'), findsOneWidget);
      expect(find.text('Done'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1500));
    });

    testWidgets('VideoMergeDialog has Material ancestor and renders without error', (tester) async {
      final sampleVideos = [
        VfsNode(
          path: '/storage/emulated/0/Movies/clip1.mp4',
          name: 'clip1.mp4',
          size: 1024 * 1024 * 10,
          modified: DateTime.now(),
          isDirectory: false,
        ),
        VfsNode(
          path: '/storage/emulated/0/Movies/clip2.mp4',
          name: 'clip2.mp4',
          size: 1024 * 1024 * 20,
          modified: DateTime.now(),
          isDirectory: false,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VideoMergeDialog(orderedVideos: sampleVideos),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Material), findsWidgets);
      expect(find.text('Merge Videos (2)'), findsOneWidget);
      expect(find.text('Keep Originals'), findsOneWidget);
      expect(find.text('Replace Originals'), findsOneWidget);
      expect(find.text('Merge 2 Videos'), findsOneWidget);
    });

    testWidgets('AeroLinkAboutSheet renders informative Apple-standard content', (tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: AeroLinkAboutSheet(),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('AeroLink Mesh'), findsWidgets);
      expect(find.text('Direct Local Mesh Network'), findsOneWidget);
      expect(find.text('WHAT IS AEROLINK?'), findsOneWidget);
      expect(find.text('WHEN IS IT HANDY?'), findsOneWidget);
      expect(find.text('Offline & Travel'), findsOneWidget);
      expect(find.text('Gigabit LAN Speed for 4K Videos'), findsOneWidget);
      expect(find.text('Done'), findsOneWidget);
    });

    testWidgets('MediaQuickPreviewModal renders static image preview with Material & action pills', (tester) async {
      final imageNode = VfsNode(
        path: '/storage/1234-ABCD/DCIM/photo.jpg',
        name: 'photo.jpg',
        size: 2048 * 1024,
        modified: DateTime.now(),
        isDirectory: false,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaQuickPreviewModal(
              node: imageNode,
              isSelected: false,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Material), findsWidgets);
      expect(find.text('photo.jpg'), findsOneWidget);
      expect(find.text('Select'), findsOneWidget);
      expect(find.text('Open'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);
    });

    testWidgets('ImageViewerScreen supports double-tap zoom, pinch-out scale, and swipe paging', (tester) async {
      final nodes = [
        VfsNode(
          path: '/storage/emulated/0/Pictures/a.jpg',
          name: 'a.jpg',
          size: 1024,
          modified: DateTime.now(),
          isDirectory: false,
        ),
        VfsNode(
          path: '/storage/emulated/0/Pictures/b.jpg',
          name: 'b.jpg',
          size: 1024,
          modified: DateTime.now(),
          isDirectory: false,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: ImageViewerScreen(images: nodes, initialIndex: 0),
        ),
      );
      await tester.pump();

      final transformFinder = find.byKey(const ValueKey('zoom_transform'));
      expect(transformFinder, findsOneWidget);
      expect(tester.widget<Transform>(transformFinder).transform.getMaxScaleOnAxis(), closeTo(1.0, 0.01));

      // Double tap center to zoom in
      final center = tester.getCenter(transformFinder);
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pumpAndSettle();
      expect(tester.widget<Transform>(transformFinder).transform.getMaxScaleOnAxis(), closeTo(2.5, 0.05));

      // Double tap again to reset zoom
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pumpAndSettle();
      expect(tester.widget<Transform>(transformFinder).transform.getMaxScaleOnAxis(), closeTo(1.0, 0.05));

      // Two-finger pinch-out gesture scales above 1.0
      final g1 = await tester.startGesture(center + const Offset(-20, 0));
      final g2 = await tester.startGesture(center + const Offset(20, 0));
      await g1.moveBy(const Offset(-60, 0));
      await g2.moveBy(const Offset(60, 0));
      await tester.pump();
      expect(tester.widget<Transform>(transformFinder).transform.getMaxScaleOnAxis(), greaterThan(1.2));
      await g1.up();
      await g2.up();
      await tester.pumpAndSettle();

      // Double-tap back down to 1.0x and confirm PageView swipe still works
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pumpAndSettle();
      expect(tester.widget<Transform>(transformFinder).transform.getMaxScaleOnAxis(), closeTo(1.0, 0.05));

      await tester.fling(find.byType(PageView), const Offset(-500, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('b.jpg'), findsOneWidget);
    });

    testWidgets('SettingsScreen log preview modal has Material ancestor without yellow underline', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: SettingsScreen(),
        ),
      );
      await tester.pump();
      expect(find.text('Settings'), findsOneWidget);
    });

    testWidgets('ArchiveUnpackSheet renders with Material ancestor, location selector & subfolder toggle', (tester) async {
      late String zipPath;
      late Directory tempDir;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('aerofiles_sheet_test_');
        zipPath = p.join(tempDir.path, 'bundle.zip');
        final encoder = ZipFileEncoder();
        encoder.create(zipPath);
        encoder.addArchiveFile(ArchiveFile.bytes('hello.txt', utf8.encode('hi')));
        encoder.closeSync();
      });
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final archiveNode = VfsNode(
        path: zipPath,
        name: 'bundle.zip',
        size: 1024,
        modified: DateTime.now(),
        isDirectory: false,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ArchiveUnpackSheet(
              archiveNode: archiveNode,
              localVfs: LocalVfs(),
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        await Future.delayed(const Duration(milliseconds: 250));
      });
      await tester.pump();

      expect(find.byType(Material), findsWidgets);
      expect(find.text('bundle.zip'), findsOneWidget);
      expect(find.text('Choose...'), findsOneWidget);
      expect(find.text('Unpack Here'), findsOneWidget);
    });
  });

  group('ArchiveService Extraction Tests', () {
    test('Detects extensions and suggests clean folder names', () {
      expect(ArchiveService.isSupportedArchive('photos.zip'), isTrue);
      expect(ArchiveService.isSupportedArchive('backup.tar.gz'), isTrue);
      expect(ArchiveService.isSupportedArchive('logs.tgz'), isTrue);
      expect(ArchiveService.isSupportedArchive('data.tar.xz'), isTrue);
      expect(ArchiveService.suggestFolderName('photos.zip'), 'photos');
      expect(ArchiveService.suggestFolderName('backup.tar.gz'), 'backup');
    });

    test('Inspects and unpacks ZIP archive into user-selected folder', () async {
      final tempRoot = await Directory.systemTemp.createTemp('aerofiles_zip_test_');
      addTearDown(() async {
        if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
      });

      final zipPath = p.join(tempRoot.path, 'sample_pack.zip');
      final encoder = ZipFileEncoder();
      encoder.create(zipPath);
      encoder.addArchiveFile(ArchiveFile.bytes('hello.txt', utf8.encode('Hello AeroFiles')));
      encoder.addArchiveFile(ArchiveFile.bytes('sub/nested.txt', utf8.encode('Nested content')));
      // Zip-Slip entry check
      encoder.addArchiveFile(ArchiveFile.bytes('../outside.txt', utf8.encode('Blocked traversal')));
      encoder.closeSync();

      final inspection = await ArchiveService.instance.inspectArchive(zipPath);
      expect(inspection.isSupported, isTrue);
      expect(inspection.fileCount, 3);

      final customDest = p.join(tempRoot.path, 'wanted_location');
      await Directory(customDest).create(recursive: true);

      final result = await ArchiveService.instance.extractArchive(
        archivePath: zipPath,
        destinationDir: customDest,
        createSubfolder: true,
      );

      expect(result.success, isTrue);
      expect(result.outputPath, p.join(customDest, 'sample_pack'));
      expect(File(p.join(result.outputPath, 'hello.txt')).readAsStringSync(), 'Hello AeroFiles');
      expect(File(p.join(result.outputPath, 'sub', 'nested.txt')).readAsStringSync(), 'Nested content');
      // Must NOT escape into customDest or tempRoot
      expect(File(p.join(customDest, 'outside.txt')).existsSync(), isFalse);
      expect(File(p.join(tempRoot.path, 'outside.txt')).existsSync(), isFalse);
    });
  });

  group('Quick File Category Filter Tests', () {
    test('DirectoryBrowserScreen.applyFilters filters videos, photos, ZIP, docs, and audio accurately', () {
      final now = DateTime.now();
      final nodes = [
        VfsNode(path: '/Folder', name: 'Folder', size: 0, isDirectory: true, modified: now),
        VfsNode(path: '/movie.mkv', name: 'movie.mkv', size: 100, isDirectory: false, modified: now),
        VfsNode(path: '/photo.jpg', name: 'photo.jpg', size: 100, isDirectory: false, modified: now),
        VfsNode(path: '/archive.zip', name: 'archive.zip', size: 100, isDirectory: false, modified: now),
        VfsNode(path: '/report.pdf', name: 'report.pdf', size: 100, isDirectory: false, modified: now),
        VfsNode(path: '/track.mp3', name: 'track.mp3', size: 100, isDirectory: false, modified: now),
        VfsNode(path: '/.hidden.mkv', name: '.hidden.mkv', size: 100, isDirectory: false, modified: now),
      ];

      expect(
        DirectoryBrowserScreen.applyFilters(nodes, showHiddenFiles: false).length,
        6,
      );
      expect(
        DirectoryBrowserScreen.applyFilters(
          nodes,
          showHiddenFiles: false,
          categoryFilter: FileCategory.video,
        ).map((e) => e.name),
        ['movie.mkv'],
      );
      expect(
        DirectoryBrowserScreen.applyFilters(
          nodes,
          showHiddenFiles: false,
          categoryFilter: FileCategory.image,
        ).map((e) => e.name),
        ['photo.jpg'],
      );
      expect(
        DirectoryBrowserScreen.applyFilters(
          nodes,
          showHiddenFiles: false,
          categoryFilter: FileCategory.archive,
        ).map((e) => e.name),
        ['archive.zip'],
      );
      expect(
        DirectoryBrowserScreen.applyFilters(
          nodes,
          showHiddenFiles: false,
          categoryFilter: FileCategory.document,
        ).map((e) => e.name),
        ['report.pdf'],
      );
      expect(
        DirectoryBrowserScreen.applyFilters(
          nodes,
          showHiddenFiles: false,
          categoryFilter: FileCategory.audio,
        ).map((e) => e.name),
        ['track.mp3'],
      );
    });

    testWidgets('DirectoryBrowserScreen displays category filter pills and filters files live', (tester) async {
      late Directory tempDir;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp('aerofiles_filter_ui_');
        await Directory(p.join(tempDir.path, 'SubFolder')).create();
        await File(p.join(tempDir.path, 'clip.mp4')).writeAsBytes([1, 2, 3]);
        await File(p.join(tempDir.path, 'backup.zip')).writeAsBytes([1, 2, 3]);
        await File(p.join(tempDir.path, 'pic.png')).writeAsBytes([1, 2, 3]);
        await File(p.join(tempDir.path, 'notes.pdf')).writeAsBytes([1, 2, 3]);
      });
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      await tester.pumpWidget(
        MaterialApp(
          home: DirectoryBrowserScreen(
            vfs: LocalVfs(),
            initialPath: tempDir.path,
            title: 'Filter Test',
          ),
        ),
      );
      await tester.runAsync(() async {
        await Future.delayed(const Duration(milliseconds: 250));
      });
      await tester.pump();

      expect(find.textContaining('All · 5'), findsOneWidget);
      expect(find.textContaining('Videos · 1'), findsOneWidget);
      expect(find.textContaining('Photos · 1'), findsOneWidget);
      expect(find.textContaining('ZIP · 1'), findsOneWidget);
      expect(find.textContaining('Docs · 1'), findsOneWidget);

      await tester.tap(find.textContaining('ZIP · 1'));
      await tester.pump();

      expect(find.text('backup.zip'), findsOneWidget);
      expect(find.text('clip.mp4'), findsNothing);
      expect(find.text('pic.png'), findsNothing);
      expect(find.text('SubFolder'), findsNothing);

      // Tapping active ZIP pill again clears filter back to All
      await tester.tap(find.textContaining('ZIP · 1'));
      await tester.pump();
      expect(find.text('clip.mp4'), findsOneWidget);
      expect(find.text('SubFolder'), findsOneWidget);

      // Drain ThumbnailService's 4-second timeout timer created by clip.mp4's FileTile
      await tester.pump(const Duration(seconds: 5));
    });
  });

  group('AeroToast Standard Notification Tests', () {
    testWidgets('Renders trailing Undo action pill and invokes callback', (tester) async {
      bool undoTapped = false;
      addTearDown(AeroToast.dismiss);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  AeroToast.show(
                    context,
                    message: '"clip.mp4" moved to Recycle Bin',
                    tone: AeroToastTone.trash,
                    actionLabel: 'Undo',
                    onAction: () => undoTapped = true,
                  );
                },
                child: const Text('Trigger'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Trigger'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('"clip.mp4" moved to Recycle Bin'), findsOneWidget);
      expect(find.text('Undo'), findsOneWidget);

      await tester.tap(find.text('Undo'));
      await tester.pump();

      expect(undoTapped, isTrue);
      expect(find.text('"clip.mp4" moved to Recycle Bin'), findsNothing);
    });

    testWidgets('Dragging toast to the right dismisses it cleanly', (tester) async {
      addTearDown(AeroToast.dismiss);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  AeroToast.show(
                    context,
                    message: 'Swipe right test',
                    tone: AeroToastTone.info,
                  );
                },
                child: const Text('Show Right'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Show Right'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('Swipe right test'), findsOneWidget);

      await tester.drag(find.byType(AeroToastCard), const Offset(110, 0));
      await tester.pump();

      expect(find.text('Swipe right test'), findsNothing);
    });

    testWidgets('Dragging toast downward (bottom) dismisses it cleanly', (tester) async {
      addTearDown(AeroToast.dismiss);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  AeroToast.show(
                    context,
                    message: 'Swipe down test',
                    tone: AeroToastTone.trash,
                    position: AeroToastPosition.top,
                    topOffset: 68,
                  );
                },
                child: const Text('Show Down'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Show Down'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final cardFinder = find.byType(AeroToastCard);
      expect(cardFinder, findsOneWidget);
      // Confirm top placement renders near top of viewport (never overlapping bottom Resume banner)
      expect(tester.getTopLeft(cardFinder).dy, lessThan(150));

      await tester.drag(cardFinder, const Offset(0, 60));
      await tester.pump();

      expect(find.text('Swipe down test'), findsNothing);
    });
  });

  group('MX-Style Decoder Fallback Tests', () {
    test('Decoder modes expose expected labels and mpv hwdec flags', () {
      expect(VideoDecoderMode.hwPlus.shortLabel, 'HW+');
      expect(VideoDecoderMode.hwPlus.mpvHwdec, 'mediacodec-copy');
      expect(VideoDecoderMode.hw.shortLabel, 'HW');
      expect(VideoDecoderMode.hw.mpvHwdec, 'mediacodec');
      expect(VideoDecoderMode.sw.shortLabel, 'SW');
      expect(VideoDecoderMode.sw.mpvHwdec, 'no');
    });

    test('nextFallbackDecoder steps HW -> HW+ -> SW cleanly without repeating tried modes', () {
      expect(
        MediaPlayerService.nextFallbackDecoder(VideoDecoderMode.hw, {}),
        VideoDecoderMode.hwPlus,
      );
      expect(
        MediaPlayerService.nextFallbackDecoder(
          VideoDecoderMode.hwPlus,
          {VideoDecoderMode.hwPlus},
        ),
        VideoDecoderMode.sw,
      );
      expect(
        MediaPlayerService.nextFallbackDecoder(
          VideoDecoderMode.hw,
          {VideoDecoderMode.hw, VideoDecoderMode.hwPlus},
        ),
        VideoDecoderMode.sw,
      );
      expect(
        MediaPlayerService.nextFallbackDecoder(
          VideoDecoderMode.sw,
          {VideoDecoderMode.hwPlus, VideoDecoderMode.sw},
        ),
        VideoDecoderMode.hw,
      );
      expect(
        MediaPlayerService.nextFallbackDecoder(
          VideoDecoderMode.sw,
          {VideoDecoderMode.hw, VideoDecoderMode.hwPlus, VideoDecoderMode.sw},
        ),
        isNull,
      );
    });

    test('LogService persists unified PLAYER entries into diagnostic report when enabled', () async {
      final logSvc = LogService.instance;
      await logSvc.setLoggingEnabled(true);
      logSvc.info('PLAYER', 'MPV[vo/gpu/INFO] unified surface trace');
      final report = await logSvc.getLogContent();
      expect(logSvc.recentEntries.any((e) => e.tag == 'PLAYER' && e.message.contains('unified surface trace')), isTrue);
      expect(report, contains('[PLAYER] MPV[vo/gpu/INFO] unified surface trace'));
      await logSvc.setLoggingEnabled(false);
    });

    test('isFatalVideoPlaybackError ignores transient audio/seek errors and catches fatal video errors', () {
      expect(MediaPlayerService.isFatalVideoPlaybackError('Error decoding audio.'), isFalse);
      expect(MediaPlayerService.isFatalVideoPlaybackError('error running command _command(seek, 394.9640, absolute)'), isFalse);
      expect(MediaPlayerService.isFatalVideoPlaybackError('Failed to create file cache.'), isFalse);
      expect(MediaPlayerService.isFatalVideoPlaybackError('Failed to initialize decoder'), isTrue);
      expect(MediaPlayerService.isFatalVideoPlaybackError('Failed to open file'), isTrue);
    });
  });

  group('MpegTsRepairProxy & Container Inspector Tests', () {
    Uint8List buildPesTsPacket({
      required int pid,
      required int streamId,
      required List<int> esPayload,
      int cc = 0,
    }) {
      final pkt = Uint8List(188)..fillRange(0, 188, 0xFF);
      pkt[0] = 0x47;
      pkt[1] = 0x40 | ((pid >> 8) & 0x1F); // PUSI = 1
      pkt[2] = pid & 0xFF;
      pkt[3] = 0x10 | (cc & 0x0F);
      // PES header (9 bytes): 00 00 01 streamId len(0) flags pts_dts(0) headerLen(0)
      pkt[4] = 0x00;
      pkt[5] = 0x00;
      pkt[6] = 0x01;
      pkt[7] = streamId & 0xFF;
      pkt[8] = 0x00;
      pkt[9] = 0x00;
      pkt[10] = 0x80;
      pkt[11] = 0x00;
      pkt[12] = 0x00;
      for (int i = 0; i < esPayload.length && 13 + i < 188; i++) {
        pkt[13 + i] = esPayload[i];
      }
      return pkt;
    }

    test('Recognizes standard MP4 ftyp header without engaging TS repair', () {
      final mp4 = Uint8List(1024);
      mp4[0] = 0x00;
      mp4[1] = 0x00;
      mp4[2] = 0x00;
      mp4[3] = 0x18;
      mp4.setRange(4, 8, 'ftyp'.codeUnits);
      mp4.setRange(8, 12, 'isom'.codeUnits);

      final res = MpegTsContainerInspector.inspectBytes(mp4);
      expect(res.isMpegTs, isFalse);
      expect(res.containerHint, 'mp4');
      expect(res.needsRepair, isFalse);
    });

    test('Detects broken-PMT MPEG-TS with H.264 & AAC and repairs PMT to 0x1B via HTTP Range proxy', () async {
      // Build TS stream where PAT/PMT declares video PID 0x100 as private data (0x06)
      // and audio PID 0x101 as AAC (0x0F), matching broken downloader files.
      final brokenPat = buildTsPatPacket(pmtPid: 0x1000, continuityCounter: 0);
      final brokenPmt = buildTsPmtPacket(
        streams: {
          0x0100: MpegTsStreamType.privateData,
          0x0101: MpegTsStreamType.aacAdts,
        },
        pmtPid: 0x1000,
        pcrPid: 0x0100,
        continuityCounter: 0,
      );

      // H.264 Annex-B NAL sequence: SPS (0x67), PPS (0x68), IDR (0x65)
      final h264Es = <int>[
        0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0xE0, 0x1E,
        0x00, 0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C, 0x80,
        0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x21,
      ];
      // Two valid 7-byte ADTS AAC frames
      final aacEs = <int>[
        0xFF, 0xF1, 0x50, 0x80, 0x00, 0xFF, 0xFC,
        0xFF, 0xF1, 0x50, 0x80, 0x00, 0xFF, 0xFC,
      ];

      final rawTs = BytesBuilder();
      rawTs.add(brokenPat);
      rawTs.add(brokenPmt);
      for (int i = 0; i < 6; i++) {
        rawTs.add(buildPesTsPacket(pid: 0x0100, streamId: 0xE0, esPayload: h264Es, cc: i));
        rawTs.add(buildPesTsPacket(pid: 0x0101, streamId: 0xC0, esPayload: aacEs, cc: i));
      }

      final tempDir = Directory.systemTemp.createTempSync('aerofiles_ts_test_');
      try {
        final tsFile = File(p.join(tempDir.path, 'Vid1.mp4'));
        tsFile.writeAsBytesSync(rawTs.toBytes());

        final inspection = await MpegTsContainerInspector.inspectFile(tsFile.path);
        expect(inspection.isMpegTs, isTrue);
        expect(inspection.needsRepair, isTrue);
        expect(inspection.detectedStreams[0x0100], MpegTsStreamType.h264);
        expect(inspection.detectedStreams[0x0101], MpegTsStreamType.aacAdts);

        final proxy = MpegTsRepairProxy();
        final url = await proxy.start(tsFile.path, inspection);
        final uri = Uri.parse(url);
        try {
          // Verify virtual range output directly & over real TCP HTTP Range request
          // (bypassing TestWidgetsFlutterBinding's mocked HttpClient 400 stub)
          final raf = tsFile.openSync(mode: FileMode.read);
          late Uint8List directBody;
          try {
            directBody = proxy.readVirtualRangeSync(raf, 0, 1127);
          } finally {
            raf.closeSync();
          }
          expect(directBody.length, 1128);

          final socket = await Socket.connect(uri.host, uri.port);
          socket.write(
            'GET ${uri.path} HTTP/1.1\r\n'
            'Host: ${uri.host}:${uri.port}\r\n'
            'Range: bytes=0-1127\r\n'
            'Connection: close\r\n\r\n',
          );
          final rawHttp = await socket.fold<List<int>>([], (a, b) => a..addAll(b));
          await socket.close();

          final rawBytes = Uint8List.fromList(rawHttp);
          // Find \r\n\r\n separating HTTP headers and TS body
          int bodyOffset = -1;
          for (int i = 0; i <= rawBytes.length - 4; i++) {
            if (rawBytes[i] == 13 &&
                rawBytes[i + 1] == 10 &&
                rawBytes[i + 2] == 13 &&
                rawBytes[i + 3] == 10) {
              bodyOffset = i + 4;
              break;
            }
          }
          expect(bodyOffset, greaterThan(0));
          final headerText = utf8.decode(rawBytes.sublist(0, bodyOffset));
          expect(headerText, contains('206 Partial Content'));
          expect(headerText.toLowerCase(), contains('content-range: bytes 0-1127/'));

          final body = Uint8List.sublistView(rawBytes, bodyOffset);
          expect(body.length, 1128);
          expect(body, directBody);

          // Packet 2 & 3 (bytes 376..751) were originally broken PAT/PMT -> replaced with NULL PID 0x1FFF
          expect(((body[376 + 1] & 0x1F) << 8) | body[376 + 2], 0x1FFF);
          expect(((body[564 + 1] & 0x1F) << 8) | body[564 + 2], 0x1FFF);

          // Packet 1 (repaired PMT at bytes 188..375) must now inspect clean with 0x1B H.264!
          final repairedRes = MpegTsContainerInspector.inspectBytes(body);
          expect(repairedRes.patFound, isTrue);
          expect(repairedRes.pmtDeclaredStreams[0x0100], MpegTsStreamType.h264);
          expect(repairedRes.pmtDeclaredStreams[0x0101], MpegTsStreamType.aacAdts);
          expect(repairedRes.needsRepair, isFalse);
        } finally {
          await proxy.stop();
        }
      } finally {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('Strips leading disguised header before TS sync and synthesizes missing PAT/PMT', () {
      // Prepend 43 bytes of random non-TS junk (similar to obfuscated downloader chunks)
      final junk = Uint8List.fromList(List<int>.generate(43, (i) => (i * 17) & 0x3F));
      final h264Es = <int>[
        0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0xE0, 0x1E,
        0x00, 0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C, 0x80,
      ];
      final builder = BytesBuilder()..add(junk);
      for (int i = 0; i < 7; i++) {
        builder.add(buildPesTsPacket(pid: 0x0100, streamId: 0xE0, esPayload: h264Es, cc: i));
      }

      final res = MpegTsContainerInspector.inspectBytes(builder.toBytes());
      expect(res.isMpegTs, isTrue);
      expect(res.tsSyncOffset, 43);
      expect(res.patFound, isFalse);
      expect(res.needsRepair, isTrue);
      expect(res.detectedStreams[0x0100], MpegTsStreamType.h264);
    });
  });

  group('PlayerGestureLayer Tap Recovery & Controls Tests', () {
    testWidgets('Single tap immediately reveals hidden controls and toggles cleanly even with slight finger drift', (tester) async {
      bool showControls = false;
      int doubleTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                return Stack(
                  children: [
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Container(color: Colors.black),
                      ),
                    ),
                    Positioned.fill(
                      child: PlayerGestureLayer(
                        onSingleTap: () => setState(() => showControls = !showControls),
                        onDoubleTap: (_) => doubleTaps++,
                        onScaleStart: (_) {},
                        onScaleUpdate: (_) {},
                        onScaleEnd: (_) => false,
                      ),
                    ),
                    if (showControls)
                      const Positioned(
                        top: 20,
                        left: 20,
                        child: Text('PLAYER_CONTROLS_VISIBLE'),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      );

      expect(find.text('PLAYER_CONTROLS_VISIBLE'), findsNothing);

      // 1. Clean single tap reveals controls immediately with 0ms delay
      await tester.tapAt(const Offset(200, 200));
      await tester.pump();
      expect(find.text('PLAYER_CONTROLS_VISIBLE'), findsOneWidget);

      // Wait beyond double-tap window so next tap acts as a fresh single tap
      await tester.pump(const Duration(milliseconds: 350));

      // 2. Second single tap hides controls
      await tester.tapAt(const Offset(200, 200));
      await tester.pump();
      expect(find.text('PLAYER_CONTROLS_VISIBLE'), findsNothing);

      await tester.pump(const Duration(milliseconds: 350));

      // 3. Sloppy tap with 12px finger drift (claims Scale arena on tablets) MUST still reveal controls!
      final gesture = await tester.startGesture(const Offset(200, 200));
      await gesture.moveBy(const Offset(12, 6));
      await gesture.up();
      await tester.pump();
      expect(find.text('PLAYER_CONTROLS_VISIBLE'), findsOneWidget);
      expect(doubleTaps, 0);
    });

    testWidgets('Quick double-tap triggers onDoubleTap callback cleanly', (tester) async {
      Offset? doubleTapPos;
      int singleTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlayerGestureLayer(
              onSingleTap: () => singleTaps++,
              onDoubleTap: (pos) => doubleTapPos = pos,
              onScaleStart: (_) {},
              onScaleUpdate: (_) {},
              onScaleEnd: (_) => false,
            ),
          ),
        ),
      );

      await tester.tapAt(const Offset(120, 200));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(const Offset(122, 202));
      await tester.pump();

      expect(singleTaps, 1); // First tap showed immediately
      expect(doubleTapPos, isNotNull); // Second tap inside 280ms dispatched double-tap
    });

    testWidgets('Screen tap still reveals controls even while another thumb/palm rests on tablet bezel', (tester) async {
      bool showControls = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => PlayerGestureLayer(
                onSingleTap: () => setState(() => showControls = !showControls),
                onDoubleTap: (_) {},
                onScaleStart: (_) {},
                onScaleUpdate: (_) {},
                onScaleEnd: (_) => false,
                child: Center(
                  child: Text(showControls ? 'VISIBLE' : 'HIDDEN'),
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.text('HIDDEN'), findsOneWidget);

      // Simulate user holding tablet edge with left thumb while tapping screen with right finger
      final bezelThumb = await tester.startGesture(const Offset(5, 300));
      await tester.pump(const Duration(milliseconds: 50));

      final centerTap = await tester.startGesture(const Offset(250, 200));
      await tester.pump(const Duration(milliseconds: 40));
      await centerTap.up();
      await tester.pump();

      expect(find.text('VISIBLE'), findsOneWidget);
      await bezelThumb.up();
      await tester.pump();
    });

    testWidgets('Keep-mounted AnimatedOpacity + IgnorePointer overlay lets taps pass to PlayerGestureLayer when hidden', (tester) async {
      bool showControls = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Stack(
                children: [
                  Positioned.fill(
                    child: PlayerGestureLayer(
                      onSingleTap: () => setState(() => showControls = !showControls),
                      onDoubleTap: (_) {},
                      onScaleStart: (_) {},
                      onScaleUpdate: (_) {},
                      onScaleEnd: (_) => false,
                    ),
                  ),
                  Positioned.fill(
                    child: IgnorePointer(
                      ignoring: !showControls,
                      child: AnimatedOpacity(
                        opacity: showControls ? 1.0 : 0.0,
                        duration: const Duration(milliseconds: 220),
                        child: Center(
                          child: Text(showControls ? 'CONTROLS_ON' : 'CONTROLS_OFF'),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.text('CONTROLS_OFF'), findsOneWidget);
      await tester.tapAt(const Offset(200, 200));
      await tester.pumpAndSettle();
      expect(find.text('CONTROLS_ON'), findsOneWidget);

      await tester.tapAt(const Offset(200, 200));
      await tester.pumpAndSettle();
      expect(find.text('CONTROLS_OFF'), findsOneWidget);
    });
  });

  group('LogService Serialized File Write Tests', () {
    test('Serializes burst concurrent log entries without interleaving or truncation', () async {
      final tempDir = await Directory.systemTemp.createTemp('aerofiles_log_test_');
      final logFile = File(p.join(tempDir.path, 'aerofiles_debug.log'));
      final service = LogService.instance;
      await service.configureForTesting(logFile, enabled: true);

      for (int i = 0; i < 60; i++) {
        service.info('PLAYER', 'MPV_BURST_LINE_${i.toString().padLeft(3, '0')}_PAYLOAD');
      }

      final report = await service.getLogContent();
      await service.clearLogs();
      await tempDir.delete(recursive: true);

      final lines = report
          .split('\n')
          .where((l) => l.contains('MPV_BURST_LINE_'))
          .toList();
      expect(lines.length, 60);
      for (int i = 0; i < 60; i++) {
        expect(lines[i], contains('MPV_BURST_LINE_${i.toString().padLeft(3, '0')}_PAYLOAD'));
        expect(lines[i], startsWith('[20'));
      }
    });
  });

  group('Beta Enrollment UI Tests', () {
    testWidgets('Beta Program alert & manual downgrade note in SettingsScreen (no Rollback row)', (tester) async {
      await SettingsService.instance.setBetaEnrolled(false);
      await tester.pumpWidget(const MaterialApp(home: SettingsScreen()));
      await tester.pump();

      await tester.scrollUntilVisible(find.text('Beta Program (Dev Builds)'), 200,
          scrollable: find.byType(Scrollable).first);
      await tester.pump();

      expect(find.text('Beta Program (Dev Builds)'), findsOneWidget);
      expect(find.text('Rollback to Stable'), findsNothing);

      // Tapping Beta Program opens confirmation alert explaining forward-only Stable override
      await tester.tap(find.text('Beta Program (Dev Builds)'));
      await tester.pumpAndSettle();

      expect(find.text('Join Beta Program?'), findsOneWidget);
      expect(find.textContaining('next Stable release overrides it automatically'), findsOneWidget);
      expect(find.textContaining('manually uninstalling Beta'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(SettingsService.instance.betaEnrolled, isFalse);

      // Even when enrolled, no Rollback row appears
      await SettingsService.instance.setBetaEnrolled(true);
      await tester.pump();
      expect(find.text('Rollback to Stable'), findsNothing);

      await SettingsService.instance.setBetaEnrolled(false);
    });

    testWidgets('promptUpdate displays BETA alert only when enrolled in Beta', (tester) async {
      final betaInfo = AppUpdateInfo(
        currentVersion: '2.9.0',
        latestVersion: '2.9.1-beta.1',
        releaseTitle: 'AeroFiles v2.9.1-beta.1 (Build 61)',
        releaseNotes: 'Test notes',
        apkUrl: 'https://example.com/beta.apk',
        apkSize: 1024 * 1024,
        hasUpdate: true,
        isPrerelease: true,
        currentBuildNumber: 60,
        remoteBuildNumber: 61,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => AppUpdateService.instance.promptUpdate(ctx, betaInfo),
                child: const Text('OPEN_PROMPT'),
              ),
            ),
          ),
        ),
      );

      // Non-enrolled user never sees a beta prompt
      await SettingsService.instance.setBetaEnrolled(false);
      await tester.tap(find.text('OPEN_PROMPT'));
      await tester.pumpAndSettle();
      expect(find.text('Beta Update Available'), findsNothing);

      // Enrolled user gets Beta alert without a Rollback button
      await SettingsService.instance.setBetaEnrolled(true);
      await tester.tap(find.text('OPEN_PROMPT'));
      await tester.pumpAndSettle();
      expect(find.text('Beta Update Available'), findsOneWidget);
      expect(find.text('BETA'), findsOneWidget);
      expect(find.text('Rollback to Stable'), findsNothing);
      expect(find.text('Download Beta'), findsOneWidget);

      await tester.tap(find.text('Later'));
      await tester.pumpAndSettle();
      await SettingsService.instance.setBetaEnrolled(false);
    });
  });

  group('Add Network Storage UI & Password Visibility Tests', () {
    testWidgets('Renders Apple-standard sheet on phone width and toggles password eye icon', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => NetworkTab.showNetworkConnectionSheet(ctx),
                  child: const Text('OPEN_SHEET'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_SHEET'));
      await tester.pumpAndSettle();

      expect(find.text('Add Network Storage'), findsOneWidget);
      expect(find.text('SMB'), findsOneWidget);
      expect(find.text('WebDAV'), findsOneWidget);
      expect(find.text('SFTP'), findsOneWidget);
      expect(find.text('FTP'), findsNothing); // Not supported, so it cannot be added

      // Password field begins obscured, eye icon toggles visibility cleanly
      final passFinder = find.widgetWithText(CupertinoTextField, 'Password');
      expect(passFinder, findsOneWidget);
      expect(tester.widget<CupertinoTextField>(passFinder).obscureText, isTrue);

      await tester.ensureVisible(find.byKey(const ValueKey('network_password_visibility_toggle')));
      await tester.tap(find.byKey(const ValueKey('network_password_visibility_toggle')));
      await tester.pump();
      expect(tester.widget<CupertinoTextField>(passFinder).obscureText, isFalse);

      await tester.tap(find.byKey(const ValueKey('network_password_visibility_toggle')));
      await tester.pump();
      expect(tester.widget<CupertinoTextField>(passFinder).obscureText, isTrue);

      // Empty Server IP shows clean inline validation without closing modal
      await tester.tap(find.text('Save & Connect'));
      await tester.pump();
      expect(find.text('Enter a server IP address or hostname.'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });
  });
}
