/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 * <p>
 * Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */
package com.alexmercerind.media_kit_video;

import android.graphics.SurfaceTexture;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.Surface;

import java.lang.reflect.Method;
import java.util.HashSet;
import java.util.Locale;
import java.util.Objects;

import io.flutter.view.TextureRegistry;

/**
 * AeroFiles patch (vendored from media_kit_video 2.0.1).
 * <p>
 * Upstream 2.0.1 renders through {@code TextureRegistry.createSurfaceProducer()}, which on
 * Flutter 3.44 / API >= 29 is always an {@code ImageReaderSurfaceProducer}: libmpv's EGL output is
 * queued into PRIVATE {@code AHardwareBuffer}s that the Flutter raster thread imports as EGLImages
 * after {@code SyncFence.awaitForever()}. On the Skia/OpenGL backend with Adreno drivers this path
 * stalls or poisons the raster thread's GL context, so the whole FlutterView (video + every Flutter
 * widget drawn over it) goes black while mpv/audio keep running.
 * <p>
 * This version uses the classic {@link SurfaceTexture} external-OES texture (what media_kit 1.x
 * shipped for years): mpv draws into {@code new Surface(surfaceTexture)} and Flutter consumes it with
 * {@code updateTexImage()} — no AHardwareBuffer import and no blocking fence wait on the raster
 * thread.
 */
public class VideoOutput {
    private static final String TAG = "VideoOutput";
    private static final Method newGlobalObjectRef;
    private static final Method deleteGlobalObjectRef;
    private static final HashSet<Long> deletedGlobalObjectRefs = new HashSet<>();
    private static final Handler handler = new Handler(Looper.getMainLooper());

    static {
        try {
            // com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper is part of package:media_kit_libs_android_video & package:media_kit_libs_android_audio packages.
            // Use reflection to invoke methods of com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper.
            Class<?> mediaKitAndroidHelperClass = Class.forName("com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper");
            newGlobalObjectRef = mediaKitAndroidHelperClass.getDeclaredMethod("newGlobalObjectRef", Object.class);
            deleteGlobalObjectRef = mediaKitAndroidHelperClass.getDeclaredMethod("deleteGlobalObjectRef", long.class);
            newGlobalObjectRef.setAccessible(true);
            deleteGlobalObjectRef.setAccessible(true);
        } catch (Throwable e) {
            Log.i("media_kit", "package:media_kit_libs_android_video missing. Make sure you have added it to pubspec.yaml.");
            throw new RuntimeException("Failed to initialize com.alexmercerind.media_kit_video.VideoOutput.");
        }
    }

    private final long id;
    private long wid = 0;
    private int width = 0;
    private int height = 0;
    private Surface surface;
    private boolean disposed = false;

    // Native SurfaceView surface (NativeVideoLayer). While attached, mpv renders straight to the
    // display layer and Flutter's texture compositing is bypassed entirely.
    private Surface externalSurface;
    private long externalWid = 0;
    private ExternalSizeListener externalSizeListener;

    public interface ExternalSizeListener {
        void onVideoSize(int width, int height);
    }

    private final TextureUpdateCallback textureUpdateCallback;

    private final TextureRegistry.SurfaceTextureEntry surfaceTextureEntry;

    private final Object lock = new Object();

    VideoOutput(TextureRegistry textureRegistryReference, TextureUpdateCallback textureUpdateCallback) {
        this.textureUpdateCallback = textureUpdateCallback;

        surfaceTextureEntry = textureRegistryReference.createSurfaceTexture();
        id = surfaceTextureEntry.id();
        Log.i(TAG, String.format(Locale.ENGLISH, "SurfaceTexture output created: id = %d", id));
    }

    public void dispose() {
        synchronized (lock) {
            if (disposed) {
                return;
            }
            disposed = true;
            releaseSurfaceLater(null, externalWid);
            externalSurface = null;
            externalWid = 0;
            externalSizeListener = null;
            // Detach mpv from the surface before the backing SurfaceTexture is released.
            textureUpdateCallback.onTextureUpdate(id, 0, width, height);
            releaseSurfaceLater(surface, wid);
            surface = null;
            wid = 0;
            final TextureRegistry.SurfaceTextureEntry entry = surfaceTextureEntry;
            handler.postDelayed(() -> {
                try {
                    entry.release();
                } catch (Throwable e) {
                    Log.e(TAG, "dispose", e);
                }
            }, 5000);
        }
    }

