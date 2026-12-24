package com.syncliko.android.files

import android.app.Activity
import android.app.DownloadManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.widget.Toast
import com.syncliko.android.R

/**
 * Opens a received file in whatever app is there for it, for the list in the app and for the notification, which isn't allowed to
 * start anything but an activity. Has no window of its own.
 */
class OpenFileActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val file = intent.data
        if (file != null && savedInstanceState == null) open(file)
        finish()
    }

    private fun open(file: Uri) {
        if (contentResolver.nameAndSize(file).first == null) {
            Toast.makeText(this, R.string.file_gone, Toast.LENGTH_SHORT).show()
            return
        }
        val type = contentResolver.getType(file) ?: UNKNOWN_TYPE
        val view = Intent(Intent.ACTION_VIEW).setDataAndType(file, type).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        // An app package can't be installed from here: that takes a permission Syncliko has no other use for.
        if (type != APP_PACKAGE && start(view)) return
        if (!start(Intent(DownloadManager.ACTION_VIEW_DOWNLOADS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))) {
            Toast.makeText(this, R.string.file_no_app, Toast.LENGTH_SHORT).show()
        }
    }

    private fun start(intent: Intent): Boolean = try {
        startActivity(intent)
        true
    } catch (_: ActivityNotFoundException) {
        false
    } catch (_: SecurityException) {
        false
    }

    companion object {
        private const val APP_PACKAGE = "application/vnd.android.package-archive"

        fun intent(context: Context, file: Uri): Intent =
            Intent(context, OpenFileActivity::class.java).setData(file).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    }
}
