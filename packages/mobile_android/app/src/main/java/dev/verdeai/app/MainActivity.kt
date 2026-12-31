package dev.verdeai.app

import android.content.Intent
import android.os.Bundle
import android.view.WindowManager
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import dev.verdeai.core.Config
import dev.verdeai.core.CoreHost
import dev.verdeai.core.EffectExecutor

class MainActivity : ComponentActivity() {
    private lateinit var hosts: HostsModel
    private lateinit var browse: BrowseModel
    private var pushDirectory: HostsPushDirectory? = null
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        // Secure until the saved privacy setting loads; D-15's app lock then owns the flag.
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        val app = application as VerdeApplication
        val lock = app.appLock
        lifecycleScope.launch { lock.state.collect { applySecureWindow(this@MainActivity, it) } }
        val cache = ViewCache(app.viewCache)
        // ProcessLifecycleOwner + ConnectivityManager feed every host core (foreground/background/network_changed).
        val provider = ViewModelProvider(this, object : ViewModelProvider.Factory {
            @Suppress("UNCHECKED_CAST")
            override fun <T : ViewModel> create(modelClass: Class<T>): T = when (modelClass) {
                HostsModel::class.java -> HostsModel(app.secureStore, app.coreSignals, cache) { saved ->
                    CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL),
                        EffectExecutor(app.secureStore, saved.id, downloads = app.downloads.files(saved.id), socketTrace = ConnectionDiagnostics::socket, terminalTiming = if (ConnectionDiagnostics.enabled) ConnectionDiagnostics::terminal else null),
                        traceMetadata = if (ConnectionDiagnostics.enabled) ConnectionDiagnostics::core else null)
                }
                BrowseModel::class.java -> BrowseModel(hosts, cache, app.coreSignals)
                NotificationActionsModel::class.java -> NotificationActionsModel(hosts, app.push, lock) { message ->
                    Toast.makeText(app, message, Toast.LENGTH_SHORT).show()
                }
                else -> error("unknown model")
            } as T
        })
        hosts = provider[HostsModel::class.java]
        app.downloads.attach(hosts)
        DownloadNotices.clearPaused(app)
        browse = provider[BrowseModel::class.java]
        val actions = provider[NotificationActionsModel::class.java]
        val push = pushControls(app, actions)
        // device.client_info.v1: each host's core reports this record once connected.
        lifecycleScope.launch { observeClientInfo(app.signals.foreground, hosts) { clientInfoRecord(app, app.appLock.state.value.settings.enabled,
            app.push.notifier.allowed(), app.push.registrar.state.value.asked) } }
        ConnectionDiagnostics.observe(lifecycleScope, app.signals, browse)
        consumeLinkIntent(intent)
        val auth = AndroidDeviceAuth(this)
        setContent { VerdeApp(hosts, browse, lock = AppLockControls(lock, auth), push = push, cache = cache) }
    }
    /**
     * D-14: registers with every paired host whenever Verde is in the foreground or the set of
     * paired hosts changes, and keeps "still running" notices in step with the foreground.
     */
    private fun pushControls(app: VerdeApplication, actions: NotificationActionsModel): PushControls {
        val push = app.push
        val directory = HostsPushDirectory(hosts, app.signals.foreground)
        pushDirectory = directory
        push.registrar.attach(directory)
        lifecycleScope.launch {
            combine(app.signals.foreground, hosts.state.map { state ->
                state.rows.map { it.saved.id to it.view?.auth_state }
            }.distinctUntilChanged()) { visible, _ -> visible }.collect { visible -> if (visible) push.registrar.requestSync() }
        }
        lifecycleScope.launch {
            observeRunningTurns(app.signals.foreground, hosts, push) { app.appLock.state.value.settings.enabled }
        }
        return PushControls(push.registrar.state, push.registrar::setEnabled, push.registrar::markAsked,
            push.notifier::allowed, actions.links, actions::consumeLink)
    }
    // Every ActivityResult launcher (pickers, camera) funnels through here.
    @Deprecated("Deprecated in ComponentActivity")
    override fun startActivityForResult(intent: Intent, requestCode: Int, options: Bundle?) {
        (application as VerdeApplication).appLock.expectResult()
        @Suppress("DEPRECATION") super.startActivityForResult(intent, requestCode, options)
    }
    override fun onResume() {
        super.onResume()
        (application as VerdeApplication).appLock.resumed()
    }
    override fun onDestroy() {
        pushDirectory?.let { (application as VerdeApplication).push.registrar.detach(it) }
        if (isFinishing) (application as VerdeApplication).appLock.cancelPrompt()
        // The hosts' connections close with the activity; a rotation keeps them.
        if (!isChangingConfigurations) (application as VerdeApplication).downloads.detach(hosts)
        super.onDestroy()
    }
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        consumeLinkIntent(intent)
    }
    private fun consumeLinkIntent(incoming: Intent) {
        val share = extractShareIntent(incoming)
        val link = takePairLink(incoming)
        DownloadNotices.tappedDownload(incoming)?.let((application as VerdeApplication).downloads::request)
        intent = Intent(this, MainActivity::class.java)
        if (share != null) {
            lifecycleScope.launch {
                val batch = stageShareIntent(applicationContext, share)
                hosts.showPendingShare(batch)
            }
            return
        }
        if (link == null) return
        val uri = android.net.Uri.parse(link)
        if (isSignInLink(link)) hosts.showSignIn(SignInOpen(link = link))
        else if (isVerdeLink(uri)) {
            verdeLinkSlug(uri)?.let(hosts::showOpenLink)
        } else hosts.receiveLink(link)
    }
}

/** Routing only: the core validates the complete link after the user's Continue action. */
internal fun takePairLink(incoming: Intent): String? {
    val link = if (incoming.action == Intent.ACTION_VIEW) incoming.dataString else null
    // Do not retain fragment secrets on the Activity Intent across recreation.
    incoming.data = null
    return link
}
