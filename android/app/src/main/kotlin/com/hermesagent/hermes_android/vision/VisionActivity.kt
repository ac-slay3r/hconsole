package com.hermesagent.hermes_android.vision

import android.Manifest
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.text.TextUtils
import android.util.Size
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowInsets
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.RadioButton
import android.widget.RadioGroup
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.annotation.OptIn
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.UseCaseGroup
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.camera.view.TransformExperimental
import androidx.camera.view.transform.CoordinateTransform
import androidx.camera.view.transform.ImageProxyTransformFactory
import androidx.camera.view.transform.OutputTransform
import androidx.core.view.WindowCompat
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.roundToInt

/** An explicitly started, foreground-only rear-camera preview. */
@OptIn(markerClass = [TransformExperimental::class])
class VisionActivity : ComponentActivity() {
    private val main = Handler(Looper.getMainLooper())
    private lateinit var displayManager: DisplayManager
    private lateinit var previewHost: FrameLayout
    private lateinit var previewView: PreviewView
    private lateinit var overlay: BoxOverlay
    private lateinit var start: Button
    private lateinit var stop: Button
    private lateinit var inspect: Button
    private lateinit var myObjects: Button
    private lateinit var inspection: VisionInspectUi
    private var pendingInspect: InspectRequest? = null
    private val captureTimeout = Runnable {
        if (pendingInspect != null) {
            clearInspectCapture()
            status.text = "No fresh image. Try Inspect again."
            updateControls()
        }
    }
    private val inspectBack = object : OnBackPressedCallback(false) {
        override fun handleOnBackPressed() {
            if (inspection.isOpen) inspection.back() else {
                clearInspectCapture()
                status.text = "Camera on · processing on device"
                updateControls()
            }
        }
    }
    private lateinit var status: TextView
    private lateinit var detectionCount: TextView
    private var resumed = false
    private var topResumed = false
    private var permissionPending = false
    private var closingSession = false
    private var session: Session? = null
    private var peopleOnly = true
    private var latest: Frame? = null
    private val expireFrame = Runnable {
        latest = null
        overlay.clear()
    }
    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) = Unit
        override fun onDisplayRemoved(displayId: Int) = checkGeometry()
        override fun onDisplayChanged(displayId: Int) = checkGeometry()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        // Save fields can open IME without resizing or revoking the camera viewport.
        window.setSoftInputMode(if (Build.VERSION.SDK_INT >= 30) WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING
            else WindowManager.LayoutParams.SOFT_INPUT_ADJUST_PAN)
        displayManager = requireNotNull(getSystemService(DisplayManager::class.java))
        val host = FrameLayout(this).apply {
            setBackgroundColor(Color.rgb(19, 23, 31))
            setOnApplyWindowInsetsListener { view, insets ->
                val safe = insets.getInsetsCompat()
                view.setPadding(safe.left, safe.top, safe.right, safe.bottom)
                insets
            }
        }
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        host.addView(root, fillPreview())
        val header = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(8), dp(16), dp(4))
        }
        header.addView(text("Live detection", 22f).apply { isAccessibilityHeading = true })
        header.addView(text("On-device only. Only crops you explicitly save are kept.", 14f))
        root.addView(header)

        previewHost = FrameLayout(this).apply { setBackgroundColor(Color.BLACK) }
        overlay = BoxOverlay().apply { importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO }
        previewHost.addView(overlay, fillPreview())
        installPreview()
        root.addView(previewHost, LinearLayout.LayoutParams(-1, 0, 1f))

        val controls = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(12), dp(4), dp(12), dp(4))
        }
        val filter = RadioGroup(this).apply { orientation = RadioGroup.HORIZONTAL }
        val people = RadioButton(this).apply {
            id = View.generateViewId()
            text = "People only"
            setTextColor(Color.WHITE)
            minHeight = dp(48)
        }
        val all = RadioButton(this).apply {
            id = View.generateViewId()
            text = "All objects"
            setTextColor(Color.WHITE)
            minHeight = dp(48)
        }
        filter.addView(people, RadioGroup.LayoutParams(0, -2, 1f))
        filter.addView(all, RadioGroup.LayoutParams(0, -2, 1f))
        filter.check(people.id)
        filter.setOnCheckedChangeListener { _, checked ->
            peopleOnly = checked == people.id
            val active = session
            val frame = latest
            if (active != null && frame != null) render(active, frame) else overlay.clear()
        }
        controls.addView(filter)
        val actions = LinearLayout(this)
        start = Button(this).apply {
            text = "Start camera"
            setOnClickListener { startFromUser() }
        }
        stop = Button(this).apply {
            text = "Stop camera"
            setOnClickListener { stopSession(IDLE) }
        }
        actions.addView(start, LinearLayout.LayoutParams(0, -2, 1f))
        actions.addView(stop, LinearLayout.LayoutParams(0, -2, 1f))
        controls.addView(actions)
        val objectActions = LinearLayout(this)
        inspect = Button(this).apply {
            text = "Inspect"
            contentDescription = "Inspect an object in the center of the camera"
            setOnClickListener { requestInspect(InspectRequest(0.5f, 0.5f)) }
        }
        myObjects = Button(this).apply {
            text = "My Objects"
            setOnClickListener { openObjectLibrary() }
        }
        objectActions.addView(inspect, LinearLayout.LayoutParams(0, -2, 1f))
        objectActions.addView(myObjects, LinearLayout.LayoutParams(0, -2, 1f))
        controls.addView(objectActions)
        status = text(IDLE, 14f).apply {
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            gravity = Gravity.CENTER_VERTICAL
            // A status update must not resize the shared camera viewport.
            setLines(2)
            ellipsize = TextUtils.TruncateAt.END
        }
        controls.addView(status)
        detectionCount = text("Detections: 0", 14f).apply {
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_NONE
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
            setSingleLine(true)
        }
        controls.addView(detectionCount)
        root.addView(controls)
        val inspectionState = ViewModelProvider(this)[InspectionState::class.java]
        inspection = VisionInspectUi(this, host, root, ::canUseCamera, inspectionState.writeNotice) { updateControls() }
        onBackPressedDispatcher.addCallback(this, inspectBack)
        setContentView(host)
        host.requestApplyInsets()
        updateControls()
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        displayManager.registerDisplayListener(displayListener, main)
        updateControls()
    }

    override fun onPause() {
        resumed = false
        topResumed = false
        displayManager.unregisterDisplayListener(displayListener)
        stopForForegroundLoss()
        super.onPause()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!::start.isInitialized) return
        if (!hasFocus) stopForForegroundLoss() else updateControls()
    }

    override fun onTopResumedActivityChanged(isTopResumedActivity: Boolean) {
        super.onTopResumedActivityChanged(isTopResumedActivity)
        topResumed = isTopResumedActivity
        if (!isTopResumedActivity) stopForForegroundLoss() else updateControls()
    }

    override fun onDestroy() {
        stopSession(null)
        inspection.close()
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != CAMERA_PERMISSION || !permissionPending) return
        permissionPending = false
        status.text = if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            "Permission granted. Tap Start to open the camera."
        } else {
            "Camera permission denied. You can allow it in Android settings."
        }
        // Never open a camera as a side effect of a permission callback or resume.
        updateControls()
    }

    private fun startFromUser() {
        if (!canUseCamera() || inspection.isOpen || session != null || closingSession || permissionPending) return
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            permissionPending = true
            updateControls()
            requestPermissions(arrayOf(Manifest.permission.CAMERA), CAMERA_PERMISSION)
            return
        }
        val geometry = geometry()
        val viewPort = previewView.viewPort
        if (geometry == null || viewPort == null) {
            status.text = "Preview is not ready. Tap Start again."
            return
        }
        val active = Session(geometry)
        session = active
        status.text = "Starting rear camera…"
        updateControls()
        try {
            val providerFuture = ProcessCameraProvider.getInstance(applicationContext)
            providerFuture.addListener({
                if (!requireForeground(active)) return@addListener
                if (geometry() != active.geometry) {
                    stopSession(RESIZED)
                    return@addListener
                }
                if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
                    stopSession("Camera permission is no longer available.")
                    return@addListener
                }
                try {
                    val provider = providerFuture.get()
                    val preview = Preview.Builder().setTargetRotation(geometry.rotation).build()
                    preview.setSurfaceProvider(previewView.surfaceProvider)
                    val analysis = ImageAnalysis.Builder()
                        .setTargetRotation(geometry.rotation)
                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_RGBA_8888)
                        .setResolutionSelector(
                            ResolutionSelector.Builder().setResolutionStrategy(
                                ResolutionStrategy(Size(640, 480), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER),
                            ).build(),
                        ).build()
                    active.provider = provider
                    active.preview = preview
                    active.analysis = analysis
                    analysis.setAnalyzer(active.dispatch) { image -> analyze(active, image) }
                    val group = UseCaseGroup.Builder().setViewPort(viewPort)
                        .addUseCase(preview).addUseCase(analysis).build()
                    if (!requireForeground(active)) return@addListener
                    val camera = provider.bindToLifecycle(this, CameraSelector.DEFAULT_BACK_CAMERA, group)
                    val state = camera.cameraInfo.cameraState
                    active.removeObservers = {
                        state.removeObservers(this)
                        previewView.previewStreamState.removeObservers(this)
                    }
                    state.observe(this) {
                        if (session === active && it.error != null) stopSession("Rear camera became unavailable.")
                    }
                    if (session !== active) return@addListener
                    previewView.previewStreamState.observe(this) {
                        if (session !== active) return@observe
                        if (it == PreviewView.StreamState.STREAMING) {
                            status.text = "Camera on · tap an object to inspect"
                        } else {
                            clearInspectCapture()
                            latest = null
                            main.removeCallbacks(expireFrame)
                            overlay.clear()
                            status.text = "Waiting for rear camera…"
                        }
                        updateControls()
                    }
                } catch (_: Exception) {
                    if (session === active) stopSession("Could not start the rear camera.")
                }
            }, mainExecutor)
        } catch (_: RuntimeException) {
            stopSession("Could not start the rear camera.")
        }
    }

    private fun canUseCamera() = resumed && hasWindowFocus() &&
        (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || topResumed) && !isFinishing && !isDestroyed

    private fun requireForeground(active: Session): Boolean {
        if (session !== active) return false
        if (canUseCamera()) return true
        stopForForegroundLoss()
        return false
    }

    private fun stopForForegroundLoss() = stopSession(
        if (session != null) "Camera stopped. Tap Start to resume." else null,
    ).also { inspection.dismiss() }

    private fun openObjectLibrary() {
        if (!canUseCamera() || !myObjects.isEnabled) return
        stopSession(IDLE)
        inspection.openLibrary()
    }

    private fun stopSession(message: String?) {
        val active = session
        clearInspectCapture()
        session = null
        latest = null
        main.removeCallbacks(expireFrame)
        overlay.clear()
        if (message != null) status.text = message
        if (active != null) {
            closingSession = true
            active.cancelled = true
            active.inspectRequest.set(null)
            active.frozen.getAndSet(null)?.bitmap?.recycle()
            active.removeObservers?.invoke()
            // Unbind only our own use cases, never another hconsole camera user.
            val preview = active.preview
            val analysis = active.analysis
            synchronized(active.proxyLock) {
                // CameraX invalidates proxy buffers on unbind. Wait only for the short
                // crop/copy/close phase, never for model initialization or inference.
                analysis?.clearAnalyzer()
                if (preview != null && analysis != null) active.provider?.unbind(preview, analysis)
            }
            // Geometry changes may arrive mid-layout; hide now, replace the view after layout.
            val oldView = previewView
            oldView.visibility = View.INVISIBLE
            main.post {
                if (!isDestroyed && previewView === oldView) installPreview()
            }
            active.executor.execute {
                try {
                    active.detector?.close()
                } catch (_: Exception) {
                    // Nothing from a closed session may reach the UI or be reused.
                } finally {
                    active.detector = null
                    active.pixels.close()
                    main.post {
                        closingSession = false
                        if (!isDestroyed) updateControls()
                    }
                }
            }
            active.executor.shutdown()
        }
        updateControls()
    }

    private fun analyze(active: Session, image: ImageProxy) {
        try {
            val request = active.inspectRequest.get()
            val (source, bitmap, age) = synchronized(active.proxyLock) {
                active.dispatch.readFresh(image::close) { age ->
                    val began = SystemClock.elapsedRealtime()
                    if (active.analysisFailed || began < active.nextAnalysisAt) return@readFresh null
                    active.nextAnalysisAt = began + MIN_ANALYSIS_INTERVAL_MS
                    Triple(active.transforms.getOutputTransform(image), active.pixels.read(image), age)
                }
            } ?: return
            if (active.cancelled || !age.isFresh()) return
            val detector = active.detector ?: VisionDetector(applicationContext).also { active.detector = it }
            if (active.cancelled || !age.isFresh()) return
            val detections = detector.detect(bitmap)
            if (active.cancelled || !age.isFresh()) return
            if (request != null && active.inspectRequest.compareAndSet(request, null)) {
                publishInspection(active, request, source, bitmap, detections, age)
            }
            // A blocked UI must not accumulate pending renders.
            if (!active.renderPending.compareAndSet(false, true)) return
            val frame = Frame(age, source, bitmap.width, bitmap.height, detections)
            main.post {
                active.renderPending.set(false)
                render(active, frame)
            }
        } catch (_: Exception) {
            if (!active.cancelled && !active.analysisFailed) {
                active.analysisFailed = true
                main.post {
                    if (session === active) stopSession("On-device detection could not continue.")
                }
            }
        }
    }

    private fun requestInspect(request: InspectRequest) {
        val active = session ?: return
        if (!canUseCamera() || !inspect.isEnabled || inspection.isOpen || geometry() != active.geometry) return
        pendingInspect = request
        active.inspectRequest.set(request)
        status.text = "Freezing one frame…"
        main.postDelayed(captureTimeout, INSPECT_TIMEOUT_MS)
        updateControls()
    }

    private fun clearInspectCapture() {
        overlay.cancelTap()
        pendingInspect = null
        main.removeCallbacks(captureTimeout)
        session?.let { active ->
            active.inspectRequest.set(null)
            active.frozen.getAndSet(null)?.bitmap?.recycle()
        }
    }

    private fun publishInspection(active: Session, request: InspectRequest, source: OutputTransform,
        bitmap: Bitmap, detections: List<VisionDetection>, age: VisionFrameAge) {
        val copy = try { bitmap.copy(Bitmap.Config.ARGB_8888, false) } catch (_: RuntimeException) { null }
            ?: return // The request timeout reports capture failure without stopping Fast detection.
        val capture = InspectCapture(copy)
        if (active.cancelled || !active.frozen.compareAndSet(null, capture)) {
            copy.recycle()
            return
        }
        if (active.cancelled) {
            if (active.frozen.compareAndSet(capture, null)) copy.recycle()
            return
        }
        main.post {
            if (!active.frozen.compareAndSet(capture, null)) return@post
            if (pendingInspect !== request || !requireForeground(active) || !age.isFresh() ||
                geometry() != active.geometry || previewView.previewStreamState.value != PreviewView.StreamState.STREAMING) {
                copy.recycle()
                return@post
            }
            val target = previewView.outputTransform
            if (target == null) {
                copy.recycle()
                return@post
            }
            val transform = CoordinateTransform(target, source)
            fun mapped(crop: VisionInspectCrop): VisionInspectCrop? {
                val rect = RectF(crop.left * overlay.width, crop.top * overlay.height,
                    crop.right * overlay.width, crop.bottom * overlay.height)
                transform.mapRect(rect)
                return VisionInspectCrop.clipped(rect.left / copy.width, rect.top / copy.height,
                    rect.right / copy.width, rect.bottom / copy.height)
            }
            val current = detections.mapNotNull {
                VisionInspectCrop.clipped(it.left, it.top, it.right, it.bottom)?.let { crop ->
                    VisionInspectBox(it.label, crop)
                }
            }
            val tapped = request.tapped
            val crop = if (tapped == null) {
                mapped(VisionInspectCrop.around(request.x, request.y))
            } else {
                val tap = floatArrayOf(request.x * overlay.width, request.y * overlay.height)
                transform.mapPoints(tap)
                mapped(tapped.crop)?.let { old ->
                    visionInspectRevalidate(tap[0] / copy.width, tap[1] / copy.height, tapped.copy(crop = old), current)
                }
            }
            clearInspectCapture()
            if (crop == null) {
                copy.recycle()
                status.text = if (tapped != null) "Object changed. Tap the object again to reselect it."
                    else "The selected area could not be frozen. Try Inspect again."
            } else {
                val people = current.filter { it.label == "Person" }.map { it.crop } +
                    request.visiblePeople.mapNotNull(::mapped)
                // The callback owns this copy now; camera teardown must not retire the review.
                stopSession(IDLE)
                inspection.openReview(copy, crop, people)
            }
            updateControls()
        }
    }

    private fun render(active: Session, frame: Frame) {
        if (!requireForeground(active)) return
        if (geometry() != active.geometry) {
            stopSession(RESIZED)
            return
        }
        if (previewView.previewStreamState.value != PreviewView.StreamState.STREAMING) return
        if (!frame.age.isFresh()) return
        val target = previewView.outputTransform ?: return
        val transform = CoordinateTransform(frame.source, target)
        val labels = frame.detections.asSequence().filter { !peopleOnly || it.label == "Person" }
        val boxes = labels.mapNotNull { box ->
            // The detector normalizes to the *rotated, cropped* bitmap, not the raw proxy.
            val rect = RectF(box.left * frame.width, box.top * frame.height,
                box.right * frame.width, box.bottom * frame.height)
            if (rect.isEmpty) return@mapNotNull null
            transform.mapRect(rect)
            if (!rect.intersect(0f, 0f, overlay.width.toFloat(), overlay.height.toFloat())) return@mapNotNull null
            Box(rect, box.label)
        }.toList()
        if (!requireForeground(active)) return
        val remaining = frame.age.remainingMillis()
        if (remaining <= 0L) return
        latest = frame
        overlay.show(boxes)
        main.removeCallbacks(expireFrame)
        main.postDelayed(expireFrame, remaining)
    }

    private fun installPreview() {
        if (::previewView.isInitialized) previewHost.removeView(previewView)
        previewView = PreviewView(this).apply {
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FILL_CENTER
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> checkGeometry() }
        }
        previewHost.addView(previewView, 0, fillPreview())
    }

    private fun checkGeometry() {
        val active = session ?: return
        if (geometry() != active.geometry) stopSession(RESIZED)
    }

    private fun geometry(): Geometry? {
        val display = previewView.display ?: return null
        val width = previewView.width
        val height = previewView.height
        return if (width > 0 && height > 0) Geometry(width, height, display.displayId, display.rotation) else null
    }

    private fun updateControls() {
        val available = canUseCamera() && !inspection.isOpen
        start.isEnabled = available && !permissionPending && !closingSession && session == null
        stop.isEnabled = available && session != null
        inspect.isEnabled = available && !inspection.isBusy && pendingInspect == null && session != null &&
            previewView.previewStreamState.value == PreviewView.StreamState.STREAMING
        myObjects.isEnabled = available && !inspection.isBusy && pendingInspect == null
        inspectBack.isEnabled = inspection.isOpen || pendingInspect != null
    }

    private fun fillPreview() = FrameLayout.LayoutParams(-1, -1)
    private fun dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()
    private fun text(value: String, size: Float) = TextView(this).apply {
        text = value
        textSize = size
        setTextColor(Color.WHITE)
    }

    private inner class BoxOverlay : View(this) {
        private var boxes: List<Box> = emptyList()
        private var tap: InspectRequest? = null
        private val outline = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(92, 255, 177)
            style = Paint.Style.STROKE
            strokeWidth = dp(2).toFloat()
        }
        private val back = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(13, 36, 29) }
        private val type = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 14 * resources.displayMetrics.scaledDensity
        }

        fun show(value: List<Box>) {
            if (value.size != boxes.size) detectionCount.text = "Detections: ${value.size}"
            boxes = value
            invalidate()
        }

        fun clear() = show(emptyList())

        fun cancelTap() { tap = null }

        private fun inspectBoxes(): List<VisionInspectBox> = boxes.mapNotNull { (box, label) ->
            VisionInspectCrop.clipped(box.left / width, box.top / height, box.right / width, box.bottom / height)
                ?.let { VisionInspectBox(label, it) }
        }

        override fun onTouchEvent(event: MotionEvent): Boolean {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    if (!inspect.isEnabled || width <= 0 || height <= 0) return false
                    val x = (event.x / width).coerceIn(0f, 1f)
                    val y = (event.y / height).coerceIn(0f, 1f)
                    // An overlay refresh during the tap must not turn a box hit into a background crop.
                    val visible = inspectBoxes()
                    tap = InspectRequest(x, y, visionInspectHit(x, y, visible),
                        visible.filter { it.label == "Person" }.map { it.crop })
                }
                MotionEvent.ACTION_UP -> {
                    val request = tap
                    cancelTap()
                    if (request != null) {
                        requestInspect(request)
                        performClick()
                    }
                }
                MotionEvent.ACTION_CANCEL -> cancelTap()
            }
            return true
        }

        override fun performClick(): Boolean = super.performClick()

        override fun onDraw(canvas: Canvas) {
            if (!canUseCamera() || latest?.age?.isFresh() != true) return
            val pad = dp(4).toFloat()
            for ((rect, label) in boxes) {
                canvas.drawRect(rect, outline)
                val labelWidth = type.measureText(label) + 2 * pad
                val height = type.descent() - type.ascent() + 2 * pad
                val x = rect.left.coerceAtMost((width - labelWidth).coerceAtLeast(0f))
                val y = (rect.top - height).coerceAtLeast(0f)
                canvas.drawRect(x, y, x + labelWidth, y + height, back)
                canvas.drawText(label, x + pad, y + pad - type.ascent(), type)
            }
        }
    }

    @OptIn(markerClass = [TransformExperimental::class])
    private class Session(val geometry: Geometry) {
        @Volatile var cancelled = false
        val proxyLock = Any()
        val executor = Executors.newSingleThreadExecutor { Thread(it, "VisionAnalyzer") }
        // KEEP_ONLY_LATEST bounds camera delivery; no second proxy or callback queue.
        val dispatch = VisionAnalysisDispatch(executor, SystemClock::elapsedRealtime, MAX_BOX_AGE_MS) { cancelled }
        val renderPending = AtomicBoolean()
        val inspectRequest = AtomicReference<InspectRequest?>()
        val frozen = AtomicReference<InspectCapture?>()
        val pixels = VisionCameraPixels()
        val transforms = ImageProxyTransformFactory().apply {
            isUsingCropRect = true
            isUsingRotationDegrees = true
        }
        var detector: VisionDetector? = null // Worker-only, including disposal.
        var analysisFailed = false // Worker-only; report failure at most once.
        var nextAnalysisAt = 0L
        var provider: ProcessCameraProvider? = null
        var preview: Preview? = null
        var analysis: ImageAnalysis? = null
        var removeObservers: (() -> Unit)? = null
    }

    internal class InspectionState : ViewModel() {
        val writeNotice = VisionInspectWriteNotice()
    }

    private class InspectRequest(val x: Float, val y: Float, val tapped: VisionInspectBox? = null,
        val visiblePeople: List<VisionInspectCrop> = emptyList())
    private class InspectCapture(val bitmap: Bitmap)
    private data class Geometry(val width: Int, val height: Int, val displayId: Int, val rotation: Int)
    private data class Box(val rect: RectF, val label: String)
    @OptIn(markerClass = [TransformExperimental::class])
    private data class Frame(val age: VisionFrameAge, val source: OutputTransform, val width: Int, val height: Int,
        val detections: List<VisionDetection>)

    private fun WindowInsets.getInsetsCompat(): android.graphics.Insets =
        if (android.os.Build.VERSION.SDK_INT >= 30) {
            getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
        } else {
            @Suppress("DEPRECATION")
            android.graphics.Insets.of(
                maxOf(systemWindowInsetLeft, displayCutout?.safeInsetLeft ?: 0),
                maxOf(systemWindowInsetTop, displayCutout?.safeInsetTop ?: 0),
                maxOf(systemWindowInsetRight, displayCutout?.safeInsetRight ?: 0),
                maxOf(systemWindowInsetBottom, displayCutout?.safeInsetBottom ?: 0),
            )
        }

    private companion object {
        const val CAMERA_PERMISSION = 100
        const val MIN_ANALYSIS_INTERVAL_MS = 100L
        const val MAX_BOX_AGE_MS = 750L
        const val INSPECT_TIMEOUT_MS = 1_500L
        const val IDLE = "Camera off. Tap Start when ready."
        const val RESIZED = "Preview changed. Tap Start to reopen the camera."
    }
}
