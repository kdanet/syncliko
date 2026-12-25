package com.syncliko.android.ui

import android.app.Activity
import android.app.KeyguardManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.retain.retain
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import com.syncliko.android.R

/** Runs something once whoever holds the phone has shown that it's theirs. */
fun interface OwnerCheck {
    fun then(action: () -> Unit)
}

/**
 * Asks for the fingerprint or the PIN before devices are added or removed: a phone snatched while unlocked shouldn't be enough to
 * bring in another device or to throw the others out. Without a screen lock there's nothing to ask for.
 */
@Composable
fun rememberOwnerCheck(): OwnerCheck {
    val context = LocalContext.current
    val title = stringResource(R.string.owner_check)
    // Android's own screen covers ours meanwhile.
    var waiting by retain { mutableStateOf<(() -> Unit)?>(null) }
    val check = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val action = waiting
        waiting = null
        if (result.resultCode == Activity.RESULT_OK) action?.invoke()
    }
    return OwnerCheck { action ->
        // Its successor, BiometricPrompt, needs a permission that nobody has agreed to.
        @Suppress("DEPRECATION")
        val ask = context.getSystemService(KeyguardManager::class.java).createConfirmDeviceCredentialIntent(title, null)
        if (ask == null) action() else {
            waiting = action
            check.launch(ask)
        }
    }
}
