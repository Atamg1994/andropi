package com.imtaqin.andropi

import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.provider.Settings
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.ImageView
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * A floating bubble over other apps, like the one MT Manager shows for its MCP
 * service. While it is on screen the system treats this process as one the user
 * is looking at, so the app is not unloaded from memory after being minimized:
 * the agent host, its chats, the container and the panel keep running.
 *
 * Needs the "draw over other apps" permission; AgentService is what makes the
 * promise official (a foreground service is never a cached process).
 */
object FloatingBubble {
    private var view: View? = null

    /** "Draw over other apps" granted (always true before Android 6). */
    fun canDraw(context: Context): Boolean = Build.VERSION.SDK_INT < 23 || Settings.canDrawOverlays(context)

    fun isShown(): Boolean = view != null

    fun show(context: Context): Boolean {
        if (view != null) return true
        if (!canDraw(context)) return false
        val wm = context.getSystemService(WindowManager::class.java) ?: return false
        val density = context.resources.displayMetrics.density
        val size = (52 * density).roundToInt()

        val bubble = FrameLayout(context).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.parseColor("#1F6FEB"))
            }
        }
        val icon = ImageView(context).apply {
            setImageResource(R.drawable.logo_mark)
            setColorFilter(Color.WHITE)
        }
        val iconSize = (size * 0.62f).roundToInt()
        bubble.addView(icon, FrameLayout.LayoutParams(iconSize, iconSize, Gravity.CENTER))

        @Suppress("DEPRECATION")
        val type = if (Build.VERSION.SDK_INT >= 26) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        else WindowManager.LayoutParams.TYPE_PHONE
        val lp = WindowManager.LayoutParams(
            size,
            size,
            type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            val dm = context.resources.displayMetrics
            x = savedX(context) ?: (dm.widthPixels - size - (6 * density).roundToInt())
            y = savedY(context) ?: (dm.heightPixels * 0.32f).roundToInt()
        }

        // Drag it anywhere; a tap with no real movement brings the app back.
        var downX = 0f
        var downY = 0f
        var startX = 0
        var startY = 0
        var dragged = false
        bubble.setOnTouchListener { _, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = e.rawX
                    downY = e.rawY
                    startX = lp.x
                    startY = lp.y
                    dragged = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = e.rawX - downX
                    val dy = e.rawY - downY
                    if (abs(dx) > 8 * density || abs(dy) > 8 * density) dragged = true
                    if (dragged) {
                        lp.x = startX + dx.roundToInt()
                        lp.y = startY + dy.roundToInt()
                        try {
                            wm.updateViewLayout(bubble, lp)
                        } catch (_: Exception) {
                        }
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (dragged) savePosition(context, lp.x, lp.y) else if (e.actionMasked == MotionEvent.ACTION_UP) openApp(context)
                    true
                }
                else -> false
            }
        }

        return try {
            wm.addView(bubble, lp)
            view = bubble
            true
        } catch (_: Exception) {
            // Some ROMs refuse the window even with the permission.
            false
        }
    }

    fun hide(context: Context) {
        val v = view ?: return
        try {
            context.getSystemService(WindowManager::class.java)?.removeView(v)
        } catch (_: Exception) {
        }
        view = null
    }

    private fun openApp(context: Context) {
        val intent = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        try {
            context.startActivity(intent)
        } catch (_: Exception) {
        }
    }

    private fun prefs(context: Context) = context.getSharedPreferences("andropi_bubble", Context.MODE_PRIVATE)

    private fun savedX(context: Context): Int? = prefs(context).let { if (it.contains("x")) it.getInt("x", 0) else null }

    private fun savedY(context: Context): Int? = prefs(context).let { if (it.contains("y")) it.getInt("y", 0) else null }

    private fun savePosition(context: Context, x: Int, y: Int) {
        prefs(context).edit().putInt("x", x).putInt("y", y).apply()
    }
}
