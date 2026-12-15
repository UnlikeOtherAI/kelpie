package com.kelpie.browser.ui

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.width
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.kelpie.browser.browser.AddressSync
import com.kelpie.browser.browser.TypedAddresses

@Composable
internal fun AddressSyncControls() {
    val connected by AddressSync.connected.collectAsState()
    val failed by AddressSync.failed.collectAsState()
    var choosing by remember { mutableStateOf(false) }
    val create =
        rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/json")) { uri ->
            uri?.let(AddressSync::connect)
        }
    val open =
        rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
            uri?.let(AddressSync::connect)
        }

    LaunchedEffect(Unit) { AddressSync.requestSync() }
    Row(verticalAlignment = Alignment.CenterVertically) {
        TextButton(onClick = {
            if (connected) AddressSync.disconnect() else choosing = true
        }) {
            Text(if (connected) "Disconnect address sync" else "Sync addresses")
        }
        if (failed) {
            Spacer(Modifier.width(8.dp))
            Text("Use a writable address file in Google Drive.", style = MaterialTheme.typography.bodySmall)
        }
    }
    if (choosing) {
        AlertDialog(
            onDismissRequest = { choosing = false },
            title = { Text("Sync addresses") },
            text = { Text("Create an address file in your Google Drive, then open that file on your other Android devices.") },
            confirmButton = {
                TextButton(onClick = {
                    choosing = false
                    create.launch(TypedAddresses.FILE_NAME)
                }) { Text("Create file") }
            },
            dismissButton = {
                TextButton(onClick = {
                    choosing = false
                    open.launch(arrayOf("application/json", "application/octet-stream"))
                }) { Text("Open existing file") }
            },
        )
    }
}
