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
final class NativeVideoLayer implements SurfaceHolder.Callback {
    private static final String TAG = "NativeVideoLayer";

    private final Activity activity;
    private final VideoOutputManager videoOutputManager;
    private final FrameLayout container;
    private final SurfaceView surfaceView;

    private long handle = -1;
    private boolean surfaceReady = false;

    NativeVideoLayer(Activity activity, VideoOutputManager videoOutputManager) {
        this.activity = activity;
        this.videoOutputManager = videoOutputManager;
        container = new FrameLayout(activity);
        container.setBackgroundColor(Color.BLACK);
        container.setVisibility(View.GONE);
        surfaceView = new SurfaceView(activity);
        surfaceView.getHolder().addCallback(this);
        container.addView(surfaceView, new FrameLayout.LayoutParams(1, 1));
        final ViewGroup content = activity.findViewById(android.R.id.content);
        // Index 0: below the Flutter fragment container.
        content.addView(container, 0, new ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
    }

    void attach(long handle) {
        Log.i(TAG, "attach handle=" + handle);
        if (this.handle != handle) {
            detach();
        }
        this.handle = handle;
        container.setVisibility(View.VISIBLE);
        // Replaces the Video widget's wakelock while the player is on screen.
        container.setKeepScreenOn(true);
        if (surfaceReady) {
            routeToSurface();
        }
    }

    /** Rect of the displayed video in physical pixels, relative to the activity content view. */
    void setRect(int left, int top, int width, int height) {
        final FrameLayout.LayoutParams lp = (FrameLayout.LayoutParams) surfaceView.getLayoutParams();
        if (lp.leftMargin == left && lp.topMargin == top && lp.width == width && lp.height == height) {
            return;
        }
        lp.leftMargin = left;
        lp.topMargin = top;
        lp.width = Math.max(width, 1);
        lp.height = Math.max(height, 1);
        surfaceView.setLayoutParams(lp);
    }

    void detach() {
        if (handle < 0) {
            return;
        }
        Log.i(TAG, "detach handle=" + handle);
        final VideoOutput output = videoOutputManager.get(handle);
        if (output != null) {
            output.detachExternalSurface();
        }
        handle = -1;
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
            Log.w(TAG, "No VideoOutput for handle=" + handle);
            return;
        }
        output.attachExternalSurface(surfaceView.getHolder().getSurface(), (w, h) ->
                activity.runOnUiThread(() -> surfaceView.getHolder().setFixedSize(w, h)));
    }

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        Log.i(TAG, "surfaceCreated handle=" + handle);
        surfaceReady = true;
        if (handle >= 0) {
            routeToSurface();
        }
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        Log.i(TAG, "surfaceChanged " + width + "x" + height);
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        Log.i(TAG, "surfaceDestroyed handle=" + handle);
        surfaceReady = false;
        if (handle >= 0) {
            final VideoOutput output = videoOutputManager.get(handle);
            if (output != null) {
                output.detachExternalSurface();
            }
        }
    }
}
