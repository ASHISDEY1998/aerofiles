package com.aerofiles.app.aerofiles

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.os.storage.StorageManager
import android.os.storage.StorageVolume
import android.util.Log
import io.flutter.app.FlutterApplication
import java.io.File

object UsbMonitor {
    const val USB_CHANNEL_ID = "aerofiles_usb_storage_alerts"
    const val USB_NOTIFICATION_ID = 3001

    private var registered = false
    private var usbReceiver: BroadcastReceiver? = null
    private var storageVolumeCallback: Any? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private var lastNotifiedKey: String? = null
    private var onStateChangedListener: (() -> Unit)? = null

    fun setStateChangedListener(listener: (() -> Unit)?) {
        onStateChangedListener = listener
    }

    fun getExternalStorageVolumes(context: Context): List<Map<String, Any>> {
        val volumes = mutableListOf<Map<String, Any>>()
        try {
            val storageManager = context.getSystemService(Context.STORAGE_SERVICE) as? StorageManager
            if (storageManager != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                for (vol in storageManager.storageVolumes) {
                    val isRemovable = vol.isRemovable
                    val state = vol.state
                    if (state == Environment.MEDIA_MOUNTED || state == Environment.MEDIA_MOUNTED_READ_ONLY) {
                        var path: String? = null
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            path = vol.directory?.absolutePath
                        } else {
                            try {
                                val getPathMethod = vol.javaClass.getMethod("getPath")
                                path = getPathMethod.invoke(vol) as? String
                            } catch (_: Exception) {}
                        }
                        if (path == null) {
                            val uuid = vol.uuid
                            if (uuid != null) {
                                val candidate = File("/storage/$uuid")
                                if (candidate.exists() && candidate.canRead()) {
                                    path = candidate.absolutePath
                                }
                            }
                        }
                        if (path != null && path != "/storage/emulated/0" && !path.startsWith("/storage/emulated")) {
                            val file = File(path)
                            if (file.exists() && file.canRead()) {
                                val description = vol.getDescription(context) ?: "USB Drive"
                                var totalBytes = 0L
                                var freeBytes = 0L
                                try {
                                    val stat = StatFs(path)
                                    totalBytes = stat.blockCountLong * stat.blockSizeLong
                                    freeBytes = stat.availableBlocksLong * stat.blockSizeLong
                                } catch (_: Exception) {}

                                volumes.add(
                                    mapOf(
                                        "path" to path,
                                        "name" to description,
                                        "uuid" to (vol.uuid ?: "usb"),
                                        "isRemovable" to isRemovable,
                                        "totalBytes" to totalBytes,
                                        "freeBytes" to freeBytes,
                                        "usedBytes" to (totalBytes - freeBytes)
                                    )
                                )
                            }
                        }
                    }
                }
            }
        } catch (e: Exception) {
            Log.e("AeroFiles", "Error querying storage volumes", e)
        }

        try {
            val storageDir = File("/storage")
            if (storageDir.exists() && storageDir.isDirectory) {
                val children = storageDir.listFiles()
                if (children != null) {
                    for (child in children) {
                        val name = child.name
                        if (name != "emulated" && name != "self" && name != "knox" && child.isDirectory && child.canRead()) {
                            if (volumes.none { it["path"] == child.absolutePath }) {
                                var totalBytes = 0L
                                var freeBytes = 0L
                                try {
                                    val stat = StatFs(child.absolutePath)
                                    totalBytes = stat.blockCountLong * stat.blockSizeLong
                                    freeBytes = stat.availableBlocksLong * stat.blockSizeLong
                                } catch (_: Exception) {}

                                volumes.add(
                                    mapOf(
                                        "path" to child.absolutePath,
                                        "name" to (if (name.matches(Regex("^[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}$"))) "USB Drive ($name)" else "USB Drive"),
                                        "uuid" to name,
                                        "isRemovable" to true,
                                        "totalBytes" to totalBytes,
                                        "freeBytes" to freeBytes,
                                        "usedBytes" to (totalBytes - freeBytes)
                                    )
                                )
                            }
                        }
                    }
                }
            }
        } catch (_: Exception) {}

