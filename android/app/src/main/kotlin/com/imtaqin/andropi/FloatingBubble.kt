package com.imtaqin.andropi

import android.annotation.SuppressLint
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
 * Like in MT: a few seconds of no attention and the bubble shrinks into a small
 * translucent sliver sticking out of the nearest screen edge; touching it
 * expands it back, a tap opens the app.
 *
 * Needs the "draw over other apps" permission; AgentService is what makes the
 * promise official (a foreground service is never a cached process).
 */
@SuppressLint("ClickableViewAccessibility")
object FloatingBubble {
    private const val SIZE_DP = 40
    private const val COLLAPSE_SCALE = 0.42f
    private const val PEEK_DP = 7          // visible sliver width when collapsed
    private const val IDLE_COLLAPSE_MS = 6000L
    private const val ALPHA_COLLAPSED = 0.55f

    private var view: View? = null
    private var wm: WindowManager? = null
    private var lp: WindowManager.LayoutParams? = null
    private var sizePx = 0
    private var density = 1f
    private var collapsed = false
    private var collapseRunnable: Runnable? = null

    /** "Draw over other apps" granted (always true before Android 6). */
    fun canDraw(context: Context): Boolean = Build.VERSION.SDK_INT < 23 || Settings.canDrawOverlays(context)

    fun isShown(): Boolean = view != null

