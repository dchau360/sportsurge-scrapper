package com.sportsurge.browser

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.view.View

/** Arrow mouse pointer whose tip (hotspot) is the view's top-left corner. */
class CursorPointerView(context: Context) : View(context) {
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE; style = Paint.Style.FILL }
    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.BLACK; style = Paint.Style.STROKE; strokeJoin = Paint.Join.ROUND
    }
    private val path = Path()

    /** Shown while the OK button is held, so drags are visible. */
    var held = false
        set(v) { field = v; fill.color = if (v) Color.parseColor("#4F8CFF") else Color.WHITE; invalidate() }

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat()
        val h = height.toFloat()
        stroke.strokeWidth = w / 14f
        val i = stroke.strokeWidth
        path.reset()
        path.moveTo(i, i)
        path.lineTo(i, h * 0.86f)
        path.lineTo(w * 0.30f, h * 0.64f)
        path.lineTo(w * 0.48f, h - i)
        path.lineTo(w * 0.62f, h * 0.92f)
        path.lineTo(w * 0.45f, h * 0.60f)
        path.lineTo(w * 0.78f, h * 0.60f)
        path.close()
        canvas.drawPath(path, fill)
        canvas.drawPath(path, stroke)
    }
}
