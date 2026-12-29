package com.aircue.android.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.aircue.android.R
import com.aircue.android.engine.EngineUiController
import com.aircue.android.engine.SessionPhase
import com.aircue.android.ui.components.AirCueMark
import com.aircue.android.ui.components.AirCueTabBar
import com.aircue.android.ui.components.FlashBanner
import com.aircue.android.ui.components.SafetyConfirmSheet
import com.aircue.android.ui.components.StatusPillBadge
import com.aircue.android.ui.screens.DiagnosticsScreen
import com.aircue.android.ui.screens.HomeScreen
import com.aircue.android.ui.screens.ModelConfigScreen
import com.aircue.android.ui.screens.PermissionsScreen
import com.aircue.android.ui.state.AirCueTab
import com.aircue.android.ui.theme.AirCueTheme
import com.aircue.android.ui.theme.AirCueThemeDefaults
import com.aircue.android.ui.theme.colorForPhase

/**
 * Root Jetpack Compose entry point for AirCue Android.
 * Strictly depends only on `EngineUiController` read-only StateFlows and callbacks.
 */
@Composable
fun AirCueApp(
    controller: EngineUiController,
    modifier: Modifier = Modifier
) {
    AirCueTheme {
        val palette = AirCueThemeDefaults.palette
        val homeState by controller.homeState.collectAsState()
        val permissionsState by controller.permissionsState.collectAsState()
        val modelConfigState by controller.modelConfigState.collectAsState()
        val diagnosticsState by controller.diagnosticsState.collectAsState()
        val pillState by controller.steeringPillState.collectAsState()
        val pendingConfirm by controller.pendingConfirm.collectAsState()

        var selectedTab by rememberSaveable { mutableStateOf(AirCueTab.HOME) }

        val isSessionLocked = homeState.isListening || homeState.sessionPhase in setOf(
            SessionPhase.THINKING,
            SessionPhase.EXECUTING,
            SessionPhase.REFLECTING
        )
        val hasMissingPermissions =
            !(permissionsState.accessibilitySettingOn && permissionsState.accessibilityConnected && !permissionsState.accessibilityZombie) ||
                !permissionsState.microphoneGranted ||
                !permissionsState.notificationsGranted

        // Predictive back friendly tab unwind (no legacy onBackPressed override)
        BackHandler(enabled = selectedTab != AirCueTab.HOME) {
            selectedTab = AirCueTab.HOME
        }

        Column(
            modifier = modifier
                .fillMaxSize()
                .background(palette.paper)
                .windowInsetsPadding(WindowInsets.safeDrawing)
        ) {
            // Compact Apple-native inspired header bar
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(9.dp)
            ) {
                AirCueMark(size = 26.dp)
                Text(
                    text = "AirCue",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.ink
                )
                StatusPillBadge(
                    text = homeState.sessionPhase.displayLabel,
                    dotColor = palette.colorForPhase(homeState.sessionPhase),
                    highlighted = homeState.sessionPhase != SessionPhase.IDLE
                )
                Spacer(Modifier.weight(1f))
                if (isSessionLocked) {
                    Surface(
                        onClick = controller::onEmergencyStop,
                        shape = CircleShape,
                        color = palette.statusStop
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 11.dp, vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp)
                        ) {
                            Icon(
                                painter = painterResource(R.drawable.ic_stop),
                                contentDescription = "紧急停止",
                                tint = Color.White,
                                modifier = Modifier.size(12.dp)
                            )
                            Text(
                                text = "急停",
                                style = MaterialTheme.typography.labelSmall,
                                color = Color.White,
                                fontWeight = FontWeight.SemiBold
                            )
                        }
                    }
                }
            }

            if (homeState.flashMessage.isNotBlank()) {
                FlashBanner(
                    message = homeState.flashMessage,
                    isError = false,
                    onDismiss = controller::onDismissFlash,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp)
                )
            }

            when (selectedTab) {
                AirCueTab.HOME -> HomeScreen(
                    state = homeState,
                    micLevel = pillState.micLevel,
                    audioRouteLabel = modelConfigState.audioRouteLabel,
                    onToggleListening = controller::onToggleListening,
                    onEmergencyStop = controller::onEmergencyStop,
                    onSubmitInstruction = controller::onSubmitTextInstruction,
                    onSetGuideMode = controller::onSetGuideMode,
                    onSetOverlayEnabled = controller::onSetOverlayEnabled,
                    onSetMuted = controller::onSetMuted,
                    onClearAnnotations = controller::onClearAnnotations,
                    onSwitchProfile = controller::onSwitchProfile,
                    onOpenModels = { selectedTab = AirCueTab.MODELS },
                    onOpenPermissions = { selectedTab = AirCueTab.PERMISSIONS },
                    onOpenDiagnostics = { selectedTab = AirCueTab.DIAGNOSTICS },
                    modifier = Modifier.weight(1f)
                )

                AirCueTab.MODELS -> {
                    DisposableEffect(Unit) {
                        onDispose { controller.onClearCalibrationOverlay() }
                    }
                    ModelConfigScreen(
                        state = modelConfigState,
                        isSessionLocked = isSessionLocked,
                        onSwitchProfile = controller::onSwitchProfile,
                        onCreateBlankProfile = controller::onCreateBlankProfile,
                        onDuplicateActiveProfile = controller::onDuplicateActiveProfile,
                        onDeleteProfile = controller::onDeleteProfile,
                        onSaveProfile = controller::onSaveProfile,
                        onToggleCoordinateMode = controller::onToggleCoordinateMode,
                        onSelectProvider = controller::onSelectProvider,
                        onMigrateArkSpeechToOfficial = controller::onMigrateArkSpeechToOfficial,
                        onLoginChatGptSubscription = controller::onLoginChatGptSubscription,
                        onCancelChatGptLogin = controller::onCancelChatGptLogin,
                        onLogoutChatGptSubscription = controller::onLogoutChatGptSubscription,
                        onRefreshChatGptModels = controller::onRefreshChatGptModels,
                        onRunCalibrationTest = controller::onRunCalibrationTest,
                        onReportCalibrationFeedback = controller::onReportCalibrationFeedback,
                        onAddMemory = controller::onAddMemory,
                        onDeleteMemory = controller::onDeleteMemory,
                        onClearMemories = controller::onClearMemories,
                        modifier = Modifier.weight(1f)
                    )
                }

                AirCueTab.PERMISSIONS -> PermissionsScreen(
                    state = permissionsState,
                    onAction = controller::onPermissionAction,
                    onRefresh = controller::onRefreshPermissions,
                    modifier = Modifier.weight(1f)
                )

                AirCueTab.DIAGNOSTICS -> DiagnosticsScreen(
                    state = diagnosticsState,
                    onCopyLogs = controller::onCopyDiagnosticsLogs,
                    onClearLogs = controller::onClearDiagnosticsLogs,
                    onClearDiskLogs = controller::onClearDiskLogs,
                    modifier = Modifier.weight(1f)
                )
            }

            AirCueTabBar(
                selectedTab = selectedTab,
                hasMissingPermissions = hasMissingPermissions,
                onSelect = { selectedTab = it },
                modifier = Modifier.padding(horizontal = 16.dp, vertical = 10.dp)
            )
        }

        val card = pendingConfirm
        if (card != null) {
            SafetyConfirmSheet(
                card = card,
                onDecision = controller::onConfirmDecision
            )
        }
    }
}