    fun show(context: Context): Boolean {
        if (view != null) return true
        if (!canDraw(context)) return false
        val manager = context.getSystemService(WindowManager::class.java) ?: return false
        density = context.resources.displayMetrics.density
        sizePx = (SIZE_DP * density).roundToInt()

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
        val iconSize = (sizePx * 0.62f).roundToInt()
        bubble.addView(icon, FrameLayout.LayoutParams(iconSize, iconSize, Gravity.CENTER))

        @Suppress("DEPRECATION")
        val type = if (Build.VERSION.SDK_INT >= 26) WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        else WindowManager.LayoutParams.TYPE_PHONE
        val params = WindowManager.LayoutParams(
            sizePx,
            sizePx,
            type,
            // NO_LIMITS lets the window stick out past the screen edge when collapsed.
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            val dm = context.resources.displayMetrics
            x = savedX(context) ?: (dm.widthPixels - sizePx - (6 * density).roundToInt())
            y = savedY(context)?.coInScreen(dm, sizePx) ?: (dm.heightPixels * 0.32f).roundToInt()
        }

        // Drag anywhere; a tap with no real movement brings the app back.
        var downX = 0f
        var downY = 0f
        var startX = 0
        var startY = 0
        var dragged = false
        var wasCollapsed = false
        bubble.setOnTouchListener { _, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    cancelCollapseTimer()
                    downX = e.rawX
                    downY = e.rawY
                    startX = params.x
                    startY = params.y
                    dragged = false
                    wasCollapsed = collapsed
                    if (collapsed) expand(params)
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = e.rawX - downX
                    val dy = e.rawY - downY
                    if (abs(dx) > 8 * density || abs(dy) > 8 * density) dragged = true
                    if (dragged) {
                        params.x = startX + dx.roundToInt()
                        params.y = startY + dy.roundToInt()
                        try {
                            manager.updateViewLayout(bubble, params)
                        } catch (_: Exception) {
                        }
                    }
                    true
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (dragged && e.actionMasked == MotionEvent.ACTION_UP) {
                        // Magnetic edge: the bubble never stays mid-screen; on release
                        // it snaps flush to the nearest side and remembers the spot.
                        val dm = bubble.resources.displayMetrics
                        val left = params.x + sizePx / 2 < dm.widthPixels / 2
                        params.x = if (left) 0 else dm.widthPixels - sizePx
                        try {
                            manager.updateViewLayout(bubble, params)
                        } catch (_: Exception) {
                        }
                        savePosition(context, params.x, params.y)
                    }
                    if (!dragged && !wasCollapsed && e.actionMasked == MotionEvent.ACTION_UP) openApp(context)
                    scheduleCollapse(bubble)
                    true
                }
                else -> false
            }
        }

        return try {
            manager.addView(bubble, params)
            view = bubble
            wm = manager
            lp = params
            collapsed = false
            scheduleCollapse(bubble)
            true
        } catch (_: Exception) {
            // Some ROMs refuse the window even with the permission.
            false
        }
    }

    fun hide(context: Context) {
        cancelCollapseTimer()
        val v = view ?: return
        try {
            context.getSystemService(WindowManager::class.java)?.removeView(v)
        } catch (_: Exception) {
        }
        view = null
        wm = null
        lp = null
    }

    // --- collapse / expand ----------------------------------------------------

    private fun scheduleCollapse(bubble: View) {
        cancelCollapseTimer()
        collapseRunnable = Runnable { collapse() }.also { bubble.postDelayed(it, IDLE_COLLAPSE_MS) }
    }

    private fun cancelCollapseTimer() {
        collapseRunnable?.let { view?.removeCallbacks(it) }
        collapseRunnable = null
    }

    /** Shrink into a sliver sticking out of the nearest screen edge. */
    private fun collapse() {
        val v = view ?: return
        val params = lp ?: return
        val dm = v.resources.displayMetrics
        val r = sizePx * COLLAPSE_SCALE / 2f
        val peek = PEEK_DP * density
        collapsed = true
        // Half of the dot stays off-screen; only the PEEK sliver is visible.
        params.x = if (params.x + sizePx / 2 < dm.widthPixels / 2) {
            // left edge: dot center at peek - r → exactly PEEK dp sticks out
            (peek - r - sizePx / 2).roundToInt()
        } else {
            // right edge: dot center at width - peek + r
            (dm.widthPixels - peek + r - sizePx / 2).roundToInt()
        }
        params.y = params.y.coInScreen(dm, (sizePx * COLLAPSE_SCALE).roundToInt())
        try {
            wm?.updateViewLayout(v, params)
        } catch (_: Exception) {
        }
        v.animate().scaleX(COLLAPSE_SCALE).scaleY(COLLAPSE_SCALE).alpha(ALPHA_COLLAPSED)
            .setDuration(200).start()
    }

    /** Back to the full circle, fully on-screen. */
    private fun expand(params: WindowManager.LayoutParams) {
        val v = view ?: return
        val dm = v.resources.displayMetrics
        collapsed = false
        params.x = params.x.coInScreenX(dm, sizePx)
        params.y = params.y.coInScreen(dm, sizePx)
        try {
            wm?.updateViewLayout(v, params)
        } catch (_: Exception) {
        }
        v.animate().scaleX(1f).scaleY(1f).alpha(1f).setDuration(160).start()
    }

    private fun openApp(context: Context) {
        val intent = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        try {
            context.startActivity(intent)
        } catch (_: Exception) {
        }
    }

    // --- saved position -------------------------------------------------------

    private fun prefs(context: Context) = context.getSharedPreferences("andropi_bubble", Context.MODE_PRIVATE)

    private fun savedX(context: Context): Int? = prefs(context).let { if (it.contains("x")) it.getInt("x", 0) else null }

    private fun savedY(context: Context): Int? = prefs(context).let { if (it.contains("y")) it.getInt("y", 0) else null }

    private fun savePosition(context: Context, x: Int, y: Int) {
        prefs(context).edit().putInt("x", x).putInt("y", y).apply()
    }

    private fun Int.coInScreenX(dm: android.util.DisplayMetrics, size: Int): Int =
        coerceIn(-(size / 4), dm.widthPixels - size + size / 4)

    private fun Int.coInScreen(dm: android.util.DisplayMetrics, size: Int): Int =
        coerceIn(0, (dm.heightPixels - size).coerceAtLeast(0))
}
