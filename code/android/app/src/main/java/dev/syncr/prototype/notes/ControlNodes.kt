package dev.syncr.prototype.notes

import android.content.Context
import android.graphics.Rect
import android.os.Bundle
import android.view.MotionEvent
import android.view.ViewGroup
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityManager
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityNodeProvider

/**
 * The page's glyphs are drawn, not views: this makes each a TalkBack button of its own, 48 dp round its centre. [spot] is
 * where a control is in the view's pixels; the view's real children (the text field) stay in the tree.
 */
@Suppress("DEPRECATION") // obtain(): the constructors need API 30
internal class ControlNodes(private val view: ViewGroup, private val controls: () -> List<CardControl>,
    private val spot: (CardControl) -> Pt?,
    /** A long press: what else can be done with the control's answer. False when it has nothing more. */
    private val hold: (CardControl) -> Boolean,
    /** What is otherwise a gesture, by name. */
    private val more: (CardControl) -> List<Pair<String, () -> Unit>>, private val press: (CardControl) -> Boolean) : AccessibilityNodeProvider() {
    private var focused = HOST_VIEW_ID
    private var hovered = HOST_VIEW_ID
    private val half get() = 24f * view.resources.displayMetrics.density

    override fun createAccessibilityNodeInfo(id: Int): AccessibilityNodeInfo? {
        if (id == HOST_VIEW_ID) return AccessibilityNodeInfo.obtain(view).also { info ->
            view.onInitializeAccessibilityNodeInfo(info)
            for (i in 0 until view.childCount) info.addChild(view.getChildAt(i))
            for (i in controls().indices) info.addChild(view, i)
        }
        val control = controls().getOrNull(id) ?: return null
        val (x, y) = spot(control) ?: return null
        val origin = IntArray(2).also(view::getLocationOnScreen)
        return AccessibilityNodeInfo.obtain(view, id).also { info ->
            info.packageName = view.context.packageName
            info.className = BUTTON
            info.setParent(view)
            info.contentDescription = control.label
            info.setBoundsInScreen(Rect((origin[0] + x - half).toInt(), (origin[1] + y - half).toInt(), (origin[0] + x + half).toInt(), (origin[1] + y + half).toInt()))
            info.isVisibleToUser = x >= 0f && x <= view.width && y >= 0f && y <= view.height
            info.isEnabled = true
            info.isClickable = true
            info.isAccessibilityFocused = id == focused
            info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_CLICK)
            info.isLongClickable = true
            info.addAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_LONG_CLICK)
            more(control).forEachIndexed { i, named -> info.addAction(AccessibilityNodeInfo.AccessibilityAction(NAMED + i, named.first)) }
            info.addAction(if (id == focused) AccessibilityNodeInfo.AccessibilityAction.ACTION_CLEAR_ACCESSIBILITY_FOCUS
                else AccessibilityNodeInfo.AccessibilityAction.ACTION_ACCESSIBILITY_FOCUS)
        }
    }

    override fun performAction(id: Int, action: Int, arguments: Bundle?): Boolean {
        if (id == HOST_VIEW_ID) return view.performAccessibilityAction(action, arguments)
        val control = controls().getOrNull(id) ?: return false
        return when (action) {
            AccessibilityNodeInfo.ACTION_CLICK -> press(control)
            AccessibilityNodeInfo.ACTION_LONG_CLICK -> hold(control)
            AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS -> { focused = id; send(id, AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUSED); true }
            AccessibilityNodeInfo.ACTION_CLEAR_ACCESSIBILITY_FOCUS -> {
                if (focused == id) focused = HOST_VIEW_ID
                send(id, AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUS_CLEARED); true
            }
            else -> more(control).getOrNull(action - NAMED)?.let { it.second(); true } ?: false
        }
    }

    /** A finger exploring the screen with TalkBack: true when it is on a control, which is then announced. */
    fun explore(event: MotionEvent): Boolean {
        if (event.getToolType(0) != MotionEvent.TOOL_TYPE_FINGER) return false
        if (!(view.context.getSystemService(Context.ACCESSIBILITY_SERVICE) as AccessibilityManager).isTouchExplorationEnabled) return false
        val on = if (event.actionMasked == MotionEvent.ACTION_HOVER_EXIT) HOST_VIEW_ID else controls().indexOfFirst {
            val at = spot(it)
            at != null && kotlin.math.abs(at.first - event.x) <= half && kotlin.math.abs(at.second - event.y) <= half
        }.takeIf { it >= 0 } ?: HOST_VIEW_ID
        if (on != hovered) {
            if (hovered != HOST_VIEW_ID) send(hovered, AccessibilityEvent.TYPE_VIEW_HOVER_EXIT)
            hovered = on
            if (on != HOST_VIEW_ID) send(on, AccessibilityEvent.TYPE_VIEW_HOVER_ENTER)
        }
        return on != HOST_VIEW_ID
    }

    private fun send(id: Int, type: Int) {
        val event = AccessibilityEvent.obtain(type)
        event.packageName = view.context.packageName
        event.className = BUTTON
        event.contentDescription = controls().getOrNull(id)?.label
        event.setSource(view, id)
        view.parent?.requestSendAccessibilityEvent(view, event)
    }

    private companion object {
        const val BUTTON = "android.widget.Button"
        /** The first ID of the named actions: clear of the framework's own. */
        const val NAMED = 0x7e000000
    }
}
