package com.hermesagent.hermes_android.vision

import android.Manifest
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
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
import android.view.TextureView
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewGroup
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
import androidx.camera.core.ViewPort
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
    private lateinit var cancelCapture: Button
    private lateinit var inspect: Button
    private lateinit var captureButton: Button
    private lateinit var reviewFrozen: Button
    private lateinit var library: Button
    private lateinit var inspection: VisionInspectUi
    private var frozenPreview: FrozenPreview? = null
    private var pendingCapture: FrozenCapture? = null
    private val inspectBack = object : OnBackPressedCallback(false) {
        override fun handleOnBackPressed() {
            if (inspection.isOpen) inspection.back() else stopSession(IDLE)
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
        overlay.show(emptyList())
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
        header.addView(text("Tap the preview or use Check center to freeze and crop.", 14f))
        header.addView(text("On-device only. Only crops you explicitly save are kept.", 14f))
        root.addView(header)

        previewHost = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
            addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> checkGeometry() }
        }
        overlay = BoxOverlay().apply { importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO }
        previewHost.addView(overlay, fillPreview())
        installPreview()
        root.addView(BoundedPreviewViewport().apply { addView(previewHost, ViewGroup.LayoutParams(-1, -1)) },
            LinearLayout.LayoutParams(-1, 0, 1f))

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
            if (active != null && frame != null) render(active, frame) else overlay.show(emptyList())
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
        cancelCapture = Button(this).apply {
            text = "Cancel capture"
            visibility = View.INVISIBLE
            setOnClickListener { stopSession(IDLE) }
        }
        actions.addView(start, LinearLayout.LayoutParams(0, -2, 1f))
        actions.addView(FrameLayout(this).apply {
            // INVISIBLE children still take part in measurement. Reserve the larger
            // wrapped label before entering frozen state, including at large font scales.
            addView(stop, FrameLayout.LayoutParams(-1, -2))
            addView(cancelCapture, FrameLayout.LayoutParams(-1, -2))
        }, LinearLayout.LayoutParams(0, -2, 1f))
        controls.addView(actions)
        val objectActions = LinearLayout(this)
        inspect = Button(this).apply {
            text = "Check center"
            contentDescription = "Check center of camera preview"
            minHeight = dp(48)
            setOnClickListener { capturePreview(this@VisionActivity.overlay.centerRequest()) }
        }
        captureButton = Button(this).apply {
            text = "Capture"
            minHeight = dp(48)
            setOnClickListener { capturePreview() }
        }
        reviewFrozen = Button(this).apply {
            text = "Review frozen frame"
            minHeight = dp(48)
            visibility = View.INVISIBLE
            setOnClickListener { openFrozenReview() }
        }
        library = Button(this).apply {
            text = "Library"
            minHeight = dp(48)
            setOnClickListener { openLibrary() }
        }
        objectActions.addView(inspect, LinearLayout.LayoutParams(0, -2, 1f))
        objectActions.addView(captureButton, LinearLayout.LayoutParams(0, -2, 1f))
        controls.addView(FrameLayout(this).apply {
            // Both actions stay measured, so freezing cannot change the preview geometry.
            addView(objectActions, FrameLayout.LayoutParams(-1, -2))
            addView(reviewFrozen, FrameLayout.LayoutParams(-1, -2))
        })
        controls.addView(library, LinearLayout.LayoutParams(-1, -2))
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
        inspection = VisionInspectUi(this, host, root, ::canUseCamera, inspectionState.writeNotice,
            captureWriteNotice = inspectionState.captureWriteNotice,
            onScanAgain = ::startFromUser) { updateControls() }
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

    private fun startFromUser(dismissReview: (() -> Unit)? = null) {
        if (!canUseCamera() || session != null || closingSession || pendingCapture != null || permissionPending ||
            inspection.isOpen != (dismissReview != null)) return
        val (geometry, viewPort) = startViewport() ?: run {
            if (dismissReview == null) status.text = "Preview is not ready. Tap Start again."
            updateControls()
            return
        }
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            if (dismissReview != null) {
                updateControls()
                return
            }
            permissionPending = true
            updateControls()
            requestPermissions(arrayOf(Manifest.permission.CAMERA), CAMERA_PERMISSION)
            return
        }
        dismissReview?.invoke()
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
                    val viewSurfaceProvider = previewView.surfaceProvider
                    val preview = Preview.Builder()
                        .setTargetRotation(geometry.rotation)
                        .setResolutionSelector(ResolutionSelector.Builder().setResolutionFilter { sizes, _ ->
                            sizes.filter { VisionSnapshotLimits.acceptRaw(it.width, it.height) }
                        }.build())
                        .build()
                    preview.setSurfaceProvider { request ->
                        val size = request.resolution
                        if (session !== active || !canUseCamera() || !VisionSnapshotLimits.acceptRaw(size.width, size.height)) {
                            request.willNotProvideSurface()
                            if (session === active) stopSession("Rear camera preview is unavailable.")
                        } else {
                            viewSurfaceProvider.onSurfaceRequested(request)
                        }
                    }
                    val analysis = ImageAnalysis.Builder()
                        .setTargetRotation(geometry.rotation)
                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_RGBA_8888)
                        .setResolutionSelector(
                            ResolutionSelector.Builder().setResolutionStrategy(
                                ResolutionStrategy(Size(640, 480), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER),
                            ).setResolutionFilter { sizes, _ ->
                                sizes.filter { VisionSnapshotLimits.acceptRaw(it.width, it.height) }
                            }.build(),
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
                            status.text = LIVE
                        } else {
                            overlay.cancelTap()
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
        if (session != null || pendingCapture != null) "Camera stopped. Tap Start to resume." else null,
    ).also { inspection.dismiss() }

    private fun openLibrary() {
        if (!canUseCamera() || !library.isEnabled) return
        stopSession(IDLE)
        inspection.openLibrary()
    }

    private fun stopSession(message: String?, frozen: FrozenCapture? = null) {
        val active = session
        if (frozen == null) clearFrozenCapture()
        overlay.cancelTap()
        session = null
        latest = null
        main.removeCallbacks(expireFrame)
        overlay.clear()
        if (message != null) status.text = message
        if (active != null) {
            closingSession = true
            active.cancelled = true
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
                    try {
                        if (frozen != null) detectFrozen(active, frozen)
                    } finally {
                        active.detector?.close()
                    }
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
            val (source, bitmap, age) = synchronized(active.proxyLock) {
                active.dispatch.readFresh(image::close) { age ->
                    val began = SystemClock.elapsedRealtime()
                    if (active.analysisFailed || began < active.nextAnalysisAt ||
                        !VisionSnapshotLimits.acceptRaw(image.width, image.height)) return@readFresh null
                    active.nextAnalysisAt = began + MIN_ANALYSIS_INTERVAL_MS
                    AnalysisInput(active.transforms.getOutputTransform(image), active.pixels.read(image), age)
                }
            } ?: return
            if (active.cancelled || !age.isFresh()) return
            val detector = active.detector ?: VisionDetector(applicationContext).also { active.detector = it }
            if (active.cancelled || !age.isFresh()) return
            val detections = detector.detect(bitmap)
            if (active.cancelled || !age.isFresh()) return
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

    private fun capturePreview(tap: VisionPreviewTap? = null) {
        val active = session ?: return
        if (!canUseCamera() || !captureButton.isEnabled || inspection.isOpen || geometry() != active.geometry ||
            geometry(previewHost) != active.geometry ||
            previewView.previewStreamState.value != PreviewView.StreamState.STREAMING) return

        // CameraX 1.5.3 may return a raw texture before the preview transform is ready.
        // TextureView readback can also latch a newer frame than the one on screen. Treat
        // this as a new still, not evidence of the frame or object visible at the tap.
        val bounds = previewSnapshotBounds()
        val snapshot = if (bounds != null && previewView.outputTransform != null) {
            try { previewView.bitmap } catch (_: RuntimeException) { null }
        } else null
        if (bounds == null || snapshot == null) {
            status.text = SNAPSHOT_UNAVAILABLE
            return
        }
        val visible = VisionVisibleSnapshot.select(active.geometry.width, active.geometry.height,
            snapshot.width, snapshot.height, bounds)
        val clipped = if (visible != null && snapshot.config == Bitmap.Config.ARGB_8888) {
            val crop = visible.crop
            try {
                Bitmap.createBitmap(snapshot, crop.left, crop.top, crop.width, crop.height)
            } catch (_: RuntimeException) { null }
        } else null
        if (clipped !== snapshot) snapshot.recycle()
        if (visible == null || clipped == null) {
            status.text = SNAPSHOT_UNAVAILABLE
            return
        }
        // A failed texture read can still return a correctly sized blank bitmap.
        if (!snapshotHasSignal(clipped)) {
            clipped.recycle()
            status.text = SNAPSHOT_UNAVAILABLE
            return
        }

        val capture = FrozenCapture(active.geometry, clipped, visible, tap)
        pendingCapture = capture
        showFrozenCapture(capture)
        // Camera off before still inference. The executor can reuse its own warmed detector
        // but the live analyzer never supplies the frame or detection list for review.
        stopSession("Frame frozen. Checking this image…", frozen = capture)
    }

    private fun previewSnapshotBounds(): VisionPreviewRect? {
        val view = previewView
        if (!view.isShown || !view.isHardwareAccelerated || view.windowVisibility != View.VISIBLE || !view.matrix.isIdentity ||
            view.alpha != 1f || view.scrollX != 0 || view.scrollY != 0 || !view.clipChildren ||
            view.scaleType != PreviewView.ScaleType.FILL_CENTER ||
            view.implementationMode != PreviewView.ImplementationMode.COMPATIBLE ||
            view.left != overlay.left || view.top != overlay.top ||
            view.width != overlay.width || view.height != overlay.height) return null
        val texture = view.getChildAt(0) as? TextureView ?: return null
        if (!texture.isShown || !texture.isAvailable || texture.alpha != 1f || texture.clipBounds != null) return null
        if (!VisionSnapshotLimits.canReadBack(view.width, view.height, texture.width, texture.height)) return null
        val bounds = Rect()
        if (!view.getLocalVisibleRect(bounds)) return null
        view.clipBounds?.let { if (!bounds.intersect(it)) return null }
        return VisionPreviewRect(bounds.left, bounds.top, bounds.right, bounds.bottom)
    }

    private fun snapshotHasSignal(bitmap: Bitmap): Boolean {
        val row = IntArray(bitmap.width)
        for (y in 0 until bitmap.height) {
            bitmap.getPixels(row, 0, row.size, 0, y, row.size, 1)
            if (row.any(::visionSnapshotPixelHasSignal)) return true
        }
        return false
    }

    private fun showFrozenCapture(capture: FrozenCapture) {
        val view = FrozenPreview(capture).apply { importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO }
        frozenPreview = view
        previewHost.addView(view, fillPreview())
        // This confirms HWUI submitted the draw, not that the display has scanned it out.
        // The separate Review press lets the user inspect the still before selection.
        previewHost.viewTreeObserver.registerFrameCommitCallback(view.frameCommit)
    }

    private fun clearFrozenCapture() {
        val capture = pendingCapture ?: return
        pendingCapture = null
        capture.cancelled = true
        capture.review.cancel()?.bitmap?.recycle()
        // Android's renderer can still reference pixels from the last draw; drop our reference
        // rather than recycling its bitmap. Only the unshown review copy can be recycled.
        frozenPreview?.let {
            previewHost.viewTreeObserver.unregisterFrameCommitCallback(it.frameCommit)
            previewHost.removeView(it)
        }
        frozenPreview = null
    }

    private fun detectFrozen(active: Session, capture: FrozenCapture) {
        if (capture.cancelled) return
        val prepared = try {
            val detector = active.detector ?: VisionDetector(applicationContext).also { active.detector = it }
            if (capture.cancelled) return
            val boxes = detector.detect(capture.bitmap).mapNotNull {
                VisionInspectCrop.clipped(it.left, it.top, it.right, it.bottom)?.let { crop ->
                    VisionInspectBox(it.label, crop)
                }
            }
            if (capture.cancelled) return
            capture.bitmap.copy(Bitmap.Config.ARGB_8888, false)?.let { PreparedReview(it, boxes) }
        } catch (_: Exception) {
            null
        }
        if (capture.cancelled) {
            prepared?.bitmap?.recycle()
            return
        }
        if (!main.post {
            if (pendingCapture !== capture || !canUseCamera()) {
                prepared?.bitmap?.recycle()
                return@post
            }
            if (geometry(previewHost) != capture.geometry) {
                prepared?.bitmap?.recycle()
                stopSession(RESIZED)
            } else if (prepared == null) {
                stopSession("Could not check the capture. Tap Start to try again.")
            } else {
                if (!capture.review.complete(prepared)) prepared.bitmap.recycle()
                updateControls()
            }
        }) prepared?.bitmap?.recycle()
    }

    private fun openFrozenReview() {
        val capture = pendingCapture ?: return
        if (!canUseCamera() || inspection.isOpen || inspection.isBusy || geometry(previewHost) != capture.geometry) return
        val prepared = capture.review.claim() ?: return
        val focus = capture.tap?.let(capture.visible::focus)
        clearFrozenCapture()
        status.text = IDLE
        // A pre-freeze tap is only a spatial hint. Never preselect a detection in this still.
        inspection.openBatchReview(prepared.bitmap, prepared.boxes, focus, expectedLabel = null,
            forceManual = capture.tap != null)
        updateControls()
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
            addOnLayoutChangeListener { view, _, _, _, _, _, _, _, _ ->
                if (previewView === view) checkGeometry()
                // isLaidOut may not be set until the layout callback returns.
                view.post {
                    if (previewView === view && !isDestroyed) updateControls()
                }
            }
        }
        previewHost.addView(previewView, 0, fillPreview())
    }

    private fun checkGeometry() {
        val frozen = pendingCapture
        val expected = frozen?.geometry ?: session?.geometry ?: return
        val actual = if (frozen != null) geometry(previewHost) else geometry()
        if (actual != expected) stopSession(RESIZED)
    }

    private fun geometry(view: View = previewView): Geometry? {
        val display = view.display ?: return null
        val width = view.width
        val height = view.height
        return if (width > 0 && height > 0) Geometry(width, height, display.displayId, display.rotation) else null
    }

    private fun startViewport(): Pair<Geometry, ViewPort>? {
        if (!previewView.isLaidOut || previewView.visibility != View.VISIBLE) return null
        val geometry = geometry() ?: return null
        val viewPort = previewView.viewPort ?: return null
        return geometry to viewPort
    }

    private fun updateControls() {
        val available = canUseCamera() && !inspection.isOpen
        val cameraReady = canUseCamera() && !permissionPending && !closingSession && session == null &&
            pendingCapture == null && startViewport() != null
        start.isEnabled = available && cameraReady
        inspection.setScanAgainReady(cameraReady && !inspection.isBusy &&
            checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED)
        val frozen = pendingCapture
        stop.visibility = if (frozen == null) View.VISIBLE else View.INVISIBLE
        stop.isEnabled = available && session != null && frozen == null
        cancelCapture.visibility = if (frozen == null) View.INVISIBLE else View.VISIBLE
        cancelCapture.isEnabled = available && frozen != null
        inspect.isEnabled = available && !inspection.isBusy && pendingCapture == null && session != null &&
            previewView.previewStreamState.value == PreviewView.StreamState.STREAMING
        captureButton.isEnabled = inspect.isEnabled
        inspect.visibility = if (frozen == null) View.VISIBLE else View.INVISIBLE
        captureButton.visibility = inspect.visibility
        reviewFrozen.visibility = if (frozen == null) View.INVISIBLE else View.VISIBLE
        reviewFrozen.isEnabled = available && frozen?.review?.isReady == true
        if (reviewFrozen.isEnabled) status.text = "Frame frozen. Review this image before choosing crops."
        library.isEnabled = available && !inspection.isBusy && pendingCapture == null
        inspectBack.isEnabled = inspection.isOpen || pendingCapture != null
        overlay.invalidate()
    }

    private fun fillPreview() = FrameLayout.LayoutParams(-1, -1)
    private fun dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()
    private fun text(value: String, size: Float) = TextView(this).apply {
        text = value
        textSize = size
        setTextColor(Color.WHITE)
    }

    private inner class BoundedPreviewViewport : ViewGroup(this) {
        override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
            val width = MeasureSpec.getSize(widthMeasureSpec)
            val height = MeasureSpec.getSize(heightMeasureSpec)
            setMeasuredDimension(width, height)
            val (w, h) = VisionSnapshotLimits.fitViewport(width, height)
            previewHost.measure(MeasureSpec.makeMeasureSpec(w, MeasureSpec.EXACTLY),
                MeasureSpec.makeMeasureSpec(h, MeasureSpec.EXACTLY))
        }

        override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
            val w = previewHost.measuredWidth
            val h = previewHost.measuredHeight
            val x = (width - w) / 2
            val y = (height - h) / 2
            previewHost.layout(x, y, x + w, y + h)
        }
    }

    private inner class FrozenPreview(private val capture: FrozenCapture) : View(this) {
        private var drewStill = false
        val frameCommit = Runnable {
            if (drewStill && pendingCapture === capture && canUseCamera()) {
                capture.review.markSubmitted()
                updateControls()
            }
        }

        override fun onDraw(canvas: Canvas) {
            if (capture.cancelled || !canUseCamera() || width != capture.geometry.width ||
                height != capture.geometry.height) return
            val crop = capture.visible.crop
            canvas.drawBitmap(capture.bitmap, null, Rect(crop.left, crop.top, crop.right, crop.bottom), null)
            drewStill = true
        }
    }

    private inner class BoxOverlay : View(this) {
        private val boxes = VisionOverlayBoxes<Box>()
        private var tap: VisionPreviewTap? = null
        private val tapSlop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
        private val outline = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(92, 255, 177)
            style = Paint.Style.STROKE
            strokeWidth = dp(2).toFloat()
        }
        private val centerRing = Paint(outline).apply { color = Color.WHITE }
        private val centerRim = Paint(centerRing).apply {
            color = Color.BLACK
            strokeWidth = dp(4).toFloat()
        }
        private val back = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.rgb(13, 36, 29) }
        private val type = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 14 * resources.displayMetrics.scaledDensity
        }

        fun show(value: List<Box>) {
            if (value.size != boxes.queuedCount) detectionCount.text = "Detections: ${value.size}"
            boxes.queue(value, width, height)
            invalidate()
        }

        fun clear() {
            show(emptyList())
            boxes.clear()
        }

        fun cancelTap() { tap = null }
        fun centerRequest() = VisionPreviewTap(width / 2f, height / 2f)

        private fun staysWithinTapSlop(event: MotionEvent, request: VisionPreviewTap): Boolean {
            val downX = request.x
            val downY = request.y
            fun isAllowed(x: Float, y: Float): Boolean {
                val dx = x - downX
                val dy = y - downY
                return x in 0f..width.toFloat() && y in 0f..height.toFloat() &&
                    dx * dx + dy * dy <= tapSlop * tapSlop
            }
            // Android may batch movement samples into a single event.
            for (i in 0 until event.historySize) {
                if (!isAllowed(event.getHistoricalX(i), event.getHistoricalY(i))) return false
            }
            return isAllowed(event.x, event.y)
        }

        override fun onTouchEvent(event: MotionEvent): Boolean {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    if (!inspect.isEnabled || width <= 0 || height <= 0) return false
                    // Retain only the touch location, not a live box from an unproven frame.
                    tap = VisionPreviewTap(event.x, event.y)
                }
                MotionEvent.ACTION_MOVE -> {
                    val request = tap ?: return true
                    if (!staysWithinTapSlop(event, request)) cancelTap()
                }
                MotionEvent.ACTION_UP -> {
                    val request = tap
                    cancelTap()
                    if (request != null && staysWithinTapSlop(event, request)) {
                        capturePreview(request)
                        performClick()
                    }
                }
                MotionEvent.ACTION_POINTER_DOWN, MotionEvent.ACTION_CANCEL -> cancelTap()
            }
            return true
        }

        override fun performClick(): Boolean = super.performClick()

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            cancelTap()
            clear()
        }

        override fun onDetachedFromWindow() {
            cancelTap()
            clear()
            super.onDetachedFromWindow()
        }

        override fun onDraw(canvas: Canvas) {
            if (!canUseCamera()) {
                boxes.forgetDrawn()
                return
            }
            if (inspect.isEnabled) {
                val radius = dp(9).toFloat()
                canvas.drawCircle(width / 2f, height / 2f, radius, centerRim)
                canvas.drawCircle(width / 2f, height / 2f, radius, centerRing)
            }
            val pad = dp(4).toFloat()
            boxes.draw(width, height, latest?.age?.isFresh() == true) { (rect, label) ->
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
        val captureWriteNotice = VisionInspectWriteNotice()
    }

    private data class PreparedReview(val bitmap: Bitmap, val boxes: List<VisionInspectBox>)
    private class FrozenCapture(val geometry: Geometry, bitmap: Bitmap, val visible: VisionVisibleSnapshot,
        val tap: VisionPreviewTap?) {
        val review = VisionFrozenReview<Bitmap, PreparedReview>(bitmap)
        val bitmap get() = review.pixels
        @Volatile var cancelled = false
    }
    @OptIn(markerClass = [TransformExperimental::class])
    private data class AnalysisInput(val source: OutputTransform, val bitmap: Bitmap, val age: VisionFrameAge)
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
        const val SNAPSHOT_UNAVAILABLE = "Could not freeze a camera frame. Try again."
        const val IDLE = "Camera off. Tap Start when ready."
        const val LIVE = "Camera on · tap Capture or the preview"
        const val RESIZED = "Preview changed. Tap Start to reopen the camera."
    }
}