        return volumes
    }

    fun hasAttachedMassStorageHardware(context: Context): String? {
        try {
            val usbManager = context.getSystemService(Context.USB_SERVICE) as? UsbManager ?: return null
            for (device in usbManager.deviceList.values) {
                for (i in 0 until device.interfaceCount) {
                    if (device.getInterface(i).interfaceClass == UsbConstants.USB_CLASS_MASS_STORAGE) {
                        return device.productName ?: "USB Storage Device"
                    }
                }
            }
        } catch (_: Exception) {}
        return null
    }

    private fun createUsbNotificationChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                USB_CHANNEL_ID,
                "USB & OTG Storage Alerts",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Alerts in the notification shade when a USB drive or OTG storage is connected"
                setShowBadge(true)
                enableVibration(true)
            }
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            nm?.createNotificationChannel(channel)
        }
    }

    fun showUsbConnectedNotification(context: Context, path: String, name: String, alertUser: Boolean = true) {
        try {
            createUsbNotificationChannel(context)
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && !nm.areNotificationsEnabled()) {
                Log.w("AeroFiles", "Notifications are disabled for AeroFiles; skipping USB notification")
                return
            }

            val intent = Intent(context, MainActivity::class.java).apply {
                action = "com.aerofiles.app.OPEN_USB"
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                putExtra("route", "usb_drive")
                putExtra("usb_path", path)
                putExtra("usb_name", name)
            }

            val pendingIntent = PendingIntent.getActivity(
                context,
                USB_NOTIFICATION_ID,
                intent,
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                } else {
                    PendingIntent.FLAG_UPDATE_CURRENT
                }
            )

            var formattedSpace = ""
            if (path.isNotEmpty()) {
                val stat = try { StatFs(path) } catch (_: Exception) { null }
                val freeBytes = stat?.let { it.availableBlocksLong * it.blockSizeLong } ?: 0L
                val totalBytes = stat?.let { it.blockCountLong * it.blockSizeLong } ?: 0L
                if (totalBytes > 0) {
                    val freeGb = freeBytes / (1024.0 * 1024.0 * 1024.0)
                    val totalGb = totalBytes / (1024.0 * 1024.0 * 1024.0)
                    formattedSpace = String.format("%.1f GB free of %.1f GB • ", freeGb, totalGb)
                }
            }

            val title = if (name.isNotBlank()) "$name Connected" else "USB Drive Connected"
            val body = if (path.isNotEmpty()) {
                "${formattedSpace}Tap to unlock and browse in AeroFiles"
            } else {
                "Mounting external storage • Tap to open AeroFiles"
            }

            val notification = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, USB_CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context).setPriority(Notification.PRIORITY_HIGH)
            }.apply {
                setContentTitle(title)
                setContentText(body)
                setSmallIcon(R.drawable.ic_usb_notification)
                setContentIntent(pendingIntent)
                setAutoCancel(true)
                setOngoing(false)
                setOnlyAlertOnce(!alertUser)
                setCategory(Notification.CATEGORY_STATUS)
            }.build()

            nm.notify(USB_NOTIFICATION_ID, notification)
            lastNotifiedKey = "$path|$name"
        } catch (e: Exception) {
            Log.e("AeroFiles", "Failed to show USB notification", e)
        }
    }

    fun dismissUsbNotification(context: Context) {
        try {
            lastNotifiedKey = null
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            nm?.cancel(USB_NOTIFICATION_ID)
        } catch (_: Exception) {}
    }

    fun checkAndNotifyUsb(context: Context, fallbackDeviceName: String? = null) {
        val volumes = getExternalStorageVolumes(context)
        if (volumes.isNotEmpty()) {
            val firstDrive = volumes.first()
            val path = firstDrive["path"] as? String ?: ""
            val name = firstDrive["name"] as? String ?: (fallbackDeviceName ?: "USB Drive")
            val key = "$path|$name"
            val shouldAlert = lastNotifiedKey != key
            showUsbConnectedNotification(context, path, name, alertUser = shouldAlert)
            mainHandler.post { onStateChangedListener?.invoke() }
            return
        }

        // USB mount on Android takes 500ms-4s after USB_DEVICE_ATTACHED; poll briefly
        val delays = longArrayOf(600L, 1500L, 3000L, 5000L)
        for (delay in delays) {
            mainHandler.postDelayed({
                val mounted = getExternalStorageVolumes(context)
                if (mounted.isNotEmpty()) {
                    val firstDrive = mounted.first()
                    val path = firstDrive["path"] as? String ?: ""
                    val name = firstDrive["name"] as? String ?: (fallbackDeviceName ?: "USB Drive")
                    val key = "$path|$name"
                    if (lastNotifiedKey != key) {
                        val isUpgradeFromMounting = lastNotifiedKey?.startsWith("|") == true
                        showUsbConnectedNotification(context, path, name, alertUser = !isUpgradeFromMounting)
                        onStateChangedListener?.invoke()
                    }
                } else if (delay == 1500L) {
                    val massName = fallbackDeviceName ?: hasAttachedMassStorageHardware(context)
                    if (massName != null && lastNotifiedKey == null) {
                        showUsbConnectedNotification(context, "", massName, alertUser = true)
                        onStateChangedListener?.invoke()
                    }
                }
            }, delay)
        }
    }

    fun register(context: Context) {
        if (registered) return
        registered = true
        val appContext = context.applicationContext

        usbReceiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                val action = intent?.action ?: return
                when (action) {
                    Intent.ACTION_MEDIA_MOUNTED,
                    Intent.ACTION_MEDIA_CHECKING,
                    "android.hardware.usb.action.USB_DEVICE_ATTACHED" -> {
                        val attachedName = hasAttachedMassStorageHardware(appContext)
                        checkAndNotifyUsb(appContext, fallbackDeviceName = attachedName)
                        mainHandler.post { onStateChangedListener?.invoke() }
                    }
                    Intent.ACTION_MEDIA_UNMOUNTED,
                    Intent.ACTION_MEDIA_EJECT,
                    Intent.ACTION_MEDIA_REMOVED,
                    Intent.ACTION_MEDIA_BAD_REMOVAL,
                    "android.hardware.usb.action.USB_DEVICE_DETACHED" -> {
                        mainHandler.removeCallbacksAndMessages(null)
                        dismissUsbNotification(appContext)
                        mainHandler.post { onStateChangedListener?.invoke() }
                    }
                }
            }
        }

        try {
            val mediaFilter = IntentFilter().apply {
                addAction(Intent.ACTION_MEDIA_MOUNTED)
                addAction(Intent.ACTION_MEDIA_CHECKING)
                addAction(Intent.ACTION_MEDIA_UNMOUNTED)
                addAction(Intent.ACTION_MEDIA_EJECT)
                addAction(Intent.ACTION_MEDIA_REMOVED)
                addAction(Intent.ACTION_MEDIA_BAD_REMOVAL)
                addDataScheme("file")
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                appContext.registerReceiver(usbReceiver, mediaFilter, Context.RECEIVER_EXPORTED)
            } else {
                appContext.registerReceiver(usbReceiver, mediaFilter)
            }

            val usbFilter = IntentFilter().apply {
                addAction("android.hardware.usb.action.USB_DEVICE_ATTACHED")
                addAction("android.hardware.usb.action.USB_DEVICE_DETACHED")
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                appContext.registerReceiver(usbReceiver, usbFilter, Context.RECEIVER_EXPORTED)
            } else {
                appContext.registerReceiver(usbReceiver, usbFilter)
            }
        } catch (e: Exception) {
            Log.e("AeroFiles", "Failed to register USB broadcast receivers", e)
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                val sm = appContext.getSystemService(Context.STORAGE_SERVICE) as? StorageManager
                val cb = object : StorageManager.StorageVolumeCallback() {
                    override fun onStateChanged(volume: StorageVolume) {
                        if (volume.isRemovable) {
                            if (volume.state == Environment.MEDIA_MOUNTED) {
                                val path = volume.directory?.absolutePath ?: ""
                                val name = volume.getDescription(appContext) ?: "USB Drive"
                                if (path.isNotEmpty()) {
                                    val key = "$path|$name"
                                    val shouldAlert = lastNotifiedKey != key
                                    showUsbConnectedNotification(appContext, path, name, alertUser = shouldAlert)
                                } else {
                                    checkAndNotifyUsb(appContext, fallbackDeviceName = name)
                                }
                            } else if (volume.state == Environment.MEDIA_UNMOUNTED ||
                                volume.state == Environment.MEDIA_REMOVED ||
                                volume.state == Environment.MEDIA_EJECTING ||
                                volume.state == Environment.MEDIA_BAD_REMOVAL) {
                                dismissUsbNotification(appContext)
                            }
                            mainHandler.post { onStateChangedListener?.invoke() }
                        }
                    }
                }
                sm?.registerStorageVolumeCallback(appContext.mainExecutor, cb)
                storageVolumeCallback = cb
            } catch (e: Exception) {
                Log.e("AeroFiles", "Failed to register StorageVolumeCallback", e)
            }
        }
    }
}

class UsbMediaBroadcastReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context?, intent: Intent?) {
        val ctx = context?.applicationContext ?: return
        UsbMonitor.register(ctx)
        when (intent?.action) {
            Intent.ACTION_MEDIA_MOUNTED,
            Intent.ACTION_MEDIA_CHECKING -> {
                UsbMonitor.checkAndNotifyUsb(ctx)
            }
            Intent.ACTION_MEDIA_UNMOUNTED,
            Intent.ACTION_MEDIA_EJECT,
            Intent.ACTION_MEDIA_REMOVED -> {
                UsbMonitor.dismissUsbNotification(ctx)
            }
        }
    }
}

class AeroFilesApplication : FlutterApplication() {
    override fun onCreate() {
        super.onCreate()
        UsbMonitor.register(this)
    }
}
