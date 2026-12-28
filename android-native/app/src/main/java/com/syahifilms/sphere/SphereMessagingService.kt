package com.syahifilms.sphere

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import java.util.UUID

/**
 * Receives data-only FCM messages so Sphere can show notifications even when
 * its WebView is not running. The server sends only the minimal notification
 * text and a validated chat/notifications destination.
 */
class SphereMessagingService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        super.onNewToken(token)
        getSharedPreferences("sphere_fcm", MODE_PRIVATE)
            .edit().putString("token", token).apply()
    }

    override fun onMessageReceived(message: RemoteMessage) {
        super.onMessageReceived(message)
        val data = message.data
        val title = data["title"]?.take(80)?.ifBlank { "Sphere" } ?: "Sphere"
        val body = data["body"]?.take(300).orEmpty()
        val chatWith = data["chatWith"]?.takeIf { raw -> runCatching { UUID.fromString(raw).toString() == raw.lowercase() }.getOrDefault(false) }
        val target = if (chatWith != null) {
            "https://sphere-live.onrender.com/?chat=$chatWith"
        } else {
            "https://sphere-live.onrender.com/?open=notifications"
        }

        val channelId = "sphere_updates"
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(channelId, "Sphere notifications", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Messages, project updates and important Sphere alerts"
                }
            )
        }

        val open = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("sphere_open_url", target)
        }
        val pending = PendingIntent.getActivity(
            this, (data["id"] ?: System.currentTimeMillis().toString()).hashCode(),
            open, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notification = NotificationCompat.Builder(this, channelId)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .setContentIntent(pending)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .build()

        if (Build.VERSION.SDK_INT < 33 ||
            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) == android.content.pm.PackageManager.PERMISSION_GRANTED
        ) {
            NotificationManagerCompat.from(this).notify(
                (data["id"] ?: System.currentTimeMillis().toString()).hashCode(), notification
            )
        }
    }
}
