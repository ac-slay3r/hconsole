"""Host contracts for the native My Objects write lifecycle and recovery UI."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest
from xml.etree import ElementTree

import test_vision_camera as camera
from test_app_lock_commit import CACHE, artifact
from test_vision_camera import ROOT, VISION


class VisionInspectStorageUiTest(unittest.TestCase):
    def setUp(self):
        self.ui = (VISION / 'VisionInspectUi.kt').read_text(encoding='utf-8')

    def section(self, name):
        match = re.search(rf'fun (?:<\w+> )?{name}\(', self.ui)
        if match is None:
            self.fail(f'missing {name}()')
        start = match.start()
        return re.split(r'\n    (?:private |override )?fun ', self.ui[start:], maxsplit=1)[0]

    def test_actual_delete_confirmation_keeps_replacement_and_reopens_library(self):
        wrapper = '''package com.hermesagent.hermes_android.vision
            @Suppress("UNUSED_PARAMETER")
            internal class DeleteWorker(private val captureStore: CaptureStore, private val library: Library) {
                private val captureWriteNotice = Notice()
                private val isBusy = false
                private lateinit var currentPage: Page
                var refreshed = false
                var notice = ""
                fun pressDelete() = currentPage.buttons.getValue("Delete permanently").invoke()
                private fun page(title: String, back: () -> Unit) = Page().also {
                    currentPage = it
                    refreshed = false
                    notice = ""
                }
                private fun label(text: String) = TextView(text)
                private fun status(page: Page, text: String) = TextView(text)
                private fun button(page: Page, text: String, action: () -> Unit) { page.buttons[text] = action }
                private fun dismiss() = Unit
                private fun back() = Unit
                private fun showSavedCapture(entry: VisionCaptureEntry) = Unit
                private fun edit(entry: VisionObjectEntry) = Unit
                private fun openSavedCaptures() = showCaptureGallery()
                private fun openLibrary() = showCaptureGallery()
                private fun showCaptureGallery(message: String? = null, verified: VisionCaptureGallery? = null) {
                    refreshed = verified == null
                    notice = message.orEmpty()
                }
                private fun captureWriteError(error: Throwable?, fallback: String, deleting: Boolean) = fallback
                private fun storeMessage(error: Throwable?, fallback: String) = fallback
                private fun <T> runWrite(status: TextView, pending: String, notice: Notice? = null,
                    task: (VisionObjectWriteLease) -> T, done: (Result<T>) -> Unit) {
                    done(runCatching { task(VisionObjectWriteLease()) })
                }
        '''
        with tempfile.TemporaryDirectory(prefix='vision-delete-source-') as output:
            source = Path(output) / 'DeleteWorker.kt'
            source.write_text(wrapper + self.section('confirmCaptureDelete') + self.section('confirmDelete') + '\n}',
                              encoding='utf-8')
            camera.VisionCameraContract().run_kotlin_contract(str(source), 'VisionDeleteUiHostTest.kt')

    def test_every_mutation_uses_the_page_owned_lease_at_commit(self):
        for method, args in (
            ('save', r'chosenName, chosenNotes, reference\.vector, jpeg, entry\?\.id, '),
            ('edit', r'entry\.id, newName, newNotes, '),
            ('deleteIfUnchanged', r'entry, '),
        ):
            with self.subTest(method=method):
                self.assertEqual(self.ui.count(f'library.{method}('), 1)
                self.assertTrue(re.search(rf'library\.{method}\(\s*{args}lease = lease,?\s*\)', self.ui),
                                f'{method} must pass its lease as the last named argument')
        self.assertNotIn('library.delete(', self.ui)
        write = self.section('runWrite')
        self.assertIn('VisionObjectWriteLease()', write)
        self.assertIn('pageWrite =', write)
        self.assertIn('run(task =', write)

    def test_back_revokes_unclaimed_write_and_waits_for_a_claimed_write(self):
        back = self.section('back')
        self.assertIn('.revoke()', back)
        self.assertLess(back.index('.revoke()'), back.index('backAction()'))
        self.assertIn('return', back[back.index('.revoke()'):back.index('backAction()')])
        self.assertIn('Wait before leaving', back)
        for page in ('showReview', 'chooseExistingObject', 'edit', 'confirmDelete'):
            self.assertIn('::back', self.section(page))

    def test_window_loss_retires_write_without_publishing_stale_result(self):
        activity = (VISION / 'VisionActivity.kt').read_text(encoding='utf-8')
        self.assertRegex(activity, r'if \(!hasFocus\) stopForForegroundLoss\(\)')
        self.assertIn('inspection.dismiss()', activity)
        dismiss = self.section('dismiss')
        self.assertIn('retirePageWrite()', dismiss)
        self.assertLess(dismiss.index('retirePageWrite()'), dismiss.index('removePanel()'))
        self.assertIn('writeNotice.retire(write.lease)', self.section('retirePageWrite'))
        self.assertIn('may have finished', self.ui)
        self.assertRegex(self.ui, r'if \(generation == \w+ && foreground\(\) && isOpen\) done\(result\)')

    def test_rotation_keeps_warning_until_verified_list_acknowledgement(self):
        activity = (VISION / 'VisionActivity.kt').read_text(encoding='utf-8')
        self.assertTrue('ViewModelProvider(this)[InspectionState::class.java]' in activity,
                        'The warning needs to outlive the old Activity UI')
        self.assertRegex(activity, r'VisionInspectUi\(this, host, root, ::canUseCamera, inspectionState\.writeNotice,\s*'
                         r'captureWriteNotice = inspectionState\.captureWriteNotice,\s*onScanAgain = ::startFromUser\)')
        self.assertNotIn('checkAfterInterruptedWrite', self.ui)
        library = self.section('showCaptureGallery')
        self.assertLess(library.index('writeNotice.needsReadback'), library.index('library.entries()'))
        self.assertRegex(library, r'if \(entries != null && warning != null\) \{\s*val acknowledge = button\([^\n]+\)\s*acknowledge.setOnClickListener \{\s*if \(foreground\(\) && !isBusy\) \{\s*writeNotice.acknowledgeReadback\(')

    def test_direct_save_retry_routes_to_readback_before_copy_or_storage(self):
        new = self.section('showReview').split('save.setOnClickListener', 1)[1]
        append = self.section('chooseExistingObject')
        self.assertLess(new.index('if (showReadbackBeforeSaving()) return'), new.index('submit('))
        self.assertLess(append.index('if (showReadbackBeforeSaving()) return'), append.index('page("Add another view"'))
        self.assertIn('submit(active, reference, selected, result)', append)
        submit = self.section('submit')
        for action in ('active.savedJpeg', 'runWrite(', 'library.save('):
            self.assertLess(submit.index('if (showReadbackBeforeSaving()) return'), submit.index(action))
        route = self.section('showReadbackBeforeSaving')
        self.assertIn('if (!writeNotice.needsReadback) return false', route)
        self.assertLess(route.index('dismiss()'), route.index('openLibrary()'))

    def test_rotation_notice_at_the_real_store_commit_boundary(self):
        java_home = os.environ.get('JAVA_HOME')
        java = str(Path(java_home) / 'bin/java') if java_home else shutil.which('java')
        if java is None:
            self.fail('Use android-dev or set JAVA_HOME')
        settings = (ROOT / 'android/settings.gradle.kts').read_text(encoding='utf-8')
        match = re.search(r'id\("org.jetbrains.kotlin.android"\) version "([^"]+)"', settings)
        if match is None:
            self.fail('Project Kotlin version missing')
        version = match[1]
        compiler = ('org.jetbrains.kotlin', 'kotlin-compiler-embeddable', version)
        pom = ElementTree.parse(artifact(*compiler, 'pom'))
        ns = {'m': 'http://maven.apache.org/POM/4.0.0'}
        jars = [artifact(*compiler)]
        jars.extend(artifact(*(dep.findtext(f'm:{field}', namespaces=ns)
                               for field in ('groupId', 'artifactId', 'version')))
                    for dep in pom.findall('m:dependencies/m:dependency', ns))
        jars.append(sorted((CACHE / 'org.jetbrains/annotations').glob('*/*/annotations-*.jar'))[-1])
        cp = os.pathsep.join(map(str, jars))
        sources = [VISION / name for name in ('VisionObjectLibrary.kt', 'VisionObjectLibraryWriteLease.kt',
                                               'VisionObjectMatching.kt', 'VisionInspectWriteNotice.kt')]
        sources += [ROOT / 'tool/qa' / name for name in ('VisionObjectLibraryContextStub.kt',
                                                          'VisionInspectWriteNoticeTest.kt')]
        with tempfile.TemporaryDirectory(prefix='vision-inspect-write-jvm-') as output:
            subprocess.run([java, '-cp', cp, 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
                            '-no-stdlib', '-no-reflect', '-classpath', cp, '-d', output,
                            *map(str, sources)], check=True)
            subprocess.run([java, '-Djava.io.tmpdir=' + output, '-cp', output + os.pathsep + cp,
                            'com.hermesagent.hermes_android.vision.VisionInspectWriteNoticeTestKt'], check=True)

    def test_storage_errors_explain_distinct_next_steps(self):
        message = self.section('storeMessage')
        self.assertIn('VisionObjectStoreException', message)
        self.assertIn('.kind', message)
        for kind, action in (
            ('VIEW_LIMIT', 'different object'),
            ('OBJECT_LIMIT', 'existing object'),
            ('STORAGE_LIMIT', 'free space'),
            ('CORRUPT', 'Reset My Objects'),
            ('UNRECOGNIZED_SCHEMA', 'saved data was kept'),
            ('INCOMPATIBLE', 'compatible app version'),
            ('CANCELLED', 'before it was committed'),
        ):
            with self.subTest(kind=kind):
                self.assertRegex(message, rf'{kind}"? -> "[^"\n]*{action}')
        self.assertIn('else -> fallback', message)
        self.assertIn('storeMessage(referenceResult.exceptionOrNull()', self.section('showCaptureGallery'))
        for page in ('matchCrop', 'submit', 'edit', 'confirmDelete', 'confirmReset'):
            self.assertIn('storeMessage(outcome.exceptionOrNull()', self.section(page))

    def test_failed_claimed_reset_can_retry_against_the_fresh_confirmed_snapshot(self):
        # A failed claimed reset may leave only the unreadable snapshot, so the normal
        # successful list readback cannot be acknowledged before that exact file is reset.
        self.assertIn('if (entries != null && warning != null)', self.section('showCaptureGallery'))
        reset = self.section('confirmReset')
        self.assertIn('resetConfirmation = confirmation', reset)
        self.assertIn('library.reset(lease = lease, confirmation = confirmation)', reset)
        self.assertIn('if (outcome.isSuccess) openLibrary()', reset)
        guard = self.section('runWrite')
        self.assertIn('resetConfirmation: VisionObjectLibrary.ResetConfirmation? = null', guard)
        self.assertIn('resetConfirmation == null && showReadbackBeforeSaving()', guard)
        self.assertEqual(self.ui.count('resetConfirmation = confirmation'), 1)

    def test_only_corrupt_or_unrecognized_library_offers_reset_and_confirmation_defaults_to_preserve(self):
        library = self.section('showCaptureGallery')
        self.assertIn('val confirmation = error?.resetConfirmation', library)
        self.assertRegex(library, r'if \(confirmation != null &&\s*\(failure == VisionObjectFailure\.CORRUPT \|\| failure == VisionObjectFailure\.UNRECOGNIZED_SCHEMA\)\) \{\s*button\(rows, "Reset My Objects"\) \{ confirmReset\(confirmation\) \}')
        self.assertNotIn('INCOMPATIBLE', library)
        self.assertNotIn('library.reset(', library)
        reset = self.section('confirmReset')
        self.assertIn('permanently erase all saved local crops', reset)
        self.assertIn('This cannot be undone.', reset)
        self.assertLess(reset.index('button(page, "Keep saved data", ::back)'), reset.index('button(page, "Reset permanently"'))
        self.assertRegex(reset, r'button\(page, "Reset permanently"\) \{\s*runWrite\(')
        self.assertIn('library.reset(lease = lease, confirmation = confirmation)', reset)
        self.assertIn('reopen My Objects', reset)
        self.assertEqual(self.ui.count('library.reset('), 1)
