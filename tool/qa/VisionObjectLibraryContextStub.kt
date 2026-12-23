package android.content

import java.io.File

// Host-only stand-in; the actual library uses only Context's no-backup directory.
class Context(val noBackupFilesDir: File)
