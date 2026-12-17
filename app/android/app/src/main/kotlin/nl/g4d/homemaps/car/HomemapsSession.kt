package nl.g4d.homemaps.car

import android.content.Intent
import android.content.res.Configuration
import android.util.Log
import androidx.car.app.CarContext
import androidx.car.app.Screen
import androidx.car.app.ScreenManager
import androidx.car.app.Session
import androidx.car.app.navigation.NavigationManager
import androidx.car.app.navigation.NavigationManagerCallback
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import nl.g4d.homemaps.car.screens.HomeScreen
import nl.g4d.homemaps.car.screens.NavigationScreen
import nl.g4d.homemaps.car.screens.RoutePreviewScreen

/**
 * One connection to a car's main display. Starts the Flutter engine if the
 * phone's app isn't running, draws the map on the car's surface and keeps
 * the screen stack in step with what Dart shows.
 */
class HomemapsSession : Session(), CarHost.Listener {
    private lateinit var renderer: MapSurfaceRenderer
    private var lastScreen: CarHost.Screen? = null

    /**
     * Between `navigationStarted` and `navigationEnded`. Only then the host
     * accepts a trip (`updateTrip` throws otherwise), and it has to hear the
     * end, or it goes on treating the app as the one that navigates.
     */
    private var navigationActive = false

    private fun setNavigationActive(active: Boolean) {
        if (active == navigationActive) return
        val manager = carContext.getCarService(NavigationManager::class.java)
        try {
            if (active) manager.navigationStarted() else manager.navigationEnded()
            navigationActive = active
        } catch (e: Exception) {
            Log.w("HomemapsSession", "navigation ${if (active) "started" else "ended"} failed: $e")
            navigationActive = false
        }
    }

    private fun navigationScreen() = NavigationScreen(carContext, tripActive = { navigationActive })

    override fun onCreateScreen(intent: Intent): Screen {
        FlutterEngineHolder.get(carContext, withoutWindow = true)
        renderer = MapSurfaceRenderer(carContext, "main")
        renderer.attach()
        CarHost.addListener(this)
        lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onDestroy(owner: LifecycleOwner) {
                CarHost.removeListener(this@HomemapsSession)
                renderer.detach()
                CarHost.surfaceGone()
                CarNotification.clear(carContext)
            }
        })
        val navigation = carContext.getCarService(NavigationManager::class.java)
        navigation.setNavigationManagerCallback(object : NavigationManagerCallback {
            override fun onStopNavigation() {
                // The host ended it (another app navigates now).
                navigationActive = false
                CarHost.stopTrip()
            }
            override fun onAutoDriveEnabled() = CarHost.autoDriveEnabled()
        })
        handleIntent(intent)
        // Home is always the root, also when the car connects during a trip
        // or a preview (the state from before is still here): `popToRoot`
        // at the end of the trip has to arrive there, not at a navigation
        // screen without a trip.
        val screen = CarHost.screen
        lastScreen = screen
        val home = HomeScreen(carContext)
        if (screen == CarHost.Screen.HOME) return home
        carContext.getCarService(ScreenManager::class.java).push(home)
        if (screen == CarHost.Screen.PREVIEW) return RoutePreviewScreen(carContext)
        if (screen == CarHost.Screen.NAVIGATING) setNavigationActive(true)
        return navigationScreen()
    }

    override fun onNewIntent(intent: Intent) = handleIntent(intent)

    /** A `geo:` link or "navigate to" from the car (the assistant, for one). */
    private fun handleIntent(intent: Intent) {
        if (intent.action != CarContext.ACTION_NAVIGATE) return
        val uri = intent.data ?: return
        val request = GeoLink.parse(uri) ?: return
        CarHost.navigateTo(request.lat, request.lon, request.label, request.query)
    }

    override fun onCarConfigurationChanged(newConfiguration: Configuration) {
        renderer.darkModeChanged()
    }

    // ---------------------------------------------------------------- Dart

    /**
     * Dart moved to another screen: the stack follows. Home is the root;
     * preview and navigation sit on top of it.
     */
    override fun onScreen() {
        val screen = CarHost.screen
        if (screen == lastScreen) return
        lastScreen = screen
        val manager = carContext.getCarService(ScreenManager::class.java)
        when (screen) {
            CarHost.Screen.HOME -> {
                // Stopped before arriving too: the host has to hear the end.
                setNavigationActive(false)
                manager.popToRoot()
                CarNotification.clear(carContext)
            }
            CarHost.Screen.PREVIEW -> {
                setNavigationActive(false)
                manager.popToRoot()
                manager.push(RoutePreviewScreen(carContext))
            }
            CarHost.Screen.NAVIGATING -> {
                manager.popToRoot()
                manager.push(navigationScreen())
                setNavigationActive(true)
            }
            CarHost.Screen.ARRIVED -> setNavigationActive(false)
        }
    }
}