    public void setSurfaceSize(int width, int height) {
        synchronized (lock) {
            if (disposed || width <= 0 || height <= 0) {
                return;
            }
            if (externalSurface != null) {
                if (this.width == width && this.height == height) {
                    return;
                }
                this.width = width;
                this.height = height;
                if (externalSizeListener != null) {
                    externalSizeListener.onVideoSize(width, height);
                }
                sendExternalWid();
                return;
            }
            if (surface != null && this.width == width && this.height == height) {
                return;
            }
            try {
                final Surface previousSurface = surface;
                final long previousWid = wid;

                this.width = width;
                this.height = height;
                final SurfaceTexture surfaceTexture = surfaceTextureEntry.surfaceTexture();
                surfaceTexture.setDefaultBufferSize(width, height);
                surface = new Surface(surfaceTexture);
                wid = newGlobalObjectRef(surface);

                // Dart side switches mpv to vo=null, then re-attaches to the new wid.
                textureUpdateCallback.onTextureUpdate(id, wid, width, height);

                releaseSurfaceLater(previousSurface, previousWid);
            } catch (Throwable e) {
                Log.e(TAG, "setSurfaceSize", e);
            }
        }
    }

    public int getWidth() {
        synchronized (lock) {
            return width;
        }
    }

    public int getHeight() {
        synchronized (lock) {
            return height;
        }
    }

    /** Routes mpv output to a native SurfaceView surface. Must be called on the main thread. */
    public void attachExternalSurface(Surface external, ExternalSizeListener sizeListener) {
        synchronized (lock) {
            if (disposed || external == null) {
                return;
            }
            externalSurface = external;
            externalSizeListener = sizeListener;
            if (width > 0 && height > 0) {
                if (sizeListener != null) {
                    sizeListener.onVideoSize(width, height);
                }
                sendExternalWid();
            } else {
                // Video size unknown yet: setSurfaceSize() routes mpv here once it is known, so mpv
                // never configures a 1x1 window.
                NativeVideoLayer.log("External surface attached; waiting for video size");
            }
        }
    }

    /** Switches mpv back to the (hidden) texture surface before the native surface goes away. */
    public void detachExternalSurface() {
        synchronized (lock) {
            if (externalSurface == null) {
                return;
            }
            final long oldWid = externalWid;
            externalSurface = null;
            externalWid = 0;
            externalSizeListener = null;
            if (!disposed) {
                NativeVideoLayer.log("mpv -> hidden texture surface wid=" + wid + " (native surface detached)");
                textureUpdateCallback.onTextureUpdate(id, wid, Math.max(width, 1), Math.max(height, 1));
            }
            releaseSurfaceLater(null, oldWid);
        }
    }

    // A fresh global ref gives Dart a new wid value, which re-applies android-surface-size + vo.
    private void sendExternalWid() {
        final long oldWid = externalWid;
        externalWid = newGlobalObjectRef(externalSurface);
        NativeVideoLayer.log("mpv -> native SurfaceView wid=" + externalWid + " size=" + width + "x" + height);
        textureUpdateCallback.onTextureUpdate(id, externalWid, Math.max(width, 1), Math.max(height, 1));
        releaseSurfaceLater(null, oldWid);
    }

    // mpv may still be presenting into the previous Surface until it has processed the vo/wid switch.
    private static void releaseSurfaceLater(Surface surface, long wid) {
        if (surface == null && wid == 0) {
            return;
        }
        handler.postDelayed(() -> {
            if (wid != 0) {
                deleteGlobalObjectRef(wid);
            }
            if (surface != null) {
                try {
                    surface.release();
                } catch (Throwable e) {
                    Log.e(TAG, "releaseSurfaceLater", e);
                }
            }
        }, 5000);
    }

    private static long newGlobalObjectRef(Object object) {
        Log.i(TAG, String.format(Locale.ENGLISH, "newGlobalRef: object = %s", object));
        try {
            return (long) Objects.requireNonNull(newGlobalObjectRef.invoke(null, object));
        } catch (Throwable e) {
            Log.e(TAG, "newGlobalRef", e);
            return 0;
        }
    }

    private static void deleteGlobalObjectRef(long ref) {
        if (deletedGlobalObjectRefs.contains(ref)) {
            Log.i(TAG, String.format(Locale.ENGLISH, "deleteGlobalObjectRef: ref = %d ALREADY DELETED", ref));
            return;
        }
        if (deletedGlobalObjectRefs.size() > 100) {
            deletedGlobalObjectRefs.clear();
        }
        deletedGlobalObjectRefs.add(ref);
        Log.i(TAG, String.format(Locale.ENGLISH, "deleteGlobalObjectRef: ref = %d", ref));
        try {
            deleteGlobalObjectRef.invoke(null, ref);
        } catch (Throwable e) {
            Log.e(TAG, "deleteGlobalObjectRef", e);
        }
    }
}
