package com.alexmercerind.media_kit_video;

import android.app.Activity;
import android.graphics.Color;
import android.util.Log;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.ViewGroup;
import android.widget.FrameLayout;

/**
 * AeroFiles addition: MX Player / mpv-android style video output.
 * <p>
 * A black {@link FrameLayout} holding a {@link SurfaceView} is inserted behind the FlutterView
 * (which must run with a transparent background). libmpv renders straight into the SurfaceView, so
 * video frames go to the display compositor without passing through any Flutter texture. Flutter
 * only draws the player controls on top, leaving the video area transparent.
 */
public final class NativeVideoLayer implements SurfaceHolder.Callback {
    private static final String TAG = "NativeVideoLayer";

    /** Optional app-provided sink so these events land in the app's diagnostics log file. */
    public interface LogSink {
        void log(String message);
    }

    static volatile LogSink logSink;

    public static void setLogSink(LogSink sink) {
        logSink = sink;
    }

    static void log(String message) {
        Log.i(TAG, message);
        final LogSink sink = logSink;
        if (sink != null) {
            try {
                sink.log(message);
            } catch (Throwable ignored) {
            }
        }
    }

    private final Activity activity;
    private final VideoOutputManager videoOutputManager;
    private final FrameLayout container;
    private final SurfaceView surfaceView;

    // Player handles are native pointers and are often negative, so use a flag, not a sentinel.
    private long handle = 0;
    private boolean hasHandle = false;
    private boolean surfaceReady = false;
    private boolean hasDartRect = false;
    private int videoWidth = 0;
    private int videoHeight = 0;

    NativeVideoLayer(Activity activity, VideoOutputManager videoOutputManager) {
        this.activity = activity;
        this.videoOutputManager = videoOutputManager;
        container = new FrameLayout(activity);
        container.setBackgroundColor(Color.BLACK);
        container.setVisibility(View.GONE);
        container.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
            if (!hasDartRect && (r - l != or - ol || b - t != ob - ot)) {
                applyFallbackRect();
            }
        });
        surfaceView = new SurfaceView(activity);
        surfaceView.getHolder().addCallback(this);
        container.addView(surfaceView, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        final ViewGroup content = activity.findViewById(android.R.id.content);
        // Index 0: below the Flutter fragment container.
        content.addView(container, 0, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        log("Native video layer created (content children=" + content.getChildCount() + ")");
    }

    void attach(long handle) {
        if (hasHandle && this.handle != handle) {
            detach();
        }
        this.handle = handle;
        hasHandle = true;
        hasDartRect = false;
        container.setVisibility(View.VISIBLE);
        // Replaces the Video widget's wakelock while the player is on screen.
        container.setKeepScreenOn(true);
        log("attach handle=" + handle + " surfaceReady=" + surfaceReady);
        if (surfaceReady) {
            routeToSurface();
        }
    }

    /** Rect of the displayed video in physical pixels, relative to the activity content view. */
    void setRect(int left, int top, int width, int height) {
        if (width <= 0 || height <= 0) {
            return;
        }
        if (!hasDartRect) {
            log("Dart rect " + left + "," + top + " " + width + "x" + height);
        }
        hasDartRect = true;
        applyRect(left, top, width, height);
    }

    private void applyRect(int left, int top, int width, int height) {
        final FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) surfaceView.getLayoutParams();
        if (lp.leftMargin == left && lp.topMargin == top && lp.width == width && lp.height == height) {
            return;
        }
        lp.leftMargin = left;
        lp.topMargin = top;
        lp.width = width;
        lp.height = height;
        surfaceView.setLayoutParams(lp);
    }

    // Centered "fit to screen" until Flutter reports its own rect (fit / zoom / pan).
    private void applyFallbackRect() {
        final int cw = container.getWidth();
        final int ch = container.getHeight();
        if (cw <= 0 || ch <= 0 || videoWidth <= 0 || videoHeight <= 0) {
            return;
        }
        final double s = Math.min((double) cw / videoWidth, (double) ch / videoHeight);
        final int w = (int) Math.round(videoWidth * s);
        final int h = (int) Math.round(videoHeight * s);
        applyRect((cw - w) / 2, (ch - h) / 2, w, h);
    }

    void detach() {
        if (!hasHandle) {
            return;
        }
        log("detach handle=" + handle);
        final VideoOutput output = videoOutputManager.get(handle);
        if (output != null) {
            output.detachExternalSurface();
        }
        hasHandle = false;
        container.setKeepScreenOn(false);
        container.setVisibility(View.GONE);
    }

    void destroy() {
        detach();
        final ViewGroup parent = (ViewGroup) container.getParent();
        if (parent != null) {
            parent.removeView(container);
        }
    }

    private void routeToSurface() {
        final VideoOutput output = videoOutputManager.get(handle);
        if (output == null) {
            log("No VideoOutput for handle=" + handle);
            return;
        }
        output.attachExternalSurface(surfaceView.getHolder().getSurface(), (w, h) ->
                activity.runOnUiThread(() -> {
                    videoWidth = w;
                    videoHeight = h;
                    surfaceView.getHolder().setFixedSize(w, h);
                    if (!hasDartRect) {
                        applyFallbackRect();
                    }
                    log("SurfaceView buffer " + w + "x" + h);
                }));
    }

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        surfaceReady = true;
        log("surfaceCreated handle=" + handle);
        if (hasHandle) {
            routeToSurface();
        }
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        log("surfaceChanged " + width + "x" + height + " view=" + surfaceView.getWidth() + "x" + surfaceView.getHeight());
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        surfaceReady = false;
        log("surfaceDestroyed handle=" + handle);
        if (hasHandle) {
            final VideoOutput output = videoOutputManager.get(handle);
            if (output != null) {
                output.detachExternalSurface();
            }
        }
    }
}
